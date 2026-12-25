import Foundation
import VeilProtocol

/// One completion's observations. Live identity is used only for deduplication.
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
    func remaining(at now: Date) -> Double? {
        let windows = usage.filter { window in
            window.usedPercent.isFinite && window.usedPercent >= 0 && (window.resetsAt.map { $0 > now } ?? true)
        }
        let base = windows.filter { !$0.isBonus }.map { max(0, 100 - $0.usedPercent) }.min()
        let bonus = windows.filter(\.isBonus).map { max(0, 100 - $0.usedPercent) }.max()
        return [base, bonus].compactMap { $0 }.max()
    }
}

extension DecisionContext {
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
        let model = source.models.first { $0.id == modelID }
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

        let mode = source.capabilities.effectiveMode(thread.runtimeMode)
        var unavailable = false
        var candidates: [(record: InstanceRecord, remaining: Double, busy: Int)] = []
        let active = state.turns.values.filter { $0.status.isActive }.map { $0.selection.instance }
        let load = Dictionary(grouping: active, by: { $0 })
        for other in state.instances.values where other.driver == source.driver && other.id != source.id && !other.capabilities.isSynthetic {
            if turn.quotaAttempts?.contains(other.id) == true { continue }
            let check = checks?[other.id]
            guard other.state.isRunnable, other.authMode == source.authMode, other.cloudProvider == source.cloudProvider,
                  other.capabilities.effectiveMode(thread.runtimeMode) == mode, other.capabilities.permissionModes.contains(mode),
                  checks == nil || (check?.eligible == true && check?.revision == other.environmentRevision),
                  let model, let modelID, let target = other.models.first(where: { $0.id == modelID }),
                  target.providerID == model.providerID, target.promptLoginTarget == model.promptLoginTarget,
                  target.supportsInteractiveApproval == model.supportsInteractiveApproval,
                  target.supportsExternalMCP == model.supportsExternalMCP else {
                unavailable = true
                continue
            }
            if turn.selection.options[VPSelectionOption.serviceTier] == nil, target.defaultServiceTier != model.defaultServiceTier {
                unavailable = true
                continue
            }
            if let effort = turn.selection.options[VPSelectionOption.effort], !effort.isEmpty, !target.efforts.contains(effort) {
                unavailable = true
                continue
            }
            if let tier = turn.selection.options[VPSelectionOption.serviceTier], !tier.isEmpty,
               !target.serviceTiers.contains(where: { $0.id == tier }) {
                unavailable = true
                continue
            }
            if let block = state.accountCooldowns[other.id]?[key], block.revision == other.environmentRevision { continue }
            let account = check?.account ?? (checks == nil ? other.account : nil)
            if let live = current?.account, let name = live.accountName, !name.isEmpty,
               name == account?.accountName, live.workspaceName == account?.workspaceName { continue }
            let remaining = account?.remaining(at: now)
            guard remaining != 0 else { continue }
            candidates.append((other, remaining ?? -1, load[other.id]?.count ?? 0))
        }
        let best = candidates.min {
            (-$0.remaining, $0.busy, $0.record.isDefault ? 0 : 1, $0.record.id) <
            (-$1.remaining, $1.busy, $1.record.isDefault ? 0 : 1, $1.record.id)
        }
        var notice = newItem(thread: thread.id, turn: turn.id, kind: .notice, status: .completed)
        if let next = best?.record {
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
