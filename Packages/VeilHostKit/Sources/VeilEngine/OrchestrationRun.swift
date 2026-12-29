import CryptoKit
import Foundation
import VeilProtocol

public struct OrchestrationPolicy: Codable, Equatable, Sendable {
    package var continuations = 0
    package var parallelism = 0
    package var constraints = ""
    package var acceptance = ""
    package var requiredCheck = ""

    package init() {}
}

public struct GoalReport: Codable, Equatable, Sendable {
    package enum Verdict: String, Codable, Sendable { case met, incomplete, blocked }
    package var verdict: Verdict
    package var evidence: String
    package var remaining: [String]
    package init(verdict: Verdict, evidence: String, remaining: [String]) {
        self.verdict = verdict
        self.evidence = evidence
        self.remaining = remaining
    }
}

public struct OrchestrationEvent: Codable, Equatable, Sendable {
    package var at: Date
    package var action: String
    package var detail = ""
    package var source = "local"
    package var confidence: Double?
}

package struct OrchestrationRun: Codable, Equatable, Sendable {
    package var policy = OrchestrationPolicy()
    package var objective = ""
    enum Revision: Codable, Equatable, Sendable {
        case appended
        case replaced(String, [String])
    }
    var revisions: [Revision] = []
    package var updates: [String] = []
    package var latest: String { updates.last ?? "" }
    package var checkPassed = false
    var invalidCommands: Set<ItemID> = []
    var requeuedSteers: Set<ItemID> = []
    var editedTurn: TurnID?
    var needsGuidance = false
    var guidedTurn: TurnID?
    var retried = false
    package var phase = "idle"
    package var evidence = ""
    package var remaining: [String] = []
    package var steps: [PlanDetails.Step] = []
    package var tokens: UInt64 = 0
    package var missingUsage = false
    package var continuations = 0
    var elapsed: TimeInterval = 0
    var activeSince: Date?
    var evaluating: TurnID?
    var report: GoalReport?
    package var failedChecks: Set<Data> = []
    var stopped = false
    var progress = ContinuationProgress()

    /// Feedback to the reporting agent, independent of its own completion claim.
    package var verificationGaps: [String] {
        var gaps: [String] = []
        if !failedChecks.isEmpty { gaps.append("failed_checks") }
        if !policy.requiredCheck.isEmpty && !checkPassed { gaps.append("required_check") }
        if steps.contains(where: { $0.status != .completed }) { gaps.append("open_steps") }
        return gaps
    }

    package func seconds(at now: Date) -> Int {
        Int(elapsed + (activeSince.map { max(0, now.timeIntervalSince($0)) } ?? 0))
    }

    package init() {}

    mutating func clearGoal() {
        objective = ""
        updates = []
        revisions = []
        retried = false
        checkPassed = false
        invalidCommands = []
        requeuedSteers = []
        needsGuidance = false
        evidence = ""
        remaining = []
        steps = []
        failedChecks = []
        progress = .init()
        report = nil
        evaluating = nil
        stopped = false
        phase = "idle"
    }

    @discardableResult
    mutating func receive(_ text: String, steer: Bool) -> String {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = prompt.lowercased()
        let replace = ["替换目标：", "新目標：", "新目标：", "新目标:", "目标改为", "改为：", "replace goal:", "new goal:"]
            .first(where: lower.hasPrefix)
        let undo = ["撤销上次目标修改", "撤銷上次目標修改", "撤销上次补充", "撤销目标变更", "undo goal change"].contains(lower)
        let add = ["补充：", "补充:", "继续", "continue", "add:"].contains(where: lower.hasPrefix)
        let reset = objective.isEmpty || (!steer && !add && ["met", "verified", "unverified", "stopped"].contains(phase))
        let action: String
        if undo, let prior = revisions.popLast() {
            switch prior {
            case .appended: _ = updates.popLast()
            case let .replaced(goal, priorUpdates):
                objective = goal
                updates = priorUpdates
            }
            action = "undoGoal"
        } else if undo {
            action = "noRevision"
        } else {
            if reset || replace != nil {
                if !objective.isEmpty { revisions.append(.replaced(objective, updates)) }
                let value = prompt.dropFirst(replace?.count ?? 0).trimmingCharacters(in: .whitespacesAndNewlines)
                objective = value.isEmpty ? prompt : value
                updates = []
                action = replace == nil ? "user" : "replaceGoal"
            } else {
                revisions.append(.appended)
                updates.append(prompt)
                action = steer ? "steer" : "appendGoal"
            }
        }
        if ["user", "replaceGoal", "undoGoal"].contains(action) {
            steps = []
            failedChecks = []
        }
        retried = false
        invalidateEvidence()
        progress = .init()
        phase = "running"
        stopped = false
        return action
    }

    mutating func invalidateEvidence() {
        remaining = []
        evidence = ""
        report = nil
        checkPassed = false
        needsGuidance = false
    }
}

