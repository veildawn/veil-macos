import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

extension OpenCodeDriver {
    static func usesACP(_ version: SemanticVersion) -> Bool {
        (version.components.first ?? 0) >= 2
    }

    // The executable can be upgraded in place between a probe and a new session.
    func usesACP(_ path: String, environment: [String: String], instance: InstanceID) async throws -> Bool {
        let context = ProbeContext(instanceID: instance, environment: environment, executablePath: path)
        switch await probeStandardCLI(context, capabilities: Self.capabilities) {
        case let .ready(cli): return Self.usesACP(cli.version)
        case let .failed(result):
            throw ProviderFailure(result.error ?? DomainError(VPErrorCode.providerNotInstalled, ["driver": kind]))
        }
    }

    public func modelProviderLogoutArguments(_ arguments: [String], provider: String,
                                             context: ProbeContext) async throws -> [String]? {
        guard let path = context.executablePath else { throw DomainError(VPErrorCode.providerNotInstalled) }
        guard try await usesACP(path, environment: context.environment, instance: context.instanceID) else {
            return arguments + [provider]
        }
        let list = try await CommandRunner.run(path, ["auth", "list", "--format", "json", "--standalone"],
                                               environment: context.environment, directory: context.environment["HOME"],
                                               timeout: .seconds(15))
        guard list.succeeded, let accounts = try? JSONValue.parse(Data(list.stdout.utf8)).array else {
            throw DomainError(VPErrorCode.providerProcessExited, ["driver": kind, "reason": "auth_list"])
        }
        return try Self.logoutArguments(provider: provider, accounts: accounts)
    }

    static func logoutArguments(provider: String, accounts: [JSONValue]) throws -> [String]? {
        // The CLI requires an explicit credential in a noninteractive terminal.
        // Never guess which one to delete when the vendor stores multiple accounts.
        let credentials = accounts.filter { $0["id"]?.string == provider }
            .flatMap { $0["connections"]?.array ?? [] }.filter { $0["type"]?.string == "credential" }
        guard !credentials.isEmpty else { return nil }
        guard credentials.count == 1, let id = credentials.first?["id"]?.string, id.hasPrefix("cred_") else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "credential"])
        }
        return ["auth", "logout", provider, id, "--standalone"]
    }

    // "build" selects the working agent. Keep permissions
    // interactive in OpenCode so changing modes never requires a server restart.
    static let acp: ACPProfile = {
        var profile = ACPProfile(kind: "opencode", executable: "opencode", arguments: ["acp"],
            defaultDirectories: defaultDirectories, minimumVersion: SemanticVersion("2.0.0")!,
            sessionModes: [.supervised: "build", .autoAcceptEdits: "build"],
            modeFallbacks: [.auto: .supervised], approvesEverything: [.fullAccess],
            resume: true, imageInput: true, usageReporting: true, compaction: true,
            usageFetcher: { try await OpenCodeAccountUsage.fetch($0) },
            accountLoginTargets: OpenCodeProviders.accountLoginTargets, loginTargetKind: .modelProvider,
            probeModelOptions: true, isolation: isolation, apiKeySupport: descriptor.apiKeySupport)
        profile.modelProviders = OpenCodeProviders.options
        return profile
    }()

    static func acpEnvironment(_ environment: [String: String]) throws -> [String: String] {
        var env = environment
        let input = environment["OPENCODE_CONFIG_CONTENT"] ?? "{}"
        guard var config = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any] else {
            throw ProviderFailure(VPErrorCode.isolationFailed, ["driver": "opencode"])
        }
        var rules: [[String: String]] = []
        rules.append(["action": "*", "resource": "*", "effect": "ask"])
        for action in ["read", "glob", "grep", "skill", "question"] {
            rules.append(["action": action, "resource": "*", "effect": "allow"])
        }
        for pattern in ["*.env", "*.env.*"] {
            rules.append(["action": "read", "resource": pattern, "effect": "ask"])
        }
        // Retain explicit denials even when the user enables full access.
        let denials = (config["permissions"] as? [[String: String]] ?? []).filter { $0["effect"] == "deny" }
        config["permissions"] = rules + denials
        env["OPENCODE_CONFIG_CONTENT"] = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
        return env
    }
}
