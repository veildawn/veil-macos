import Foundation
import VeilEngine
import VeilProtocol

extension ACPSession {
    static func handshake(rpc: JSONRPCConnection, profile: ACPProfile, stderrTail: StderrTailBuffer?) async throws -> JSONValue {
        var clientCapabilities: [String: JSONValue] = [
            "fs": ["readTextFile": false, "writeTextFile": false],
            "terminal": false,
        ]
        if profile.kind == "kiro" {
            clientCapabilities["_meta"] = ["kiro": ["hooks": ["enabled": true, "v2": true]]]
        }
        if profile.subagentFormat == .opencode {
            // Ask OpenCode 2.x to stream child lifecycle/progress via ext notifications
            // instead of dropping background child turns outside the active prompt.
            clientCapabilities["_meta"] = ["opencode/child-session-updates": true]
        }
        let initialize: JSONValue
        do {
            initialize = try await rpc.request("initialize", [
                "protocolVersion": 1, "clientInfo": ["name": "veil", "version": "0.1.0"],
                // Veil offers no file system or terminal of its own; agents use their tools under their own approvals.
                "clientCapabilities": .object(clientCapabilities),
            ], timeout: .seconds(30))
        } catch {
            // A CLI that dies before speaking the protocol explains itself on stderr.
            await stderrTail?.settle(within: .milliseconds(150))
            throw ProviderFailure(ProcessDiagnostics.attach(stderrTail, to: DomainError(
                VPErrorCode.providerProtocolError, ["driver": profile.kind, "step": "initialize"])))
        }
        return initialize
    }

    static func authenticateIfNeeded(rpc: JSONRPCConnection, profile: ACPProfile, initialize: JSONValue, environment: [String: String], onAuthError: Bool) async -> Bool {
        let methods = (initialize["authMethods"]?.array ?? []).compactMap { $0["id"]?.string }
        guard !methods.isEmpty else { return false }
        let hasGeminiKey = environment["GEMINI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        var chosen: String?
        if profile.kind == "antigravity", hasGeminiKey, methods.contains("gemini-api-key") {
            chosen = "gemini-api-key"
        } else if onAuthError {
            if methods.contains("cached_token") {
                chosen = "cached_token"
            } else if hasGeminiKey, methods.contains("gemini-api-key") {
                chosen = "gemini-api-key"
            }
        }
        guard let methodID = chosen else { return false }
        do {
            _ = try await rpc.request("authenticate", ["methodId": .string(methodID)], timeout: .seconds(15))
            return true
        } catch {
            return false
        }
    }
}
