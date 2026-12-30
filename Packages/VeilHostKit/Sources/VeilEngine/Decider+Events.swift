import Foundation
import VeilProtocol

extension DecisionContext {
    // MARK: Requests

    mutating func respond(_ requestID: RequestID, _ decision: RequestDecision) throws {
        guard var request = state.requests[requestID] else { throw DomainError(VPErrorCode.requestNotFound, ["request": requestID.rawValue]) }
        guard request.status == .open else { throw DomainError(VPErrorCode.requestAlreadyResolved, ["request": requestID.rawValue]) }
        if let optionID = decision.optionID {
            guard let option = request.options.first(where: { $0.id == optionID }) else {
                throw DomainError(VPErrorCode.requestUnknownOption, ["option": optionID])
            }
            guard option.kind == decision.kind else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "decision.kind"])
            }
        } else if !request.options.isEmpty, !request.options.contains(where: { $0.kind == decision.kind }) {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "decision.kind"])
        }
        if decision.kind == .answer, request.kind != .question, request.kind != .mcpElicitation {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "decision.kind"])
        }
        request.status = .resolved
        let secretQuestionIDs = Set(request.questions.filter(\.secret).map(\.id))
        var persistedDecision = decision
        if !secretQuestionIDs.isEmpty {
            persistedDecision.answers = decision.answers.map { answer in
                secretQuestionIDs.contains(answer.questionID)
                    ? RequestDecision.Answer(questionID: answer.questionID, values: [])
                    : answer
            }
        }
        request.resolution = Resolution(decision: persistedDecision, resolvedAt: now, delivery: request.sessionID == nil ? nil : .pending)
        put(request)
        try resolvePipelineGate(request, decision)
        try resolveDelegationLimit(request, decision)
        resolvedBrowserRequest(request, decision)
        if let sessionID = request.sessionID {
            enqueue(.deliverDecision(sessionID: sessionID, requestID: request.id, nativeRequestID: request.nativeID, kind: request.kind, decision: decision),
                    lane: request.threadID)
        }
        if [.cancel, .declineForSession, .decline].contains(decision.kind),
           let root = state.orchestrationRoot(request.threadID), var row = state.threads[root], row.orchestration != nil {
            row.orchestration?.stopped = true
            put(row)
        }
        resumeIfUnblocked(request.turnID)
        forwardDeclineFeedback(for: request, decision: decision)
    }

    /// A native acknowledgement can race the effect's return. Never downgrade
    /// one, reopen a card, bump the conversation, or schedule a second send.
    mutating func recordDelivery(_ id: RequestID, _ delivery: DecisionDelivery) {
        guard var request = state.requests[id], request.status == .resolved,
              let previous = request.resolution?.delivery, delivery != .pending,
              previous == .pending || (delivery == .confirmed && (previous == .sent || previous == .uncertain))
        else { return }
        request.resolution?.delivery = delivery
        state.put(request: request)
        touch(.request(id))
    }

    private mutating func forwardDeclineFeedback(for request: RequestRecord, decision: RequestDecision) {
        guard envelope.origin != .system,
              decision.kind == .decline || decision.kind == .declineForSession || decision.kind == .cancel,
              let trimmedFeedback = decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedFeedback.isEmpty,
              let sessionID = request.sessionID,
              let session = state.sessions[sessionID],
              let instance = state.instances[session.instanceID],
              !instance.capabilities.declineFeedbackInApproval else {
            return
        }
        switch request.kind {
        case .commandApproval, .fileChangeApproval, .permissionApproval, .mcpElicitation:
            break
        default:
            return
        }
        let cancelsTurn = decision.kind == .cancel
            || decision.optionID == "cancel"
            || (!request.options.isEmpty && !request.options.contains(where: { $0.kind == .decline || $0.kind == .declineForSession }))
        if !cancelsTurn, instance.capabilities.steer,
           let turnID = request.turnID, let turn = state.turns[turnID],
           !turn.status.isTerminal, !turn.compaction {
            var item = newItem(thread: request.threadID, turn: turnID, kind: .userMessage, status: .completed)
            replaceText(&item, trimmedFeedback)
            put(item)
            enqueue(.steerTurn(sessionID: sessionID, turnID: turnID, input: TurnInput(itemID: item.id, text: trimmedFeedback)),
                    lane: request.threadID)
            return
        }
        guard var thread = state.threads[request.threadID] else { return }
        let original = request.turnID.flatMap { state.turns[$0] }
        let role = original?.role ?? session.roleBinding
        let selection = original?.selection ?? role?.selection ?? thread.selection
        guard let target = state.instances[selection.instance], target.state != .unsupported else { return }
        let turnID: TurnID = mint.next()
        var item = newItem(thread: request.threadID, turn: turnID, kind: .userMessage, status: .completed)
        replaceText(&item, trimmedFeedback)
        put(item)
        thread = state.threads[request.threadID]!
        let followUp = TurnRecord(id: turnID, threadID: request.threadID, ordinal: thread.nextTurnOrdinal, status: .queued,
                                  selection: selection, isRouted: original?.isRouted ?? (role != nil), role: role,
                                  inputItemIDs: [item.id], queuedAt: now,
                                  pendingInput: [TurnInput(itemID: item.id, text: trimmedFeedback)])
        thread.nextTurnOrdinal += 1
        thread.queuedTurnIDs.append(turnID)
        put(thread)
        put(followUp)
        schedule()
    }

    func approvalMode(_ request: RequestRecord, parent: RuntimeMode) -> RuntimeMode {
        guard let session = request.sessionID.flatMap({ state.sessions[$0] }),
              let instance = state.instances[session.instanceID] else { return .supervised }
        let role = request.turnID.flatMap { state.turns[$0]?.role } ?? session.roleBinding
        return (try? instance.executionMode(parent, role: role)) ?? .supervised
    }

    func autoApprovalDecision(for request: RequestRecord) -> RequestDecision? {
        if request.options.isEmpty {
            return RequestDecision(kind: .accept)
        }
        guard let preferred = request.options.first(where: { $0.kind == .accept })
            ?? request.options.first(where: { $0.kind == .acceptForSession }) else {
            return nil
        }
        return RequestDecision(kind: preferred.kind == .acceptForSession ? .acceptForSession : .accept,
                               optionID: preferred.id)
    }

    mutating func resumeIfUnblocked(_ turnID: TurnID?) {
        guard let turnID, var turn = state.turns[turnID], turn.status == .waitingRequest,
              !state.openRequests.contains(where: { $0.turnID == turnID })
        else { return }
        turn.status = .running
        put(turn)
    }

    func presentingThread(for threadID: ThreadID) -> ThreadID {
        var current = threadID
        var seen: Set<ThreadID> = [current]
        while state.threads[current]?.pipeline == nil, state.threads[current]?.delegation != nil,
              let parent = state.threads[current]?.parentThreadID, seen.insert(parent).inserted { current = parent }
        return current
    }

    // MARK: Agent events

    mutating func apply(_ envelope: AgentEventEnvelope) {
        guard state.threads[envelope.threadID] != nil, var session = state.sessions[envelope.sessionID], session.threadID == envelope.threadID else { return }
        let turnID = envelope.turnID.flatMap { state.turns[$0] != nil ? $0 : nil }
        if case .sessionExited = envelope.event {
        } else if session.status != .closed, state.liveSessions.contains(session.id) {
            state.sessionLastActivity[session.id] = now
        }
        switch envelope.event {
        case let .steerRejected(input):
            guard let turnID, state.turns[turnID]?.sessionID == session.id else { return }
            requeueFailedSteer(turnID, input: input)
        case let .steerUnconfirmed(itemID):
            guard let turnID, state.turns[turnID]?.sessionID == session.id,
                  var item = state.items[itemID], item.turnID == turnID, item.status == .completed else { return }
            item.status = .failed
            item.updatedAt = now
            put(item)
            var error = newItem(thread: envelope.threadID, turn: turnID, kind: .error, status: .failed)
            if var row = state.threads[envelope.threadID], row.orchestration?.evaluating == turnID {
                row.orchestration?.stopped = true
                put(row)
            }
            error.error = DomainError(VPErrorCode.turnSteerUnconfirmed)
            put(error)
        case let .sessionReady(nativeSessionID):
            guard session.status != .closed else { return }
            let becameLive = state.liveSessions.insert(session.id).inserted
            state.sessionLastActivity[session.id] = now
            guard becameLive || session.nativeSessionID != nativeSessionID else { return }
            if let previous = session.nativeSessionID, previous != nativeSessionID { session.context = nil }
            session.nativeSessionID = nativeSessionID
            if state.threads[session.threadID]?.activeSessionID == session.id { session.status = .active }
            put(session)
        case let .modelsPublished(models), let .modelOptionsObserved(models):
            guard !models.isEmpty, var instance = state.instances[session.instanceID] else { return }
            let previous = instance.models
            if case .modelOptionsObserved = envelope.event {
                instance.observeModelOptions(models)
            } else {
                instance.models = models
            }
            guard previous != instance.models else { return }
            state.instances[instance.id] = instance
            touch(.instance(instance.id))
        case let .slashCommandsPublished(commands):
            guard !commands.isEmpty, var instance = state.instances[session.instanceID] else { return }
            guard instance.slashCommands != commands else { return }
            instance.slashCommands = commands
            state.instances[instance.id] = instance
            touch(.instance(instance.id))
        case let .turnStarted(nativeTurnID):
            guard let turnID, var turn = state.turns[turnID], !turn.status.isTerminal else { return }
            turn.providerAccepted = true
            turn.nativeTurnID = nativeTurnID ?? turn.nativeTurnID
            if turn.status == .starting { turn.status = .running }
            if turn.interruptRequested {
                turn.interruptRequested = false
                turn.stopRequested = true
                enqueue(.interruptTurn(threadID: envelope.threadID, sessionID: session.id, turnID: turnID), lane: envelope.threadID)
            }
            put(turn)
        case let .itemStarted(item), let .itemUpdated(item):
            guard let turnID, let turn = state.turns[turnID], !turn.status.isTerminal else { return }
            upsert(item, thread: envelope.threadID, turn: turnID)
        case .itemCompleted(var item):
            guard let turnID, let turn = state.turns[turnID] else { return }
            if turn.status.isTerminal, state.item(nativeID: item.nativeID, turnID: turnID) == nil { return }
            // Completion can carry the original command's in-progress status.
            if item.status == .inProgress, item.kind == .command || turn.status.isTerminal {
                item.status = (item.command?.exitCode ?? 0) == 0 ? .completed : .failed
            }
            upsert(item, thread: envelope.threadID, turn: turnID)
        case let .textDelta(nativeItemID, kind, text):
            guard let turnID, let turn = state.turns[turnID], !turn.status.isTerminal else { return }
            var item = state.item(nativeID: nativeItemID, turnID: turnID)
                ?? newItem(thread: envelope.threadID, turn: turnID, kind: kind, status: .inProgress, nativeID: nativeItemID)
            let isNew = !dirty.contains(.item(item.id)) && state.items[item.id] == nil
            appendText(&item, text)
            put(item, bump: isNew)
        case .commandOutputDelta:
            // Live command output bypasses the event store (§6.4).
            break
        case let .planUpdated(plan):
            guard let turnID, let turn = state.turns[turnID], !turn.status.isTerminal else { return }
            upsert(AgentItem(nativeID: "plan", kind: .plan, status: .inProgress, plan: plan), thread: envelope.threadID, turn: turnID)
        case let .requestOpened(request):
            open(request, envelope: envelope, turnID: turnID)
        case let .decisionConfirmed(id):
            guard let request = state.requests[id], request.sessionID == session.id,
                  request.threadID == envelope.threadID else { return }
            recordDelivery(id, .confirmed)
        case let .requestWithdrawn(nativeRequestID):
            guard var request = state.request(nativeID: nativeRequestID, sessionID: session.id) else { return }
            request.status = .cancelled
            request.cancelReason = "withdrawn"
            put(request)
            resolvedBrowserRequest(request, RequestDecision(kind: .cancel))
            resumeIfUnblocked(request.turnID)
        case let .usageUpdated(usage):
            guard let turnID, var turn = state.turns[turnID], turn.usage != usage else { return }
            accountUsage(turn, next: usage)
            turn.usage = usage
            put(turn)
            checkDelegationBudget(turn.threadID)
        case let .compaction(update):
            guard let turnID, let turn = state.turns[turnID], turn.sessionID == session.id else { return }
            if update.phase == .completed, var thread = state.threads[session.threadID], thread.activeSessionID == session.id {
                if thread.lastTurnID == turnID { thread.lastIdleCompactionTurnID = turnID }
                if state.instances[session.instanceID]?.capabilities.rollbackStopsAtCompaction == true {
                    thread.rollbackBlockedThrough = max(thread.rollbackBlockedThrough ?? 0, turn.ordinal)
                }
                put(thread, bump: false)
            }
            let existing = compactionMarker(for: turn)
            // Some agents compact right after the reply. Record the settled
            // result, but never open a row that nothing would close.
            if update.phase == .started, turn.status.isTerminal || (existing != nil && update.beforeTokens == nil) { return }
            if turn.compaction, existing == nil { return }
            var marker = existing ?? newItem(thread: envelope.threadID, turn: turnID, kind: .notice, status: .inProgress)
            var args = marker.notice?.args ?? ["auto": "1"]
            // Prefer the provider's measurement at the boundary. A summary
            // request in the meantime may have changed the live reading.
            if let before = update.beforeTokens {
                args["before"] = String(before)
            } else if args["before"] == nil {
                let before = turn.compaction ? turn.compactionBeforeTokens : session.context?.usage.usedTokens
                args["before"] = before.map(String.init)
            }
            let window = session.context?.usage.windowTokens ?? turn.compactionWindowTokens
            if args["window"] == nil { args["window"] = window.map(String.init) }
            if update.phase == .completed {
                args["after"] = update.afterTokens.map(String.init)
                let usage = update.afterTokens.map { ContextUsage(usedTokens: $0, windowTokens: window) }
                updateContext(usage, for: turn, in: session)
            }
            marker.notice = NoticeRecord(code: "compaction", args: args)
            if !turn.compaction {
                switch update.phase {
                case .started: marker.status = .inProgress
                case .completed: marker.status = .completed
                case .failed: marker.status = .failed
                }
            }
            marker.updatedAt = now
            put(marker)
        case let .contextUpdated(usage):
            guard let turnID, let turn = state.turns[turnID], turn.sessionID == session.id,
                  updateContext(usage, for: turn, in: session) else { return }
            if turn.compaction, var marker = compactionMarker(for: turn) {
                var args = marker.notice?.args ?? [:]
                args["after"] = usage.map { String($0.usedTokens) }
                if let window = usage?.windowTokens ?? turn.compactionWindowTokens { args["window"] = String(window) }
                if marker.notice?.args != args {
                    marker.notice = NoticeRecord(code: "compaction", args: args)
                    marker.updatedAt = now
                    put(marker)
                }
            }
        case let .turnCompleted(outcome):
            guard let turnID else { return }
            complete(turnID, outcome, quotaChecks: envelope.quotaChecks)
        case let .sessionExited(error):
            markDisconnected(session)
            // A delayed exit belongs to the turn last seen by this reader,
            // never to a later turn already scheduled on a replacement.
            if let active = state.threads[session.threadID]?.activeTurnID, let turn = state.turns[active],
               turn.sessionID == session.id, envelope.turnID == nil || envelope.turnID == active {
                complete(turn.id, .failed(error ?? DomainError(VPErrorCode.providerProcessExited, ["driver": session.driver])))
            }
            for var request in state.openRequests
                .filter({ $0.sessionID == session.id })
                .sorted(by: { $0.id < $1.id }) {
                request.status = .cancelled
                request.cancelReason = "session_exited"
                put(request)
                resolvedBrowserRequest(request, RequestDecision(kind: .cancel))
            }
        }
    }

    /// A manual turn owns one row, including for measurements arriving after
    /// it settles. An ordinary turn can contain several automatic compactions.
    private func compactionMarker(for turn: TurnRecord) -> ItemRecord? {
        state.items.values.lazy.filter {
            $0.turnID == turn.id && $0.kind == .notice && $0.notice?.code == "compaction"
                && (turn.compaction || $0.status == .inProgress)
        }.max { $0.ordinal < $1.ordinal }
    }

    /// A native compaction result and a separate (possibly delayed) context
    /// reading must obey the same ordering rules.
    @discardableResult
    private mutating func updateContext(_ usage: ContextUsage?, for turn: TurnRecord, in session: SessionRecord) -> Bool {
        guard session.status != .closed, turn.ordinal >= session.lastSyncedTurnOrdinal,
              turn.ordinal >= (session.context?.turnOrdinal ?? 0) else { return false }
        if let thread = state.threads[session.threadID], let latestID = thread.activeTurnID ?? thread.lastTurnID,
           let latest = state.turns[latestID], latest.sessionID == session.id, latest.ordinal > turn.ordinal { return false }
        let model = state.instances[session.instanceID].flatMap { Self.model(turn.selection, on: $0)?.id } ?? turn.selection.model
        var next = usage.map { SessionContext(usage: $0, reportedAt: now, turnOrdinal: turn.ordinal, modelID: model) }
        // Some adapters echo the same post-compaction size without a window.
        if let previous = session.context, previous.turnOrdinal == turn.ordinal,
           previous.usage.usedTokens == usage?.usedTokens, usage?.windowTokens == nil {
            next?.usage.windowTokens = previous.usage.windowTokens
        }
        if session.context != next {
            var session = session
            session.context = next
            put(session)
        }
        return true
    }

    mutating func upsert(_ agentItem: AgentItem, thread threadID: ThreadID, turn turnID: TurnID) {
        var item = state.item(nativeID: agentItem.nativeID, turnID: turnID)
            ?? newItem(thread: threadID, turn: turnID, kind: agentItem.kind, status: agentItem.status, nativeID: agentItem.nativeID)
        var status = agentItem.status
        if agentItem.kind == .command, status == .inProgress {
            // A late start or stream update must not reopen a finished process.
            guard item.status == .inProgress else { return }
            if let code = agentItem.command?.exitCode { status = code == 0 ? .completed : .failed }
        }
        let statusChanged = item.status != status
        item.status = status
        if var incomingCommand = agentItem.command {
            if incomingCommand.cwd == nil, incomingCommand.command == item.command?.command {
                incomingCommand.cwd = item.command?.cwd
            }
            if incomingCommand.outputBlobID == nil {
                incomingCommand.outputBlobID = item.command?.outputBlobID
            }
            item.command = incomingCommand
        }
        if var changes = agentItem.fileChanges, !changes.isEmpty {
            // A completion can contain only statistics. Retain the proposal only
            // for the same ordered paths, never across a rename or a new tool.
            var budget = 128 * 1024
            for i in changes.indices {
                if changes[i].preview == nil, let old = item.fileChanges, old.count == changes.count,
                   old[i].path == changes[i].path, old[i].movedFrom == changes[i].movedFrom {
                    changes[i].preview = old[i].preview
                    changes[i].previewTruncated = old[i].previewTruncated
                    // Kimi's final frame may only contain a location. Keep the
                    // counts for the matching preview unless it supplied new ones.
                    if old[i].preview != nil, changes[i].additions == nil, changes[i].deletions == nil,
                       old[i].kind == changes[i].kind, agentItem.status == .completed || agentItem.status == .inProgress {
                        changes[i].additions = old[i].additions
                        changes[i].deletions = old[i].deletions
                    }
                }
                if let count = changes[i].preview?.utf8.count {
                    if count <= budget { budget -= count }
                    else { changes[i].preview = nil; changes[i].previewTruncated = true }
                }
            }
            item.fileChanges = changes
        }
        item.toolCall = agentItem.toolCall ?? item.toolCall
        item.plan = agentItem.plan ?? item.plan
        item.error = agentItem.error ?? item.error
        item.updatedAt = now
        for content in agentItem.subagentContext {
            subagentOps.append(.subagentContext(item: item.id, content: content, date: now))
        }
        if let text = agentItem.text { replaceText(&item, text) }
        if item.kind == .fileChange, item.status == .completed, state.items[item.id]?.status != .completed {
            invalidateWorkspaceEvidence(threadID, turn: turnID)
        }
        if item.plan != nil || item.command != nil { orchestrationItem(item) }
        put(item, bump: statusChanged || state.items[item.id] == nil)
        if item.kind == .fileChange, item.status != .inProgress, item.status != .declined,
           let changes = item.fileChanges, !changes.isEmpty {
            let rawPaths = changes.flatMap { [$0.path] + ($0.movedFrom.map { [$0] } ?? []) }
            attributeChangedPaths(threadID, turnID, paths: rawPaths)
        }
    }

    mutating func open(_ agentRequest: AgentRequest, envelope: AgentEventEnvelope, turnID: TurnID?) {
        if let turnID, let turn = state.turns[turnID], turn.status.isTerminal { return }
        guard state.request(nativeID: agentRequest.nativeID, sessionID: envelope.sessionID) == nil, var thread = state.threads[envelope.threadID] else { return }
        let itemID = agentRequest.nativeItemID.flatMap { native in turnID.flatMap { state.item(nativeID: native, turnID: $0)?.id } }
        let risk = RiskClassifier.classify(kind: agentRequest.kind, command: agentRequest.command, paths: agentRequest.paths,
                                           workspace: thread.workspace.path)
        let presenterID = presentingThread(for: thread.id)
        let sourceLabel = agentRequest.sourceLabel ?? (presenterID != thread.id ? thread.title : nil)
        var request = RequestRecord(id: mint.next(), threadID: thread.id, presentThreadID: presenterID, turnID: turnID,
                                    itemID: itemID, sessionID: envelope.sessionID, nativeID: agentRequest.nativeID, kind: agentRequest.kind,
                                    risk: risk, status: .open, command: agentRequest.command, cwd: agentRequest.cwd, reason: agentRequest.reason,
                                    paths: agentRequest.paths, options: agentRequest.options, questions: agentRequest.questions,
                                    sourceLabel: sourceLabel, createdAt: now,
                                    autoApproveAfterGuardrails: agentRequest.autoApproveAfterGuardrails,
                                    builtinVeilMCP: agentRequest.builtinVeilMCP)
        request.threadReadScope = agentRequest.threadReadScope
        if thread.lifecycle == .done || thread.lifecycle == .archived {
            request.status = .cancelled
            request.cancelReason = thread.lifecycle == .archived ? "thread_archived" : "thread_done"
            put(request)
            enqueue(.deliverDecision(sessionID: envelope.sessionID, requestID: request.id, nativeRequestID: request.nativeID,
                                     kind: request.kind, decision: RequestDecision(kind: .cancel)), lane: thread.id)
            return
        }
        // A read-only role must not escape its native sandbox through a grant.
        let reportApproval = agentRequest.kind == .mcpElicitation && agentRequest.builtinVeilMCP
            && agentRequest.stageReportApproval && thread.delegation?.managed == true
        let role = turnID.flatMap { state.turns[$0]?.role } ?? state.sessions[envelope.sessionID]?.roleBinding
        if role?.readOnly == true, agentRequest.kind != .question, !reportApproval {
            let decision = RequestDecision(kind: .decline)
            request.status = .resolved
            request.resolution = Resolution(decision: decision, resolvedAt: now, delivery: .pending)
            put(request)
            enqueue(.deliverDecision(sessionID: envelope.sessionID, requestID: request.id, nativeRequestID: request.nativeID,
                                     kind: request.kind, decision: decision), lane: thread.id)
            return
        }
        if agentRequest.kind == .commandApproval, let command = agentRequest.command,
           BranchGuard.blocksGroupSwitch(command, in: thread) {
            let decision = RequestDecision(kind: .decline, feedback: BranchGuard.groupFeedback)
            request.status = .resolved
            request.resolution = Resolution(decision: decision, resolvedAt: now, delivery: .pending)
            put(request)
            enqueue(.deliverDecision(sessionID: envelope.sessionID, requestID: request.id, nativeRequestID: request.nativeID,
                                     kind: request.kind, decision: decision), lane: thread.id)
            return
        }
        let effectiveMode = approvalMode(request, parent: thread.runtimeMode)
        // APR-04: declarative command guardrails decline predictable footguns
        // with corrective guidance before asking the user.
        if agentRequest.kind == .commandApproval, let command = agentRequest.command {
            let projectPolicy = thread.projectID.flatMap { state.projects[$0]?.guardrails }
            let rules = CommandGuardrails.effectiveRules(global: config.globalGuardrails, project: projectPolicy, runtimeMode: effectiveMode)
            if let hit = CommandGuardrails.evaluate(command: command, cwd: agentRequest.cwd ?? thread.workspace.path,
                                                    workspaceMode: thread.workspaceMode, rules: rules) {
                let decision = RequestDecision(kind: .decline, feedback: hit.guidance)
                request.status = .resolved
                request.resolution = Resolution(decision: decision, resolvedAt: now, delivery: .pending)
                put(request)
                var notice = newItem(thread: thread.id, turn: turnID, kind: .notice, status: .completed)
                notice.notice = NoticeRecord(code: "guardrail.blocked",
                                             args: ["rule": hit.ruleID, "command": CommandGuardrails.truncatedCommand(command)])
                put(notice)
                enqueue(.deliverDecision(sessionID: envelope.sessionID, requestID: request.id, nativeRequestID: request.nativeID,
                                         kind: request.kind, decision: decision), lane: thread.id)
                return
            }
        }
        // Append the notice after any writes to the thread's item ordinal.
        defer {
            if request.kind == .commandApproval { warnAboutBranchSwitch(request, in: thread) }
        }
        let autoApproved = (agentRequest.autoApproveAfterGuardrails && effectiveMode == .fullAccess)
            || (agentRequest.builtinVeilMCP && effectiveMode != .supervised)
        if autoApproved, let decision = autoApprovalDecision(for: request) {
            request.status = .resolved
            request.resolution = Resolution(decision: decision, resolvedAt: now, delivery: .pending)
            put(request)
            enqueue(.deliverDecision(sessionID: envelope.sessionID, requestID: request.id, nativeRequestID: request.nativeID,
                                     kind: request.kind, decision: decision), lane: thread.id)
            return
        }
        put(request)
        if let turnID, var turn = state.turns[turnID], turn.status == .running || turn.status == .starting {
            turn.status = .waitingRequest
            put(turn)
        }
        wake(&thread)
        put(thread)
        if request.presentThreadID != thread.id, var presenter = state.threads[request.presentThreadID] {
            wake(&presenter)
            put(presenter)
        }
    }

    // MARK: Recovery

    /// Only the time limit applies when a session shares the agent and has no stdio MCP children.
    mutating func reapIdleSessions(activeCutoff: Date, parkedCutoff: Date, budget: IdleProcessBudget) {
        guard !state.liveSessions.isEmpty else { return }
        var busy = Set(state.requests.values.lazy.filter { $0.status == .open || $0.resolution?.delivery == .pending }.map(\.threadID))
        busy.formUnion(state.inProgressItems.map(\.threadID))
        var candidates: [(session: SessionRecord, lastActive: Date)] = []
        for id in state.liveSessions {
            guard let session = state.sessions[id], let thread = state.threads[session.threadID] else {
                state.liveSessions.remove(id)
                state.sessionLastActivity.removeValue(forKey: id)
                continue
            }
            guard thread.activeTurnID == nil, thread.settlingTurnID == nil, thread.queuedTurnIDs.isEmpty,
                  !busy.contains(thread.id), session.nativeSessionID?.isEmpty == false,
                  state.instances[session.instanceID]?.capabilities.resume == true else { continue }
            candidates.append((session, state.sessionLastActivity[id] ?? session.createdAt))
        }
        candidates.sort { $0.lastActive == $1.lastActive ? $0.session.id < $1.session.id : $0.lastActive > $1.lastActive }
        var retained: [InstanceID: Int] = [:]
        var remaining = budget.global
        for (session, lastActive) in candidates {
            // A team chat returns to all of its members, even the parked ones.
            let cutoff = session.status == .parked && session.memberID == nil ? parkedCutoff : activeCutoff
            if lastActive > cutoff {
                if budget.sharedDrivers.contains(session.driver), !budget.dedicatedSessions.contains(session.id) { continue }
                if remaining > 0, retained[session.instanceID, default: 0] < budget.perInstance {
                    remaining -= 1
                    retained[session.instanceID, default: 0] += 1
                    continue
                }
            }
            markDisconnected(session)
            enqueue(.closeSession(sessionID: session.id), lane: session.threadID)
        }
    }

    mutating func closeLiveSessions(for threadID: ThreadID) {
        let live = state.sessions(for: threadID)
            .filter { state.liveSessions.contains($0.id) }
            .sorted { $0.id < $1.id }
        for session in live {
            markDisconnected(session)
            enqueue(.closeSession(sessionID: session.id), lane: threadID)
        }
    }

    mutating func markDisconnected(_ record: SessionRecord) {
        var session = record
        let wasLive = state.liveSessions.remove(session.id) != nil
        state.sessionLastActivity.removeValue(forKey: session.id)
        let canResume = session.nativeSessionID != nil && state.instances[session.instanceID]?.capabilities.resume == true
        let status: SessionStatus = canResume ? .parked : .closed
        guard wasLive || session.status != status else { return }
        session.status = status
        put(session)
    }

    /// The agent no longer has the native session this record names, so
    /// resuming it again would fail the same way on every turn. Closing the
    /// record makes the next turn open a fresh one, and a fresh record has seen
    /// nothing of the thread, so that turn carries the context over (§8.3).
    mutating func forgetLostSession(_ record: SessionRecord) {
        var session = record
        state.liveSessions.remove(session.id)
        state.sessionLastActivity.removeValue(forKey: session.id)
        session.status = .closed
        session.nativeSessionID = nil
        session.context = nil
        put(session)
    }

    /// After a host restart (§6.6): running work is interrupted and settled,
    /// sessions become resumable, and queued work continues.
    mutating func recover() {
        // The previous boot's process-bound outbox is discarded. We cannot
        // tell which writes reached a subprocess before the host stopped.
        for id in state.requests.values.filter({ $0.resolution?.delivery == .pending }).map(\.id).sorted() {
            recordDelivery(id, .uncertain)
        }
        for turn in state.turns.values.filter({ $0.status.isActive }).sorted(by: { $0.id < $1.id }) {
            complete(turn.id, .interrupted, requestCancelReason: "host_restart", interruptionError: DomainError(VPErrorCode.turnInterruptedByRestart))
            suspendInterruptedReturns(turn.threadID)
        }
        for item in state.inProgressItems
            .filter({ $0.turnID.flatMap { state.turns[$0]?.status.isActive } != true })
            .sorted(by: { $0.id < $1.id }) {
            var settled = item
            settled.status = (settled.kind == .assistantMessage || settled.kind == .reasoning) && settled.textLength > 0
                ? .completed
                : .interrupted
            settled.updatedAt = now
            put(settled, bump: false)
        }
        for session in state.sessions.values.filter({ $0.status != .closed }).sorted(by: { $0.id < $1.id }) {
            markDisconnected(session)
        }
        let budgetGates = recoverDelegationLimits()
        for var request in state.openRequests.sorted(by: { $0.id < $1.id }) {
            if budgetGates.contains(request.id) { continue }
            request.status = .cancelled
            request.cancelReason = "host_restart"
            put(request)
            resolvedBrowserRequest(request, RequestDecision(kind: .cancel))
        }
        for var page in state.browserPages.values.filter({ $0.status == .open }).sorted(by: { $0.id < $1.id }) {
            let orphaned: Bool
            if let tid = page.threadID {
                guard let owner = state.threads[tid] else {
                    orphaned = true
                    page.status = .closed
                    page.updatedAt = now
                    put(page)
                    continue
                }
                orphaned = owner.lifecycle == .done || owner.lifecycle == .archived
            } else {
                orphaned = page.origin == .agent
            }
            if orphaned {
                page.status = .closed
                page.updatedAt = now
                put(page)
            }
        }
        scheduleAfterSettlement = true
    }

    // MARK: Derived state

    mutating func finish() -> Decision {
        returnDelegations()
        while failBlockedDependents() { returnDelegations() }
        advancePipelines()
        settleOrchestration()
        if scheduleAfterSettlement { schedule() }
        for project in radarProjects.sorted() { updateOverlaps(project) }
        var affected = bumped
        for key in order {
            switch key {
            case let .thread(id), let .browserSpace(id): affected.insert(id)
            case let .session(id): if let session = state.sessions[id] { affected.insert(session.threadID) }
            case let .turn(id): if let turn = state.turns[id] { affected.insert(turn.threadID) }
            case let .request(id): if let request = state.requests[id] { affected.insert(request.threadID); affected.insert(request.presentThreadID) }
            default: break
            }
        }
        if dirty.contains(where: {
            switch $0 {
            case .instance, .instanceDeleted: true
            default: false
            }
        }) {
            affected.formUnion(state.queuedThreadIDs)
        }
        for threadID in affected.sorted() {
            guard var thread = state.threads[threadID] else { continue }
            let before = thread
            Self.derive(&thread, in: state, at: now)
            if bumped.contains(threadID) { thread.updatedAt = now }
            if thread != before {
                state.put(thread: thread)
                touch(.thread(threadID))
            }
        }

        reconcileTasks(affectedThreads: affected)

        var events: [EventPayload] = []
        events.reserveCapacity(order.count + textOps.count + taskHistoryEvents.count)
        for key in order {
            switch key {
            case let .project(id): state.projects[id].map { events.append(.project($0)) }
            case let .projectDeleted(id): events.append(.projectDeleted(id))
            case let .instance(id): state.instances[id].map { events.append(.instance($0)) }
            case let .instanceDeleted(id): events.append(.instanceDeleted(id))
            case let .session(id): state.sessions[id].map { events.append(.session($0)) }
            case let .thread(id): state.threads[id].map { events.append(.thread($0)) }
            case let .turn(id): state.turns[id].map { events.append(.turn($0)) }
            case let .item(id): state.items[id].map { events.append(.item($0)) }
            case let .request(id): state.requests[id].map { events.append(.request($0)) }
            case let .browserSpace(id): state.browserSpaces[id].map { events.append(.browserSpace($0)) }
            case let .browserPage(id): state.browserPages[id].map { events.append(.browserPage($0)) }
            case let .task(id): state.tasks[id].map { events.append(.task($0)) }
            }
        }
        events.append(contentsOf: taskHistoryEvents)
        events.append(contentsOf: textOps.map(EventPayload.text))
        events.append(contentsOf: subagentOps)
        return Decision(events: events, outbox: outbox, result: result, state: state)
    }

    static let cannotRunCodes: Set<String> = [VPErrorCode.providerNotInstalled, VPErrorCode.providerNotLoggedIn, VPErrorCode.providerVersionTooLow,
                                              VPErrorCode.providerAuthModeNotAllowed]

    /// Thread status, group and counters (§5.3, requirements §5.11).
    static func derive(_ thread: inout ThreadRecord, in state: EngineState, at now: Date) {
        // A one-shot route does not replace the composer's session. A newly
        // selected agent/model must not inherit the old window or percentage.
        thread.context = chatContext(thread, in: state)
        thread.rollbackSessionReady = false
        if thread.chat == nil, let id = thread.activeSessionID, let session = state.sessions[id],
           let instance = state.instances[thread.selection.instance] {
            var selection = thread.selection
            bindDefault(&selection, on: instance)
            if matches(session, thread: thread.id, instance: instance, binding: binding(selection, on: instance)) {
                thread.rollbackSessionReady = session.nativeSessionID?.isEmpty == false
                if let context = session.context, context.modelID == model(thread.selection, on: instance)?.id {
                    thread.context = context
                }
            }
        }
        // MA-31/53. A forwarded approval blocks its own task as well as
        // appearing in the parent. Only the presenter contributes a badge.
        let pending = state.openRequests.filter {
            $0.presentThreadID == thread.id || $0.threadID == thread.id
        }
        thread.pendingRequestCount = pending.count { $0.presentThreadID == thread.id }
        if var wait = thread.delegation?.requestWait {
            wait.update(turnID: thread.activeTurnID, pending: pending, at: now)
            if wait != thread.delegation?.requestWait { thread.delegation?.requestWait = wait }
        }
        thread.statusError = nil

        let status: ThreadStatus
        if pending.contains(where: { $0.kind == .gate }) {
            status = .waitingGate
        } else if pending.contains(where: { $0.kind == .question || $0.kind == .mcpElicitation }) {
            status = .waitingAnswer
        } else if !pending.isEmpty {
            status = pending.contains(where: { $0.kind == .browserHandoff }) && pending.count == 1 ? .waitingHandback : .waitingApproval
        } else if thread.pipeline?.isRunning == true && thread.workspace.isReady {
            status = .running
        } else if let active = thread.activeTurnID.flatMap({ state.turns[$0] }) {
            // The thread only starts up for a real open/resume. The turn
            // itself must still wait for turnStarted before Stop or Steer.
            let live = active.sessionID.map(state.liveSessions.contains) ?? false
            status = active.status == .starting && !live ? .starting : .running
        } else if case let .failed(error) = thread.workspace {
            status = .failed
            thread.statusError = error
        } else if case .preparing = thread.workspace {
            status = .preparing
        } else if state.waitsForReset(thread) {
            status = .limited
            thread.statusError = thread.lastTurnID.flatMap { state.turns[$0]?.error }
        } else if let first = thread.queuedTurnIDs.first.flatMap({ state.turns[$0] }) {
            if let blocked = first.blockedBy {
                status = .cannotRun
                thread.statusError = blocked
            } else {
                status = .queued
            }
        } else if let last = thread.lastTurnID.flatMap({ state.turns[$0] }), last.rolledBack != true {
            switch last.status {
            case .failed:
                status = last.error.map { cannotRunCodes.contains($0.code) } == true ? .cannotRun : .failed
                thread.statusError = last.error
            case .limited where !last.isRouted && last.selection.instance != thread.selection.instance:
                status = .idle
            case .limited:
                status = .limited
                thread.statusError = last.error
            case .interrupted where last.error?.code == VPErrorCode.turnInterruptedByRestart:
                status = .interrupted
                thread.statusError = last.error
            default:
                status = Self.awaitsHandback(thread.id, state) ? .waitingHandback : .idle
            }
        } else {
            status = Self.awaitsHandback(thread.id, state) ? .waitingHandback : .idle
        }
        thread.status = status
        let shown = thread.activeTurnID.flatMap { state.turns[$0] } ?? thread.lastTurnID.flatMap { state.turns[$0] }
        // MA-50. While waiting for a slot, presence belongs to the next
        // speaker. A queued message never displaces a member still running.
        if thread.chat != nil || thread.delegation?.role.member != nil || thread.taskID != nil {
            let queued = thread.queuedTurnIDs.first.flatMap { state.turns[$0] }
            if let speaker = thread.activeTurnID.flatMap({ state.turns[$0] }) ?? queued ?? shown,
               let memberID = speaker.role?.member?.id {
                thread.lastMemberID = memberID
            }
        }
        thread.turnStartedAt = shown?.startedAt ?? thread.turnStartedAt
        thread.turnCompletedAt = shown.map { $0.status.isTerminal ? $0.completedAt : nil } ?? thread.turnCompletedAt
        thread.weakAttention = status == .waitingHandback
            || (!pending.isEmpty && thread.pendingRequestCount == 0)

        thread.group = switch thread.lifecycle {
        case .archived: .archived
        case .later: .later
        case .done: .done
        case .active where thread.pinned: .pinned
        case .active: status.needsYou ? .needsYou : .inProgress
        }
    }
}

extension ThreadStatus {
    public var needsYou: Bool {
        switch self {
        case .waitingApproval, .waitingAnswer, .waitingGate, .failed, .limited, .cannotRun, .waitingHandback, .interrupted: true
        case .idle, .queued, .preparing, .starting, .running: false
        }
    }

    public var isRunning: Bool {
        switch self {
        case .starting, .running, .waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback: true
        default: false
        }
    }
}
