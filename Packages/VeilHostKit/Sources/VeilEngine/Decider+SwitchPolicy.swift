import Foundation
import VeilProtocol

/// One account's observations. Live identity is used only for deduplication.
package struct QuotaCheck: Sendable, Equatable {
    package var revision: UInt64?
    package var eligible: Bool
    package var account: AccountInfo?

    package init(_ record: InstanceRecord, eligible: Bool, account: AccountInfo? = nil) {
        revision = record.environmentRevision
        self.eligible = eligible
        self.account = account
    }
}

struct AccountCooldown: Sendable, Equatable {
    let revision: UInt64?
    let until: Date
}

extension AccountInfo {
    package func remaining(at now: Date) -> Double? {
        let windows = usage.filter { window in
            window.usedPercent.isFinite && window.usedPercent >= 0 && (window.resetsAt.map { $0 > now } ?? true)
        }
        let base = windows.filter { !$0.isBonus }.map { max(0, 100 - $0.usedPercent) }.min()
        let bonus = windows.filter(\.isBonus).map { max(0, 100 - $0.usedPercent) }.max()
        return [base, bonus].compactMap { $0 }.max()
    }
}

// Keep large model and selection snapshots off the stack of every command.
package final class InitialQuota: Sendable {
    package let selection: ModelSelection
    package let model: ModelInfo
    package let checks: [InstanceID: QuotaCheck]

    package init(selection: ModelSelection, model: ModelInfo, checks: [InstanceID: QuotaCheck]) {
        self.selection = selection
        self.model = model
        self.checks = checks
    }
}

extension InstanceRecord {
    func canReplace(_ source: InstanceRecord, model: ModelInfo, selection: ModelSelection, mode: RuntimeMode) -> Bool {
        let effective = source.capabilities.effectiveMode(mode)
        guard driver == source.driver, id != source.id, !capabilities.isSynthetic, state.isRunnable,
              authMode == source.authMode, cloudProvider == source.cloudProvider,
              proxyConfig == source.proxyConfig,
              capabilities.effectiveMode(mode) == effective, capabilities.permissionModes.contains(effective),
              let target = models.first(where: { $0.id == model.id }),
              target.providerID == model.providerID, target.promptLoginTarget == model.promptLoginTarget,
              target.supportsInteractiveApproval == model.supportsInteractiveApproval,
              target.supportsExternalMCP == model.supportsExternalMCP else { return false }
        if selection.options[VPSelectionOption.serviceTier] == nil, target.defaultServiceTier != model.defaultServiceTier { return false }
        if let effort = selection.options[VPSelectionOption.effort], !effort.isEmpty, !target.efforts.contains(effort) { return false }
        if let tier = selection.options[VPSelectionOption.serviceTier], !tier.isEmpty,
           !target.serviceTiers.contains(where: { $0.id == tier }) { return false }
        return true
    }
}

extension ThreadRecord {
    fileprivate var canChooseInitialAccount: Bool {
        nextTurnOrdinal == 1 && activeSessionID == nil && lastTurnID == nil && parentThreadID == nil &&
            forkedFromThreadID == nil && importedThroughOrdinal == nil && taskID == nil &&
            chat == nil && pipeline == nil && delegation == nil
    }
}

extension EngineState {
    fileprivate func isCoolingDown(_ record: InstanceRecord, model: String, at now: Date) -> Bool {
        guard let block = accountCooldowns[record.id]?[model] else { return false }
        return block.revision == record.environmentRevision && block.until > now
    }

