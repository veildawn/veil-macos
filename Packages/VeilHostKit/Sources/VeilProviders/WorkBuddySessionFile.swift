import Foundation
import VeilEngine
import VeilProtocol

/// Read-only access to the CLI's isolated session for billing and startup.
struct WorkBuddySessionFile: Sendable {
    private let home: URL
    private let file: URL

    init?(_ instance: InstanceID, environment env: [String: String]) throws {
        guard env["CODEBUDDY_API_KEY", default: ""].isEmpty,
              env["CODEBUDDY_BASE_URL"] == nil,
              !env.keys.contains(where: { $0.hasPrefix("ACC_PRODUCT_CONFIG") }) else { return nil }
        home = try IsolatedStorage.verifiedHome(in: env)
        let config = home.appendingPathComponent(".codebuddy")
        file = config.appendingPathComponent("auth/session.info")
        guard env["VEIL_AGENT_INSTANCE"] == instance.rawValue, env["CODEBUDDY_CONFIG_DIR"] == config.path,
              env["CODEBUDDY_AUTH_FILE_PATH"] == file.path else { throw ProviderFailure(VPErrorCode.isolationFailed) }
    }

    func read() throws -> Data? {
        try IsolatedStorage.verifyAncestors(file, inside: home, isolated: true)
        return try IsolatedStorage.readRegularFile(file, requirePrivateMode: true)
    }

    /// CodeBuddy 2.x saves auth.lastRefreshTime (milliseconds) with the new
    /// credentials. Never carry token values into the background waiter.
    static func startupRefresh(_ instance: InstanceID, environment: [String: String]) -> ACPStartup.Wait? {
        guard let file = try? Self(instance, environment: environment),
              let data = try? file.read(), let session = try? JSONValue.parse(data),
              let auth = session["auth"], let token = auth["refreshToken"], !token.isNull, token != "" else { return nil }
        let previous = auth["lastRefreshTime"]?.int ?? 0
        // The CLI suppresses refresh for 30 s after success unless account
        // metadata is incomplete. Leave headroom for startup.
        let age = Date.now.timeIntervalSince1970 - Double(previous) / 1000
        if (0..<20).contains(age), session["allAccounts"]?.array?.isEmpty == false { return nil }
        return { process in
            // A file rewrite on restore alone doesn't mean refresh finished.
            // Bound the wait for offline or failed refreshes.
            let deadline = ContinuousClock.now + .seconds(10)
            while process.exitStatus == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(200))
                guard let data = try? file.read(), let saved = try? JSONValue.parse(data) else { continue }
                if let current = saved["auth"]?["lastRefreshTime"]?.int, current > previous { return }
            }
        }
    }
}
