import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem
import VeilToolchain

/// The two native CLIs share the app-server wire protocol. A pool belongs to
/// just one driver, including its launch policy, model catalog and diagnostics.
enum AppServerAgent: String, Sendable {
    case codex, trae

    var descriptor: DriverDescriptor {
        switch self {
        case .codex: CodexDriver.descriptor
        case .trae: TraeDriver.descriptor
        }
    }

    var arguments: [String] {
        switch self {
        case .codex: ["app-server"]
        case .trae: ["app-server"] + ProviderManifest.traeArguments
        }
    }

    /// Refuse to use a shared app-server home for a private TRAE instance.
    /// Verify it before sending workspace data or reading account details.
    func validateHome(_ result: JSONValue, expected: String?) throws {
        guard self == .trae, let expected else { return }
        guard let actual = result["traeHome"]?.string,
              URL(fileURLWithPath: actual).standardizedFileURL.path == URL(fileURLWithPath: expected).standardizedFileURL.path else {
            throw ProviderFailure(VPErrorCode.isolationFailed, ["driver": rawValue])
        }
    }

    func requiresAuth(_ read: JSONValue) -> Bool? {
        switch self {
        case .codex: read["requiresOpenaiAuth"]?.bool
        case .trae: read["requiresAuth"]?.bool ?? read["requiresOpenaiAuth"]?.bool
        }
    }

    func hasNoCredentials(_ environment: [String: String]) -> Bool {
        let keys = self == .trae ? ["TRAE_HOME", "TRAECLI_HOME"] : ["CODEX_HOME"]
        return keys.allSatisfy { IsolatedStorage.hasNoCredentials(environment, homeKey: $0) }
    }

    func model(_ value: JSONValue) -> ModelInfo? {
        switch self {
        case .codex: CodexMapping.model(value)
        case .trae: TraeMapping.model(value)
        }
    }

    var capabilities: Capabilities {
        var capabilities = descriptor.capabilities(
            nativeModes: [
                .supervised: "approvalPolicy=untrusted; approvalsReviewer=user; sandbox=read-only",
                .autoAcceptEdits: "approvalPolicy=on-request; approvalsReviewer=user; sandbox=workspace-write",
                .auto: "approvalPolicy=on-request; approvalsReviewer=auto_review; sandbox=workspace-write",
                .fullAccess: "approvalPolicy=granular; approvalsReviewer=user; sandbox=danger-full-access",
            ],
            resume: true, steer: true, imageInput: true, usageReporting: true, compaction: true,
            accountUsage: true, nativeSubagents: true, modelSwitchInSession: true,
            systemInstructions: true, rollback: true)
        capabilities.supervisedReadOnly = true
        capabilities.structuredSkillInput = true
        if self == .trae {
            capabilities.accountLoginTargets = ["personal": "TRAE Personal", "enterprise": "TRAE Enterprise"]
        }
        return capabilities
    }

    func withProbeServer<T>(executable: String, environment: [String: String],
                            arguments: [String]? = nil,
                            instanceID: InstanceID, observer: (any ProcessObserver)?,
                            read: (JSONRPCConnection) async throws -> T) async throws -> T {
        let directory = environment["VEIL_AGENT_INSTANCE"] == nil ? NSTemporaryDirectory() : environment["HOME"]
        return try await withManagedProcess(
            executable: executable,
            arguments: arguments ?? self.arguments,
            environment: environment,
            directory: directory,
            driver: rawValue,
            owner: instanceID.rawValue,
            observer: observer,
            grace: .milliseconds(500)
        ) { process, _ in
            let rpc = JSONRPCConnection(process: process)
            let handshake = try await rpc.request("initialize", [
                "clientInfo": ["name": "veil", "title": "Veil", "version": "0.1.0"],
                "capabilities": ["experimentalApi": true],
            ], timeout: .seconds(20))
            try validateHome(handshake, expected: environment["TRAE_HOME"])
            rpc.notify("initialized")
            return try await read(rpc)
        }
    }

    /// The agent's own model catalog: `model/list`, paged, hidden models
    /// included and flagged (0.147.0).
    func fetchModels(_ rpc: JSONRPCConnection) async throws -> [ModelInfo] {
        var models: [ModelInfo] = []
        var cursor: String?
        for _ in 0..<20 {
            var params: [String: JSONValue] = ["includeHidden": true]
            if let cursor { params["cursor"] = .string(cursor) }
            let result = try await rpc.request("model/list", .object(params), timeout: .seconds(20))
            models += (result["data"]?.array ?? []).compactMap(model)
            guard let next = result["nextCursor"]?.string, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return models
    }

    static func fetchSkills(_ rpc: JSONRPCConnection, cwd: String?) async throws -> [CodexSkillEntry] {
        var params: [String: JSONValue] = ["forceReload": true]
        if let cwd, !cwd.isEmpty { params["cwds"] = .array([.string(cwd)]) }
        let result = try await rpc.request("skills/list", .object(params), timeout: .seconds(10))
        return CodexMapping.skills(result)
    }

    func probe(_ provider: ModelProviderBinding, launch: CodexLaunch, cli: VerifiedCLI, context: ProbeContext) async -> ProbeResult {
        var caps = capabilities
        caps.accountLoginTargets = [:]
        caps.accountUsage = false
        caps.apiKeyEnvVar = nil
        caps.cloudProviders = nil
        caps.supportsCustomModelProviders = true
        caps.modelProviders = [provider.option]
        do {
            let skills = try await withProbeServer(executable: cli.path, environment: launch.environment,
                arguments: launch.arguments, instanceID: context.instanceID, observer: context.processObserver) { rpc in
                let account = try await rpc.request("account/read", ["refreshToken": false], timeout: .seconds(10))
                let config = try await rpc.request("config/read", ["includeLayers": false], timeout: .seconds(5))
                guard requiresAuth(account) == false, account["account"]?.isNull == true,
                      config["config"]?["model_provider"]?.string == provider.id else {
                    throw ProviderFailure(VPErrorCode.providerUnsupported)
                }
                return (try? await Self.fetchSkills(rpc, cwd: launch.environment["HOME"])) ?? []
            }
            return ProbeResult(state: .ready, version: cli.version.description, executablePath: cli.path, capabilities: caps,
                               models: launch.models, slashCommands: CodexMapping.slashCommands(skills))
        } catch {
            return ProbeResult(state: .error, version: cli.version.description, executablePath: cli.path, capabilities: caps,
                               error: DomainError(VPErrorCode.providerModelUnavailable, ["driver": rawValue]))
        }
    }
}