    /// Skip I/O entirely unless this command could start a fresh conversation on another account.
    package func initialQuotaRequest(for command: Command, at now: Date)
        -> (selection: ModelSelection, source: InstanceRecord, model: ModelInfo, blocked: Bool, candidates: [InstanceRecord])? {
        guard config.autoSwitchAccount else { return nil }
        let selection: ModelSelection, mode: RuntimeMode, message: MessageInput
        switch command {
        case let .createThread(spec):
            guard let initial = spec.initialMessage, spec.initialRoute == nil, spec.chat == nil, spec.delegation == nil,
                  spec.sideChatParent == nil, spec.forkedFromThreadID == nil, spec.importedHistory.isEmpty else { return nil }
            (selection, mode, message) = (spec.selection, spec.runtimeMode, initial)
        case let .sendMessage(id, input, delivery, route):
            guard delivery != .steer, route == nil, let thread = threads[id], thread.canChooseInitialAccount else { return nil }
            (selection, mode, message) = (thread.selection, thread.runtimeMode, input)
        default: return nil
        }
        guard message.role == nil, message.notice == nil, !DecisionContext.isSlashCommand(message.text),
              let source = instances[selection.instance], source.state.isRunnable, !source.capabilities.isSynthetic,
              let model = source.models.first(where: { selection.model == nil ? $0.isDefault : $0.id == selection.model }) else { return nil }
        let candidates = instances.values.filter {
            $0.canReplace(source, model: model, selection: selection, mode: mode) && !isCoolingDown($0, model: model.id, at: now)
        }
        guard !candidates.isEmpty else { return nil }
        return (selection, source, model, isCoolingDown(source, model: model.id, at: now), candidates)
    }
}

extension DecisionContext {
    /// Revalidate after the host's asynchronous reads. A concurrent send or
    /// selection change wins. Never try an unknown balance speculatively.
    mutating func chooseInitialAccount(_ quota: InitialQuota, thread: inout ThreadRecord) {
        guard config.autoSwitchAccount, thread.canChooseInitialAccount, thread.selection == quota.selection,
              let source = state.instances[thread.selection.instance], source.state.isRunnable, !source.capabilities.isSynthetic,
              source.models.first(where: { thread.selection.model == nil ? $0.isDefault : $0.id == thread.selection.model }) == quota.model,
              let current = quota.checks[source.id], current.revision == source.environmentRevision, current.eligible,
              state.isCoolingDown(source, model: quota.model.id, at: now) || current.account?.remaining(at: now) == 0,
              let next = bestAlternative(for: thread.selection, on: source, mode: thread.runtimeMode,
                                         checks: quota.checks, excluding: [], requireQuota: true).record else { return }
        thread.selection.instance = next.id
        thread.selection.model = quota.model.id
        put(thread)
    }

    private func bestAlternative(for selection: ModelSelection, on source: InstanceRecord, mode: RuntimeMode,
                                 checks: [InstanceID: QuotaCheck]?, excluding: [InstanceID], requireQuota: Bool)
        -> (record: InstanceRecord?, unavailable: Bool) {
        let model = source.models.first { selection.model == nil ? $0.isDefault : $0.id == selection.model }
        let current = checks?[source.id]
        var unavailable = false
        var candidates: [(record: InstanceRecord, remaining: Double, busy: Int)] = []
        let active = state.turns.values.filter { $0.status.isActive }.map { $0.selection.instance }
        let load = Dictionary(grouping: active, by: { $0 })
        for other in state.instances.values where other.driver == source.driver && other.id != source.id && !other.capabilities.isSynthetic {
            if excluding.contains(other.id) { continue }
            let check = checks?[other.id]
            guard let model, other.canReplace(source, model: model, selection: selection, mode: mode),
                  checks == nil || (check?.eligible == true && check?.revision == other.environmentRevision) else {
                unavailable = true
                continue
            }
            if state.isCoolingDown(other, model: model.id, at: now) { continue }
            let account = check?.account ?? (checks == nil ? other.account : nil)
            if let live = current?.account, let name = live.accountName, !name.isEmpty,
               name == account?.accountName, live.workspaceName == account?.workspaceName { continue }
            let remaining = account?.remaining(at: now)
            guard remaining != 0, !requireQuota || remaining != nil else { continue }
            candidates.append((other, remaining ?? -1, load[other.id]?.count ?? 0))
        }
        let best = candidates.min {
            (-$0.remaining, $0.busy, $0.record.isDefault ? 0 : 1, $0.record.id) <
            (-$1.remaining, $1.busy, $1.record.isDefault ? 0 : 1, $1.record.id)
        }
        return (best?.record, unavailable)
    }

