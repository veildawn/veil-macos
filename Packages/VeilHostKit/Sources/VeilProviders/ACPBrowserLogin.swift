import Foundation
import VeilEngine
import VeilProtocol

/// An explicit setup action, separate from cached credentials used during
/// session startup. Only a built-in route may initiate an interactive login.
struct ACPBrowserLogin: Sendable {
    struct Route: Sendable {
        let site: String
        let method: String
    }
    let defaultTarget: String
    let routes: [String: Route]

    func method(for target: String) throws -> String {
        guard let route = routes[target.isEmpty ? defaultTarget : target] else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "login_target"])
        }
        return route.method
    }
}

extension ACPDriver {
    public func prepareSetupLaunch(_ request: SetupLaunchRequest) throws -> PreparedSetupLaunch {
        guard request.kind == .login, let login = profile.browserLogin else {
            return try request.standardLaunch()
        }
        let method = try login.method(for: request.loginTarget)
        guard request.isolated, request.environment["VEIL_AGENT_INSTANCE"] == request.instanceID.rawValue,
              let home = request.environment["HOME"], home.hasPrefix("/"), request.arguments == profile.arguments else {
            throw DomainError(VPErrorCode.isolationUnsupported, ["driver": kind])
        }
        let root = URL(fileURLWithPath: home)
        guard let isolation = profile.isolation, isolation.homePathVariables.allSatisfy({ key, relative in
            request.environment[key] == (relative.isEmpty ? home : root.appendingPathComponent(relative).path)
        }) else {
            throw DomainError(VPErrorCode.isolationUnsupported, ["driver": kind])
        }
        guard let path = request.executable else {
            throw DomainError(VPErrorCode.setupExecutableMissing, ["command": request.commandDisplay])
        }
        var launch = request
        if case let .environmentVariable(key) = profile.apiKeySupport {
            launch.environment.removeValue(forKey: key)
            for variable in profile.apiKeyEnvironment.keys { launch.environment.removeValue(forKey: variable) }
        }
        let environment = launch.environment
        return try launch.standardLaunch { observer in
            let child = try await launchACP(path, instance: request.instanceID, environment: environment, directory: home)
            try await withManagedProcess(process: child.process, startupRefresh: child.refresh, driver: "setup",
                                         owner: request.instanceID.rawValue, observer: observer) { process, _ in
                // Login can return private account metadata. Never trace this connection.
                let rpc = JSONRPCConnection(process: process, includeVersion: true)
                try await authenticate(rpc: rpc, method: method)
            }
        }
    }

    func authenticate(rpc: JSONRPCConnection, method: String) async throws {
        let hello = try await ACPSession.handshake(rpc: rpc, profile: profile, stderrTail: nil)
        guard hello["authMethods"]?.array?.contains(where: { $0["id"]?.string == method }) == true else {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": kind, "step": "authenticate"])
        }
        try Task.checkCancellation()
        _ = try await rpc.request("authenticate", ["methodId": .string(method)], timeout: .seconds(600))
    }
}
