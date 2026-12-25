import Foundation
import VeilEngine

extension ACPSession {
    func handleOpenCodeChildUpdate(_ params: JSONValue) {
        let changes = state.withLock { state -> [SubagentChange] in
            guard !state.sessionID.isEmpty, !state.closed,
                  params["rootSessionId"]?.string == state.sessionID else { return [] }
            return state.openCodeChildren.receive(params, activeTurn: state.turn)
        }
        emitSubagentChanges(changes)
    }

    /// Returns true when the tool call belongs to OpenCode's native `subagent`
    /// tool and must not fall through to ordinary tool mapping or plans.
    func handleOpenCodeToolCall(call: JSONValue, id: String, turn: String) -> Bool {
        let isLaunch = state.withLock { $0.openCodeChildren.owns(callID: id) }
            || ACPSubagentFormat.opencode.isLaunch(call)
        guard isLaunch else { return false }
        let changes = state.withLock { state in
            state.openCodeChildren.launch(call: call, turn: turn, activeTurn: state.turn)
        }
        emitSubagentChanges(changes)
        return true
    }

    private func emitSubagentChanges(_ changes: [SubagentChange]) {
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
        receivingTurn ?? (subagentFormat == .opencode ? lastCompletedTurn : nil)
    }
}
