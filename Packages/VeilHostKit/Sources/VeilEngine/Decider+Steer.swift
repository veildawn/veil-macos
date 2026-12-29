import Foundation
import VeilProtocol

extension EngineState {
    /// An ordinary follow-up belongs to the selected model. Steering it into a
    /// different session would bypass both the switch marker and the handoff.
    public func canSteer(_ threadID: ThreadID) -> Bool {
        guard let thread = threads[threadID], let active = thread.activeTurnID, let turn = turns[active],
              turn.status == .running || turn.status == .waitingRequest,
              turn.stopRequested != true, !turn.compaction, let session = turn.sessionID.flatMap({ sessions[$0] })
        else { return false }
        guard let instance = instances[session.instanceID], instance.capabilities.steer else { return false }
        // Members and roles speak with their own selection.
        if turn.role != nil { return true }
        guard thread.selection.instance == session.instanceID else { return false }
        if thread.selection == turn.selection { return true }
        var target = thread.selection
        DecisionContext.bindDefault(&target, on: instance)
        return DecisionContext.model(target, on: instance)?.id == DecisionContext.model(turn.selection, on: instance)?.id
            && DecisionContext.binding(target, on: instance) == DecisionContext.binding(turn.selection, on: instance)
    }
}

extension DecisionContext {
    /// A steer needs a turn the agent has acknowledged and the user has not
    /// stopped. Otherwise (still starting, stopping, or nothing running) it is
    /// queued instead of refused: clients decide on a snapshot that may be a
    /// moment old, and a retry would carry the same stale choice.
    func effectiveDelivery(_ delivery: Delivery, in threadID: ThreadID) -> Delivery {
        if delivery == .automatic { return state.canSteer(threadID) ? .steer : .queue }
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
        // The goal revision was applied when the user steered the live turn.
        // Re-deliver the message without applying a second append or undo.
        if item.kind == .userMessage, original.role == nil, !original.isRouted {
            thread.orchestration?.requeuedSteers.insert(item.id)
        }
        put(thread)
        put(followUp)
        var notice = newItem(thread: thread.id, turn: nil, kind: .notice, status: .completed)
        notice.notice = NoticeRecord(code: "turn.steer_queued")
        put(notice)
        schedule()
    }
}