/// Keep the optional run out of every ThreadRecord stack copy, including
/// nested task creation and session selection. State snapshots retain value semantics.
indirect enum StoredOrchestration: Codable, Sendable, Equatable {
    case run(OrchestrationRun)
}

extension ThreadRecord {
    package var orchestration: OrchestrationRun? {
        get {
            guard case let .run(run) = orchestrationState else { return nil }
            return run
        }
        set { orchestrationState = newValue.map(StoredOrchestration.run) }
    }

    package var supportsOrchestration: Bool {
        workMode == .orchestrated && parentThreadID == nil && chat == nil && pipeline == nil && delegation == nil
    }
}

extension EngineState {
    /// Ordinary delegations share concurrency slots and usage statistics. A side chat or pipeline
    /// happens to have a parent too, but is a separate execution.
    func orchestrationRoot(_ id: ThreadID) -> ThreadID? {
        var cursor = id
        for _ in 0...8 {
            guard let row = threads[cursor] else { return nil }
            if row.supportsOrchestration { return cursor }
            guard let job = row.delegation, job.managed != true else { return nil }
            cursor = job.parent
        }
        return nil
    }

    func automaticNotice(_ turn: TurnID) -> String? {
        guard let item = turns[turn]?.inputItemIDs.first, let code = items[item]?.notice?.code,
              code == "orchestration.continue" || code == "role.returned" else { return nil }
        return code
    }

    func hasOrchestrationSlot(_ id: ThreadID) -> Bool {
        guard let root = orchestrationRoot(id), let run = threads[root]?.orchestration else { return true }
        let limit = run.policy.parallelism
        return limit == 0 || turns.values.lazy.filter {
            $0.status.isActive && self.orchestrationRoot($0.threadID) == root
        }.prefix(limit).count < limit
    }
}

extension DecisionContext {
    /// Cancel stale follow-ups without dropping delegated results.
    mutating func discardStaleAutomation(_ id: ThreadID) {
        guard let row = state.threads[id], !row.queuedTurnIDs.isEmpty, let run = row.orchestration,
              run.stopped || run.continuations >= run.policy.continuations ||
              row.queuedTurnIDs.contains(where: { state.automaticNotice($0) == nil }) else { return }
        for turn in row.queuedTurnIDs where state.automaticNotice(turn) == "orchestration.continue" {
            try? cancelQueuedTurn(id, turnID: turn, steer: false, reschedule: false)
        }
    }

    /// A queued worker may acquire its slot after settlement, before the
    /// next provider event. Charge the time from dispatch in that case too.
    mutating func startOrchestrationClock(_ id: ThreadID, turn: TurnID) {
        guard state.threads[id]?.activeTurnID == turn, let root = state.orchestrationRoot(id),
              var row = state.threads[root], var run = row.orchestration, run.activeSince == nil else { return }
        run.activeSince = now
        row.orchestration = run
        put(row, bump: false)
    }