    mutating func continueAfterAccountSwitch(_ id: ThreadID, previous: TurnRecord) {
        var message = MessageInput(text: """
            Continue the interrupted task from where it stopped. Check the current workspace and previous actions first.
            Do not repeat completed work. If an action's outcome is uncertain, verify it before retrying.
            Keep the original instructions and approval requirements.
            """)
        message.notice = NoticeRecord(code: "quota.continue")
        let attempted = (previous.quotaAttempts ?? []) + [previous.selection.instance]
        _ = try? send(id, message, delivery: .queue, route: nil, quotaAttempts: attempted)
    }

    mutating func rotateExhaustedAccount(thread: inout ThreadRecord, turn: TurnRecord, outcome: TurnOutcome,
                                         checks: [InstanceID: QuotaCheck]?) {
        guard thread.delegation == nil, thread.pipeline == nil, thread.chat == nil,
              !turn.isRouted, turn.role == nil, !turn.compaction,
              let source = state.instances[turn.selection.instance], !source.capabilities.isSynthetic,
              thread.selection.instance == source.id,
              Self.model(thread.selection, on: source)?.id == Self.model(turn.selection, on: source)?.id,
              thread.selection.options == turn.selection.options else { return }
        if let taskID = thread.taskID, let task = state.tasks[taskID], case .member = task.assignee { return }
        let modelID = Self.model(turn.selection, on: source)?.id
        let current = checks?[source.id]
        if checks != nil, current == nil || current?.revision != source.environmentRevision { return }
        if case .limited = outcome {
            guard current?.account?.remaining(at: now) == 0 else { return }
        }

        // Refusals take precedence over lagging usage snapshots, including
        // when the provider cannot report a reset time.
        let key = modelID ?? ""
        state.accountCooldowns = state.accountCooldowns.compactMapValues { entries in
            let active = entries.filter { $0.value.until > now }
            return active.isEmpty ? nil : active
        }
        let expiry = turn.limitResetAt.flatMap { $0 > now ? $0 : nil } ?? now.addingTimeInterval(300)
        state.accountCooldowns[source.id, default: [:]][key] = AccountCooldown(revision: source.environmentRevision, until: expiry)

        let (next, unavailable) = bestAlternative(for: turn.selection, on: source, mode: thread.runtimeMode,
                                                  checks: checks, excluding: turn.quotaAttempts ?? [], requireQuota: false)
        var notice = newItem(thread: thread.id, turn: turn.id, kind: .notice, status: .completed)
        if let next {
            thread.selection.instance = next.id
            thread.selection.model = modelID
            if let taskID = thread.taskID, var task = state.tasks[taskID], case .agent = task.assignee {
                task.assignee = .agent(selection: thread.selection, driver: next.driver, model: modelID)
                put(task)
            }
            thread.limitResetAt = nil
            thread.resumeAfterResetAt = nil
            for id in thread.queuedTurnIDs {
                guard var queued = state.turns[id], !queued.isRouted, queued.role == nil, !queued.compaction,
                      queued.selection == turn.selection else { continue }
                queued.selection = thread.selection
                put(queued)
            }
            var args: [String: String] = [:]
            if let label = next.displayName, !label.isEmpty { args["to"] = label }
            notice.notice = NoticeRecord(code: "quota.switched", args: args)
        } else {
            notice.notice = NoticeRecord(code: unavailable ? "quota.unavailable" : "quota.exhausted")
        }
        put(notice)
        thread.nextItemOrdinal = notice.ordinal + 1
    }
}
