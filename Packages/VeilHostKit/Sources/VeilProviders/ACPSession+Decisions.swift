import Foundation
import VeilEngine

extension ACPSession {
    struct Pending {
        var id: JSONValue
        var options: [JSONValue]
        var respond: @Sendable ([JSONValue], RequestDecision) -> JSONValue = ACPMapping.permissionResult
        var question: AgentRequest?
    }

    func cancelPendingRequests() {
        // The protocol asks clients to settle open permission requests on cancel.
        let (pending, turn) = state.withLock { state -> ([(String, Pending)], String?) in
            defer { state.pending = [:] }
            return (Array(state.pending), state.turn)
        }
        for (native, request) in pending {
            rpc.respond(id: request.id, result: ["outcome": ["outcome": "cancelled"]])
            emit(.requestWithdrawn(nativeRequestID: native), turn: turn)
        }
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        _ = try await sendDecision(nativeRequestID, decision)
    }

    func deliverDecision(requestID: RequestID, nativeRequestID: String, kind: RequestKind,
                         decision: RequestDecision) async throws -> DecisionDelivery {
        try await sendDecision(nativeRequestID, decision)
    }

    private func sendDecision(_ nativeRequestID: String, _ decision: RequestDecision) async throws -> DecisionDelivery {
        guard let pending = state.withLock({ $0.pending.removeValue(forKey: nativeRequestID) }) else { throw DecisionSendError.notPending }
        if let question = pending.question, case let .interruption(_, resolve) = profile.extensions.permissions.userInput {
            // Release the original waiter after the peer has handled the
            // question. Never also select an approval option.
            defer { rpc.respond(id: pending.id, result: ["outcome": ["outcome": "cancelled"]]) }
            return try await resolve(rpc, sessionID, question, decision)
        }
        let result = pending.respond(pending.options, decision)
        guard rpc.writeResponse(id: pending.id, result: result) else { throw DecisionSendError.incompleteWrite }
        if decision.kind == .cancel {
            try? await interrupt()
        }
        return .sent
    }
}