    mutating func stopOrchestration(_ id: ThreadID) {
        guard var row = state.threads[id], var run = row.orchestration else { return }
        run.stopped = true
        run.phase = "stopped"
        row.orchestration = run
        put(row)
    }

    mutating func recordExternalDecision(_ id: TurnID, label: String, confidence: Double?, source: String) throws {
        guard case .system = envelope.origin, let turn = state.turns[id], turn.status == .starting,
              state.threads[turn.threadID]?.orchestration?.evaluating == id else { throw DomainError(VPErrorCode.notAuthorized) }
        trace(id, label, source: source, confidence: confidence)
    }

    mutating func trace(_ turnID: TurnID, _ action: String, detail: String = "", source: String = "local",
                        confidence: Double? = nil) {
        guard var turn = state.turns[turnID] else { return }
        let entry = OrchestrationEvent(at: now, action: action, detail: String(detail.prefix(512)), source: source, confidence: confidence)
        if turn.decisions == nil { turn.decisions = [] }
        turn.decisions?.append(entry)
        put(turn)
    }

    mutating func configurePolicy(_ id: ThreadID, _ policy: OrchestrationPolicy) throws {
        guard case .local = envelope.origin else { throw DomainError(VPErrorCode.notAuthorized) }
        var thread = try thread(id)
        guard thread.supportsOrchestration, (0...16).contains(policy.continuations),
              (0...16).contains(policy.parallelism),
              policy.constraints.utf8.count <= 4096, policy.acceptance.utf8.count <= 4096,
              policy.requiredCheck.utf8.count <= 4096, !policy.requiredCheck.contains(where: \.isNewline) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "policy"])
        }
        var run = thread.orchestration ?? .init()
        if policy.acceptance != run.policy.acceptance || policy.constraints != run.policy.constraints ||
            policy.requiredCheck != run.policy.requiredCheck {
            run.invalidateEvidence()
            run.failedChecks = []
            run.progress = .init()
            if ["met", "verified", "incomplete", "blocked", "stalled", "repeatedFailure"].contains(run.phase) { run.phase = "unverified" }
            // Never act on a verdict made against the previous criteria.
            if run.evaluating != nil || thread.queuedTurnIDs.contains(where: { state.automaticNotice($0) == "orchestration.continue" }) {
                run.stopped = true
            }
        }
        run.policy = policy
        thread.orchestration = run
        put(thread)
        if let last = thread.lastTurnID { trace(last, "policy") }
        scheduleAfterSettlement = true
    }

    mutating func recordGoal(_ id: ThreadID, turn expected: TurnID, session: SessionID, report: GoalReport) throws {
        guard case .agent(id) = envelope.origin, var row = state.threads[id], row.supportsOrchestration,
              let active = row.activeTurnID, active == expected, let turn = state.turns[active], turn.sessionID == session,
              turn.status == .running, !turn.isRouted, !turn.compaction, turn.role == nil,
              turn.stopRequested != true, var run = row.orchestration, run.evaluating == active, !run.stopped
        else { throw DomainError(VPErrorCode.notAuthorized) }
        guard !report.evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, report.evidence.utf8.count <= 4096,
              report.remaining.count <= 16, report.remaining.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 512 }),
              (report.verdict == .met) == report.remaining.isEmpty else { throw DomainError(VPErrorCode.invalidArgument) }
        guard run.report != report else { return }
        run.report = report
        run.remaining = report.remaining
        run.evidence = report.evidence
        row.orchestration = run
        put(row)
        trace(active, report.verdict.rawValue, detail: report.evidence, source: "agent")
    }

    mutating func beginOrchestration(_ id: ThreadID, turn: TurnID, trigger: ThreadDecision.Trigger, input: TurnInput) {
        guard var row = state.threads[id] else { return }
        var run = row.orchestration ?? .init()
        if run.evaluating == turn { return }
        var action = trigger.rawValue
        if trigger == .user && run.requeuedSteers.remove(input.itemID) == nil {
            action = run.receive(input.text, steer: false)
        } else {
            // A continuation can be superseded while waiting for a slot.
            if trigger == .continuation { run.continuations += 1 }
            else { run.progress = .init() }
            run.report = nil
            run.phase = "running"
        }
        run.invalidCommands = []
        run.evaluating = turn
        row.orchestration = run
        put(row)
        trace(turn, action, detail: trigger == .user ? input.text : "")
    }

    mutating func updateGoalInput(_ id: ThreadID, turn: TurnID, text: String) {
        guard var row = state.threads[id], var run = row.orchestration, run.evaluating == turn else { return }
        let action = run.receive(text, steer: true)
        run.invalidCommands.formUnion(state.items.values.lazy.filter {
            $0.turnID == turn && $0.kind == .command && $0.status == .inProgress
        }.map(\.id))
        row.orchestration = run
        put(row)
        trace(turn, action, detail: text)
    }

    mutating func orchestrationItem(_ item: ItemRecord) {
        guard let turn = item.turnID, var row = state.threads[item.threadID],
              var run = row.orchestration, run.evaluating == turn else { return }
        if let plan = item.plan {
            let steps = plan.steps.map { PlanDetails.Step(text: String($0.text.prefix(256)), status: $0.status) }
            guard steps != run.steps else { return }
            run.steps = steps
            trace(turn, "plan", detail: steps.first { $0.status != .completed }?.text ?? "")
        } else if let command = item.command, let exit = command.exitCode {
            // A different successful command does not erase an earlier failed check.
            if let previous = state.items[item.id]?.command, previous.command == command.command, previous.exitCode == exit { return }
            let required = !run.policy.requiredCheck.isEmpty && command.command == run.policy.requiredCheck
            let check = required || command.command.range(of: #"(^|[ /])(test|check|verify|pytest|xcodebuild|lint|build|swift-test)([ .:/-]|$)"#,
                                  options: [.regularExpression, .caseInsensitive]) != nil
            guard check else { return }
            if run.invalidCommands.remove(item.id) != nil {
                row.orchestration = run
                put(row)
                return
            }
            let passed = exit == 0 && item.status == .completed &&
                (!required || command.cwd == nil || command.cwd == row.workspace.path)
            if required { run.checkPassed = passed }
            if !passed { run.needsGuidance = true }
            // Match the whole command without duplicating its arguments in thread state.
            let key = Data(SHA256.hash(data: Data(command.command.utf8)))
            run.progress.recordCheck(key, passed: passed)
            if !passed { run.failedChecks.insert(key) }
            else { run.failedChecks.remove(key) }
            if run.failedChecks.isEmpty { run.needsGuidance = false }
            trace(turn, passed ? "checkPassed" : "checkFailed", detail: required ? run.policy.requiredCheck : String(exit))
        } else { return }
        run.report = nil
        run.remaining = []
        run.evidence = ""
        row.orchestration = run
        put(row)
    }

    private func canRetryStart(_ row: ThreadRecord, _ turn: TurnRecord) -> Bool {
        guard turn.retryWithoutRollback, turn.providerAccepted == false, turn.nativeTurnID == nil,
              let code = turn.error?.code, [VPErrorCode.providerSessionLost, VPErrorCode.providerProcessExited].contains(code),
              row.lifecycle == .active, row.taskID == nil, turn.usage == nil,
              !row.workspace.isGit || (turn.checkpointAfter != nil && turn.changeStats?.files == 0),
              turn.inputItemIDs.count == 1, let input = turn.inputItemIDs.first.flatMap({ state.items[$0] }),
              input.kind == .userMessage, input.attachments?.isEmpty != false, input.threadRefs?.isEmpty != false,
              !state.requests.values.contains(where: { $0.turnID == turn.id || ($0.presentThreadID == row.id && $0.status == .open) }),
              !state.items.values.contains(where: {
                  $0.turnID == turn.id && [.toolCall, .fileChange, .command, .assistantMessage].contains($0.kind)
              }) else { return false }
        return true
    }

    mutating func integrationChanged(_ id: ThreadID) {
        guard let row = state.threads[id], let turn = row.activeTurnID ?? row.lastTurnID else { return }
        invalidateWorkspaceEvidence(id, turn: turn)
    }

    mutating func invalidateWorkspaceEvidence(_ id: ThreadID, turn: TurnID, checkpoint: Bool = false) {
        guard let root = state.orchestrationRoot(id), var row = state.threads[root],
              id == root || row.workspace.path == state.threads[id]?.workspace.path,
              var run = row.orchestration else { return }
        if checkpoint, run.editedTurn == turn, let record = state.turns[turn],
           (record.changeStats?.files ?? 0) <= (record.attributedPaths?.count ?? 0) { return }
        let hadEvidence = run.report != nil || run.checkPassed || !run.evidence.isEmpty
        run.invalidateEvidence()
        run.editedTurn = turn
        for item in state.items.values where item.threadID == root && item.kind == .command && item.status == .inProgress {
            run.invalidCommands.insert(item.id)
        }
        if ["verified", "met"].contains(run.phase) { run.phase = "unverified" }
        row.orchestration = run
        put(row)
        if hadEvidence { trace(run.evaluating ?? row.lastTurnID ?? turn, "invalidated") }
    }

    mutating func accountUsage(_ turn: TurnRecord, next: Usage) {
        guard let id = state.orchestrationRoot(turn.threadID), var row = state.threads[id],
              var run = row.orchestration else { return }
        func sum(_ value: Usage) -> UInt64 {
            let (total, overflow) = value.inputTokens.addingReportingOverflow(value.outputTokens)
            return overflow ? .max : total
        }
        let old = sum(turn.usage ?? Usage())
        let (total, overflow) = (run.tokens - min(run.tokens, old)).addingReportingOverflow(sum(next))
        run.tokens = overflow ? .max : total
        row.orchestration = run
        put(row, bump: false)
    }

    /// Observe only the roots touched by this batch, after all provider events
    /// and delegation returns. The clock counts overlapping worker time once.
    mutating func settleOrchestration() {
        var roots = Set<ThreadID>()
        for key in order {
            switch key {
            case let .turn(id):
                if let turn = state.turns[id], let root = state.orchestrationRoot(turn.threadID) {
                    roots.insert(root)
                    if turn.status.isTerminal, turn.startedAt != nil, turn.usage == nil,
                       var row = state.threads[root], row.orchestration?.missingUsage == false {
                        row.orchestration?.missingUsage = true
                        put(row, bump: false)
                    }
                }
            case let .thread(id):
                if let root = state.orchestrationRoot(id) { roots.insert(root) }
            default: break
            }
        }
        for id in roots.sorted() {
            guard var row = state.threads[id], var run = row.orchestration else { continue }
            let active = state.turns.values.contains {
                ($0.status == .starting || $0.status == .running) && state.orchestrationRoot($0.threadID) == id
            }
            if let start = run.activeSince, !active {
                run.elapsed += max(0, now.timeIntervalSince(start))
                run.activeSince = nil
            } else if active && run.activeSince == nil { run.activeSince = now }
            if run.needsGuidance, let tid = run.evaluating, run.guidedTurn != tid,
               run.policy.continuations > 0, !run.stopped, state.canSteer(id), row.queuedTurnIDs.isEmpty,
               let turn = state.turns[tid], turn.status == .running, let session = turn.sessionID,
               !state.requests.values.contains(where: { $0.presentThreadID == id && $0.status == .open }) {
                run.guidedTurn = tid
                run.needsGuidance = false
                // An ephemeral hint has no user item. A rejected steer cannot be requeued as user input.
                let hint = TurnInput(itemID: mint.next(), text: """
                    Veil observed a failed check. Inspect its output before continuing, adapt the plan if needed,
                    and rerun the same check after repairs. Respect user scope and approval requirements.
                    """)
                enqueue(.steerTurn(sessionID: session, turnID: tid, input: hint), lane: id)
                trace(tid, "redirect")
            }
            if run != row.orchestration {
                row.orchestration = run
                put(row, bump: false)
            }
            if run.phase == "waiting", !hasPendingChildren(id), row.queuedTurnIDs.isEmpty, row.activeTurnID == nil {
                run.phase = "blocked"
                row.orchestration = run
                put(row)
            }
            guard let tid = run.evaluating, row.activeTurnID == nil, row.settlingTurnID == nil,
                  let turn = state.turns[tid], turn.status.isTerminal else { continue }
            run.evaluating = nil
            run.needsGuidance = false
            let pending = hasPendingChildren(id)
            let report = run.report
            let openSteps = run.steps.filter { $0.status != .completed }
            let needsCheck = !run.policy.requiredCheck.isEmpty && !run.checkPassed
            let missing = report?.remaining.first ?? openSteps.first?.text ?? (needsCheck ? run.policy.requiredCheck : nil)
            let incomplete = report?.verdict == .incomplete || !openSteps.isEmpty || needsCheck
            let changed = turn.selection.instance != row.selection.instance
            var resume = false
            var pause: ContinuationProgress.Pause?
            if run.stopped || turn.status == .interrupted || turn.stopRequested == true || turn.rolledBack == true {
                run.phase = "stopped"
            } else if pending {
                run.phase = "waiting"
            } else if !row.queuedTurnIDs.isEmpty {
                run.phase = "queued"
            } else if turn.status == .failed {
                let retry = !changed && !run.retried && run.continuations < run.policy.continuations &&
                    canRetryStart(row, turn)
                run.phase = retry ? "retryStart" : "blocked"
                run.retried = run.retried || retry
                resume = retry
            } else if turn.status != .completed || report?.verdict == .blocked || changed ||
                        (row.workspace.isGit && turn.checkpointAfter == nil) {
                run.phase = "blocked"
            } else if !run.failedChecks.isEmpty || incomplete {
                run.phase = "incomplete"
                if run.policy.continuations > 0, row.lifecycle == .active, row.taskID == nil,
                   !state.requests.values.contains(where: { $0.presentThreadID == id && $0.status == .open }) {
                    pause = run.progress.evaluate(completedSteps: run.steps.count - openSteps.count,
                                                  remaining: report?.remaining.count,
                                                  changedFiles: turn.changeStats?.files ?? 0)
                    if let pause { run.phase = pause.rawValue }
                    else { resume = run.continuations < run.policy.continuations }
                }
            } else {
                run.phase = report?.verdict == .met ? (run.checkPassed ? "verified" : "met") : "unverified"
            }
            row.orchestration = run
            put(row)
            trace(tid, run.phase, detail: missing ?? turn.error?.code ?? "")
            if let pause {
                var notice = newItem(thread: id, turn: tid, kind: .notice, status: .completed)
                notice.notice = NoticeRecord(code: "orchestration." + pause.rawValue)
                put(notice)
            }
            if resume {
                let reason = if run.phase == "retryStart" { "The provider failed before accepting this request. Retry once." }
                    else if !run.failedChecks.isEmpty { "Verification failed. Inspect the failure and change approach." }
                    else if needsCheck { "The required check has no current passing result." }
                    else { "An acceptance item remains open." }
                let message = MessageInput(text: """
                    Veil bounded continuation. \(reason) Recheck the latest user goal and remaining plan.
                    Do not repeat completed or uncertain operations. Stop if blocked or if human approval is needed.
                    """, notice: .init(code: "orchestration.continue"))
                do {
                    var next = self
                    _ = try next.send(id, message, delivery: .queue, route: nil)
                    self = next
                }
                catch {
                    row.orchestration?.phase = "blocked"
                    put(row)
                    trace(tid, "blocked")
                }
            }
        }
    }
}
