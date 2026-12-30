import Foundation

public enum IdleCompactionAction: Sendable, Equatable {
    case none
    case ask
    case autoCompact
}

/// Evaluates whether an idle, high-occupancy thread should prompt for compaction,
/// automatically compact before prompt-cache expiry, or stay untouched (THR-16).
public enum IdleCompactionEvaluator {
    /// Start this long before the cache lapses, leaving time to resume the session and compact.
    public static let cacheLead: TimeInterval = 120
    /// Past this, the cache is gone and compacting pays a full uncached read: ask instead.
    public static let cacheGrace: TimeInterval = 600
    /// Below this a cold read is cheap; an unattended compaction would cost more than it saves.
    public static let minimumAutoTokens: UInt64 = 100_000

    public static func evaluate(
        thread: ThreadRecord,
        instance: InstanceRecord,
        now: Date,
        idleThreshold: TimeInterval = 300,
        cacheExpiresAt: Date? = nil
    ) -> IdleCompactionAction {
        guard instance.capabilities.compaction,
              thread.activeTurnID == nil,
              thread.lifecycle == .active,
              let context = thread.context,
              let window = context.usage.windowTokens, window > 0 else {
            return .none
        }

        let occupancy = Double(context.usage.usedTokens) / Double(window)
        guard occupancy >= 0.70 else { return .none }

        let mode = instance.preferences.idleCompactionMode ?? "ask"
        switch mode {
        case "never":
            return .none
        case "auto":
            guard instance.capabilities.reportsCacheExpiry == true,
                  context.usage.usedTokens >= minimumAutoTokens else { return .none }
            if let expiry = cacheExpiresAt ?? context.usage.cacheExpiresAt {
                let remaining = expiry.timeIntervalSince(now)
                if remaining > cacheLead { return .none }
                return remaining >= -cacheGrace ? .autoCompact : .ask
            }
            let lastActivity = thread.turnCompletedAt ?? thread.updatedAt
            return now.timeIntervalSince(lastActivity) >= idleThreshold ? .autoCompact : .none
        default:
            let lastActivity = thread.turnCompletedAt ?? thread.updatedAt
            return now.timeIntervalSince(lastActivity) >= idleThreshold ? .ask : .none
        }
    }
}

extension DecisionContext {
    mutating func evaluateIdleCompactions(idleThreshold: TimeInterval) {
        for threadID in state.threads.keys.sorted() {
            // A team chat has one session per member and no single window to watch.
            guard var thread = state.threads[threadID],
                  thread.chat == nil,
                  thread.delegation == nil,
                  thread.pipeline == nil,
                  thread.activeTurnID == nil,
                  thread.settlingTurnID == nil,
                  thread.queuedTurnIDs.isEmpty,
                  let lastTurnID = thread.lastTurnID,
                  // A maintenance turn can finish above the threshold or fail
                  // with its original reading. Neither warrants another pass.
                  let lastTurn = state.turns[lastTurnID], !lastTurn.compaction,
                  lastTurn.sessionID == thread.activeSessionID, lastTurn.ordinal == thread.context?.turnOrdinal,
                  thread.lastIdleCompactionTurnID != lastTurnID,
                  !state.requests.values.contains(where: { $0.threadID == threadID && $0.status == .open }),
                  let instance = state.instances[thread.selection.instance] else {
                continue
            }

            let action = IdleCompactionEvaluator.evaluate(
                thread: thread,
                instance: instance,
                now: now,
                idleThreshold: idleThreshold
            )
            switch action {
            case .none:
                continue
            case .autoCompact:
                thread.lastIdleCompactionTurnID = lastTurnID
                put(thread)
                _ = try? send(threadID, MessageInput(text: "/compact"), delivery: .queue, route: nil)
            case .ask:
                thread.lastIdleCompactionTurnID = lastTurnID
                put(thread)
                var noticeItem = newItem(thread: threadID, turn: nil, kind: .notice, status: .completed)
                noticeItem.notice = NoticeRecord(
                    code: "thread.idle_compaction_suggested",
                    args: [
                        "used": String(thread.context?.usage.usedTokens ?? 0),
                        "window": String(thread.context?.usage.windowTokens ?? 0),
                    ]
                )
                put(noticeItem)
            }
        }
    }

    /// A compaction turn carries no conversation of its own; when it fails,
    /// is interrupted, or is skipped ahead of a queued message, preserve sync
    /// continuity for non-closed sessions already caught up to the prior turn.
    mutating func preserveSyncAcrossUnrunCompaction(in thread: ThreadRecord, turn: TurnRecord) {
        guard turn.compaction, turn.handoffDeferred != true, turn.ordinal > 1 else { return }
        let cutoff = state.items.values.lazy.filter { $0.turnID == turn.id }.map(\.ordinal).max() ?? 0
        let candidates: [SessionID] = if let sessionID = turn.sessionID {
            [sessionID]
        } else {
            state.sessions.values
                .filter { $0.threadID == thread.id && $0.status != .closed && $0.nativeSessionID != nil }
                .map(\.id)
                .sorted()
        }
        for id in candidates {
            guard var session = state.sessions[id],
                  session.status != .closed, session.nativeSessionID != nil,
                  thread.seenTurns(session) == turn.ordinal - 1 else { continue }
            session.lastSyncedTurnOrdinal = turn.ordinal
            session.lastSyncedOrdinal = max(session.lastSyncedOrdinal, cutoff)
            put(session)
        }
    }
}
