import Foundation
import VeilEngine
import VeilProtocol

extension ACPSession {
    static func handshake(rpc: JSONRPCConnection, profile: ACPProfile, stderrTail: StderrTailBuffer?) async throws -> JSONValue {
        var clientCapabilities: [String: JSONValue] = [
            "fs": ["readTextFile": false, "writeTextFile": false],
            "terminal": false,
        ]
        clientCapabilities["_meta"] = profile.clientMetadata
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
        // Interactive methods can replace the current account. Only explicit
        // setup is allowed to invoke them, including after a session auth error.
        guard profile.browserLogin == nil, !methods.isEmpty else { return false }
        let resolvedAPIKey = profile.extensions.resolveAPIKeyAuthMethod?(environment, methods)
            .flatMap { $0.isEmpty || !methods.contains($0) ? nil : $0 }
        let apiMethod = resolvedAPIKey ?? profile.apiKeyAuthMethod.flatMap { method -> String? in
            guard profile.extensions.resolveAPIKeyAuthMethod == nil,
                  case let .environmentVariable(name) = profile.apiKeySupport,
                  environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  methods.contains(method) else { return nil }
            return method
        }
        guard let methodID = apiMethod ?? (onAuthError && methods.contains("cached_token") ? "cached_token" : nil) else {
            return false
        }
        do {
            _ = try await rpc.request("authenticate", ["methodId": .string(methodID)], timeout: profile.extensions.apiKeyAuthTimeout)
            return true
        } catch {
            return false
        }
    }
}
