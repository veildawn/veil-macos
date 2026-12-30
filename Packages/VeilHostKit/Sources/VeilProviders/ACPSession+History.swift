import Foundation
import VeilEngine
import VeilProtocol

extension ACPSession {
    func openSessionRequest(params: JSONValue, resumeNativeSessionID: String?) async throws -> JSONValue {
        if let resume = resumeNativeSessionID {
            var resumed = params.object ?? [:]
            resumed["sessionId"] = .string(resume)
            if features.resume {
                return try await rpc.request("session/resume", .object(resumed), timeout: .seconds(120))
            } else if features.load {
                // Loading replays the history as updates; the timeline has it already.
                state.withLock { $0.loading = true }
                defer { state.withLock { $0.loading = false } }
                return try await rpc.request("session/load", .object(resumed), timeout: .seconds(120), orderedReply: true)
            } else {
                throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": profile.kind])
            }
        }
        return try await rpc.request("session/new", params, timeout: .seconds(120))
    }

    func recordBoundary(_ receipt: JSONValue, failed: Bool, turn: String) {
        // Some peers only identify the persisted user message in the prompt
        // receipt. Keep the original turn id for routing the remaining frames.
        guard let rollback = profile.extensions.rollback,
              let id = receipt[failed ? rollback.errorDataKey : rollback.resultKey]?.string,
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              state.withLock({ $0.turn == turn && $0.compactionTurn != turn }) else { return }
        emit(.turnStarted(nativeTurnID: rollback.boundary.encode(id)), turn: turn)
    }

    func rollback(_ target: ProviderRollback) async throws -> String? {
        guard let rollback = profile.extensions.rollback, target.turns > 0,
              let id = rollback.boundary.decode(target.nativeTurnID),
              state.withLock({ !$0.closed && !$0.sessionID.isEmpty && $0.turn == nil && $0.pending.isEmpty }) else {
            throw ProviderFailure(VPErrorCode.turnRollbackUnsupported, ["driver": profile.kind])
        }
        try await rollback.rewind(rpc, sessionID, id)
        state.withLock {
            $0.plans = ACPPlans()
            $0.turnUsage = ACPTurnUsage()
            $0.lastCompletedTurn = nil
            $0.compactionTurn = nil
        }
        return nil
    }

    func compact() async throws {
        guard profile.compaction else { throw ProviderFailure(VPErrorCode.turnCompactionUnsupported, ["driver": profile.kind]) }
        guard !rpc.isClosed, !state.withLock(\.closed) else { throw ProviderFailure(VPErrorCode.providerSessionLost) }
        guard state.withLock(\.turn) == nil else { throw ProviderFailure(VPErrorCode.threadBusy) }
        let method = profile.extensions.compactMethod?(features.metadata)
        if method != nil || profile.commandBridge {
            return await runTurn(compaction: true) { [self] _, queued in
                try await nativeCompaction(method: method, onQueued: queued)
            }
        }
        // agy can advertise commands after session/new or session/resume replies.
        // Match the catalog probe's grace period only when compaction needs it.
        let deadline = ContinuousClock.now + .milliseconds(1500)
        while state.withLock({ $0.commands == nil && !$0.closed }),
              !rpc.isClosed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try Task.checkCancellation()
        guard state.withLock({ !$0.closed && $0.commands?.contains("compact") == true }) else {
            throw ProviderFailure(VPErrorCode.turnCompactionUnsupported, ["driver": profile.kind])
        }
        let params: JSONValue = ["sessionId": sessionID, "prompt": [["type": "text", "text": "/compact"]]]
        await runPrompt(params, compaction: true)
    }

    private func nativeCompaction(method: String?, onQueued: @escaping @Sendable () -> Void) async throws -> TurnOutcome {
        let result: JSONValue
        do {
            if let method {
                result = try await rpc.request(method, ["sessionId": sessionID], timeout: .seconds(600),
                                               orderedReply: true, onQueued: onQueued)
            } else {
                result = try await bridgeReplies.send(timeout: .seconds(600), timedOutError: {
                    JSONRPCConnection.Failure.timedOut("_veil/compact")
                }) { [self] seq in
                    rpc.notify("_veil/compact", ["sessionId": sessionID, "seq": .int(seq)])
                    onQueued()
                    return true
                }
            }
        } catch JSONRPCConnection.Failure.timedOut {
            rpc.notify("session/cancel", ["sessionId": sessionID])
            return .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": profile.kind, "reason": "compact_failed"]))
        }
        if result["cancelled"] == true { return .interrupted }
        if result["success"] == true { return .completed }
        if result["empty"] == true { return .failed(DomainError(VPErrorCode.turnNothingToCompact)) }
        return .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": profile.kind, "reason": "compact_failed"]))
    }
}
