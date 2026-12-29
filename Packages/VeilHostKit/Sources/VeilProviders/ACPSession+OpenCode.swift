import Foundation
import VeilEngine

extension ACPSubagentFormat {
    func isChildTool(_ call: JSONValue) -> Bool {
        self == .opencode && call["_meta"]?["opencode/child-session"] != nil
    }
}

extension ACPSession {
    func handleChildNotification(_ method: String, _ params: JSONValue) -> Bool {
        if profile.subagentFormat == .minimax {
            guard method == "mcode/session/delegation_update" else { return false }
            let changes = state.withLock { state -> [SubagentChange] in
                guard !state.sessionID.isEmpty, !state.closed,
                      params["sessionId"]?.string == state.sessionID else { return [] }
                return state.minimaxChildren.receiveDelegationUpdate(params, activeTurn: state.receivingTurn)
            }
            emitSubagentChanges(changes)
            return true
        }
        guard profile.subagentFormat == .opencode, method == "opencode/session/child_update" else { return false }
        let changes = state.withLock { state -> [SubagentChange] in
            guard !state.sessionID.isEmpty, !state.closed,
                  params["rootSessionId"]?.string == state.sessionID else { return [] }
            return state.openCodeChildren.receive(params, activeTurn: state.turn)
        }
        emitSubagentChanges(changes)
        return true
    }

    /// Only a known MiniMax call may complete outside a prompt. Never
    /// start a new card or cache ordinary tool updates on a closed turn.
    func handleChildToolCall(call: JSONValue, id: String, turn: String?) -> Bool {
        if profile.subagentFormat == .minimax {
            let outcome = state.withLock { state -> (Bool, [SubagentChange]) in
                let owned = state.minimaxChildren.owns(callID: id)
                guard !state.closed, owned || turn != nil,
                      let origin = turn ?? state.lastCompletedTurn else { return (false, []) }
                let result = state.minimaxChildren.toolCall(call: call, turn: origin, activeTurn: state.receivingTurn)
                return (owned || result.handled, result.changes)
            }
            emitSubagentChanges(outcome.1)
            return outcome.0
        }
        guard let turn, profile.subagentFormat == .opencode else { return false }
        let isLaunch = state.withLock { $0.openCodeChildren.owns(callID: id) }
            || ACPSubagentFormat.opencode.isLaunch(call)
        guard isLaunch else { return false }
        let changes = state.withLock { state in
            state.openCodeChildren.launch(call: call, turn: turn, activeTurn: state.turn)
        }
        emitSubagentChanges(changes)
        return true
    }

    func emitSubagentChanges(_ changes: [SubagentChange]) {
        for change in changes {
            switch change.kind {
            case .started: emit(.itemStarted(change.item), turn: change.turn)
            case .updated: emit(.itemUpdated(change.item), turn: change.turn)
            case .completed: emit(.itemCompleted(change.item), turn: change.turn)
            }
        }
    }
}

extension ACPSession.State {
    /// OpenCode child sessions run in the background and can ask for tool
    /// permission after the parent prompt returned. Reuse the last turn so
    /// auto-approval and decision routing still work instead of cancelling.
    func permissionTurn(subagentFormat: ACPSubagentFormat?) -> String? {
        receivingTurn ?? (subagentFormat == .opencode || subagentFormat == .minimax ? lastCompletedTurn : nil)
    }
}
