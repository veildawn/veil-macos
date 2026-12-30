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

    mutating func reorderQueuedTurn(_ threadID: ThreadID, turnID: TurnID, move: QueueMove, reschedule: Bool = true) throws {
        var thread = try thread(threadID)
        guard let turn = state.turns[turnID], turn.threadID == threadID else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "turn_id"])
        }
        guard turn.status == .queued, let index = thread.queuedTurnIDs.firstIndex(of: turnID) else {
            throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
        }
        // A reset continuation can itself be waiting for a concurrency slot.
        let firstMovable = state.hasQueuedResume(thread) ? 1 : 0
        guard index >= firstMovable else {
            if reschedule { schedule() }
            return
        }
        let target = switch move {
        case .up: max(firstMovable, index - 1)
        case .down: min(thread.queuedTurnIDs.count - 1, index + 1)
        case .next: firstMovable
        }
        if target != index {
            // Handoffs, checkpoints and clients use turn ordinals as execution order.
            // Rotate only the pending slots, preserving gaps left by cancellations.
            let range = min(index, target)...max(index, target)
            let slots = try thread.queuedTurnIDs[range].map { id -> UInt32 in
                guard let queued = state.turns[id], queued.status == .queued, queued.threadID == threadID else {
                    throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
                }
                return queued.ordinal
            }
            thread.queuedTurnIDs.remove(at: index)
            thread.queuedTurnIDs.insert(turnID, at: target)
            for (id, ordinal) in zip(thread.queuedTurnIDs[range], slots) {
                guard var queued = state.turns[id] else { throw DomainError(VPErrorCode.hostInternal) }
                queued.ordinal = ordinal
                put(queued)
            }
            put(thread)
        }
        // A new head may be runnable even if the previous one was blocked.
        if reschedule { schedule() }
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
