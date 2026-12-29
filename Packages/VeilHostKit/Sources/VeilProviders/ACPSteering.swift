import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// A transport may support steering only after the peer advertises it.
enum ACPSteering: Sendable, Equatable {
    case unavailable, localServer, prompt, injection, versionedPrompt, midTurnPrompt, bridge, workBuddy, minimax
    case text(method: String, field: String, requiresAck: Bool, metadataKey: String? = nil)
}

extension ACPProfile {
    func canSteer(_ features: ACPFeatures) -> Bool {
        switch steering {
        case .unavailable, .localServer: false
        case .injection: features.steering
        case .midTurnPrompt: features.midTurnPrompts
        case .versionedPrompt: features.agentVersion.map { $0 >= minimumVersion } ?? false
        case .text(_, _, _, let key):
            // Some peers advertise the namespace but omit the steer method.
            key.map { features.metadata?[$0]?.object != nil } ?? true
        case .minimax:
            features.initializeMetadata?["minimax-code/extensions"]?["methods"]?.array?.contains(.string("mcode/session/steer")) == true
        case .bridge, .prompt, .workBuddy: true
        }
    }
}

extension ACPSession {
    /// Only pre-delivery refusals may be re-sent as a follow-up turn. mcode can throw
    /// -32602 AFTER runtime.steer already admitted the input (activated a new turn or
    /// landed on a different turn), so those must be reported as unconfirmed.
    static func minimaxSteerError(_ error: JSONRPCConnection.RemoteError) -> Error {
        let postDeliveryMessages: Set<String> = [
            "Steering cannot activate a new Turn for an ACP prompt.",
            "The steer result did not match the active ACP prompt Turn.",
        ]
        if error.code == -32602, postDeliveryMessages.contains(error.message) {
            return SteeringError.unconfirmed
        }
        if error.code == -32602 || error.data?["code"]?.string == "local_session_busy" {
            return ProviderFailure(VPErrorCode.threadNotRunning)
        }
        return error
    }

    func steer(_ input: TurnInput) async throws {
        try await steer(input, issued: input)
    }

    func steer(_ input: TurnInput, issued: TurnInput) async throws {
        guard capabilities.steer else { throw ProviderFailure(VPErrorCode.turnSteerUnsupported) }
        guard let native = state.withLock({ !$0.interruptRequested && $0.followUps != nil ? $0.receivingTurn : nil })
        else { throw ProviderFailure(VPErrorCode.threadNotRunning) }
        func params(blocksKey: String = "prompt") -> JSONValue {
            let prompt = ACPMapping.prompt([input], images: capabilities.imageInput && (features.imageAdvertised ?? true))
            return ["sessionId": sessionID, blocksKey: prompt]
        }
        switch profile.steering {
        case .workBuddy:
            // CodeBuddy 2.192.0 handles session/steer without advertising it in initialize.
            let result = try await rpc.request("session/steer", params(blocksKey: "contentBlocks"), timeout: .seconds(10))
            guard let steered = result["steered"]?.bool else { throw SteeringError.unconfirmed }
            guard steered else { throw ProviderFailure(VPErrorCode.threadNotRunning) }
        case .minimax:
            let text = try ProviderMapping.textWithFiles([input])
            do {
                let result = try await rpc.request("mcode/session/steer", [
                    "sessionId": sessionID, "text": .string(text), "clientRequestId": .string(issued.itemID.rawValue),
                ], timeout: .seconds(10))
                guard result["mode"]?.string == "steered" else { throw SteeringError.unconfirmed }
                return
            } catch let error as JSONRPCConnection.RemoteError {
                throw Self.minimaxSteerError(error)
            }
        case .injection:
            let result = try await rpc.request("_session/steering", params(), timeout: .seconds(10))
            switch result["outcome"]?.string {
            case "injected": return
            case "promptRequired": throw ProviderFailure(VPErrorCode.threadNotRunning)
            default: throw SteeringError.unconfirmed
            }
        case let .text(method, field, requiresAck, _):
            let text = try ProviderMapping.textWithFiles([input])
            let result = try await rpc.request(method, .object(["sessionId": sessionID, field: .string(text)]), timeout: .seconds(10))
            if result["accepted"] == false || result["success"] == false || result["queued"] == false || result["outcome"] == "promptRequired" {
                throw ProviderFailure(VPErrorCode.threadNotRunning)
            }
            if requiresAck, result["queued"] != true, result["accepted"] != true { throw SteeringError.unconfirmed }
        case .bridge:
            let text = try ProviderMapping.textWithFiles([input])
            let (caption, images) = try ProviderMapping.prompt([input], imageLimit: capabilities.imageInput ? 6 * 1024 * 1024 : 0)
            let result = try await bridgeReplies.send(timeout: .seconds(5), timedOutError: { SteeringError.unconfirmed }) { [self] seq in
                rpc.notify("_veil/steer", ["sessionId": sessionID, "seq": .int(seq),
                                            "messageId": .string(issued.itemID.rawValue), "text": .string(text),
                                            "caption": .string(caption), "images": .array(images)])
                return true
            }
            guard result["accepted"] == true else { throw ProviderFailure(VPErrorCode.threadNotRunning) }
        case .unavailable, .localServer: throw ProviderFailure(VPErrorCode.turnSteerUnsupported)
        case .versionedPrompt, .midTurnPrompt, .prompt:
            try await concurrentPrompt(params(), issued: issued, native: native)
        }
    }

    /// Wait only for the write so approvals and interrupts can still run.
    /// Register the reply task before the turn can close admission.
    private func concurrentPrompt(_ params: JSONValue, issued: TurnInput, native: String) async throws {
        let accepted = await withCheckedContinuation { (ready: CheckedContinuation<Bool, Never>) in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: ready)
            @Sendable func written() {
                pending.withLock { value in
                    defer { value = nil }
                    return value
                }?.resume(returning: true)
            }
            state.withLock { state in
                guard state.turn == native, !state.closed, !state.interruptRequested, state.followUps != nil else {
                    ready.resume(returning: false)
                    return
                }
                state.followUps?.append(Task {
                    do {
                        return try await rpc.request("session/prompt", params, timeout: .seconds(86_400),
                                                     orderedReply: true, onQueued: written)
                    } catch {
                        if let remote = error as? JSONRPCConnection.RemoteError, [-32600, -32601, -32602].contains(remote.code) {
                            emit(.steerRejected(issued), turn: native)
                        } else {
                            emit(.steerUnconfirmed(issued.itemID), turn: native)
                        }
                        written()
                        return nil
                    }
                })
            }
        }
        guard accepted else { throw ProviderFailure(VPErrorCode.threadNotRunning) }
    }
}
