import Foundation
import VeilProtocol

extension EngineState {
    /// Resolve default delivery against the active speaker, never a future route.
    public func canSteer(_ threadID: ThreadID) -> Bool {
        guard let active = threads[threadID]?.activeTurnID, let turn = turns[active],
              turn.status == .running || turn.status == .waitingRequest,
              turn.stopRequested != true, !turn.compaction, let session = turn.sessionID.flatMap({ sessions[$0] })
        else { return false }
        return instances[session.instanceID]?.capabilities.steer == true
    }
}

extension DecisionContext {
    /// A steer needs a turn the agent has acknowledged and the user has not
    /// stopped. Otherwise (still starting, stopping, or nothing running) it is
    /// queued instead of refused: clients decide on a snapshot that may be a
    /// moment old, and a retry would carry the same stale choice.
    func effectiveDelivery(_ delivery: Delivery, in threadID: ThreadID) -> Delivery {
        guard delivery == .steer, let thread = state.threads[threadID] else { return delivery }
        guard let activeID = thread.activeTurnID, let turn = state.turns[activeID],
              turn.status == .running || turn.status == .waitingRequest, turn.stopRequested != true,
              turn.sessionID != nil else { return .queue }
        return .steer
    }

    mutating func wakeForSteer(_ threadID: ThreadID) {
        guard var thread = state.threads[threadID], thread.lifecycle == .later else { return }
        wake(&thread)
        put(thread)
    }

    /// The steer did not reach the agent. Its timeline item already says the
    /// message was sent, so it becomes the input of a follow-up turn for the
    /// same agent, like declined-request feedback that cannot be steered in.
    mutating func requeueFailedSteer(_ steeredTurnID: TurnID, input: TurnInput) {
        guard var item = state.items[input.itemID], item.turnID == steeredTurnID, item.status == .completed,
              let original = state.turns[steeredTurnID],
              var thread = state.threads[item.threadID],
              thread.lifecycle != .archived,
              let target = state.instances[original.selection.instance], target.state != .unsupported else { return }
        let turnID: TurnID = mint.next()
        item.turnID = turnID
        item.updatedAt = now
        put(item)
        wake(&thread)
        let followUp = TurnRecord(id: turnID, threadID: thread.id, ordinal: thread.nextTurnOrdinal, status: .queued,
                                  selection: original.selection, isRouted: original.isRouted, role: original.role,
                                  inputItemIDs: [item.id], queuedAt: now, pendingInput: [input])
        thread.nextTurnOrdinal += 1
        thread.queuedTurnIDs.append(turnID)
        put(thread)
        put(followUp)
        var notice = newItem(thread: thread.id, turn: nil, kind: .notice, status: .completed)
        notice.notice = NoticeRecord(code: "turn.steer_queued")
        put(notice)
        schedule()
    }
}
