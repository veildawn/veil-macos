import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

extension ACPProfile {
    // DSH accepts initialize and session/new even without credentials.
    public static let dsh = ACPProfile(kind: "dsh", executable: "dsh", arguments: ["--profile", "acp"],
                                       defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin",
                                           "/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin",
                                           "~/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin"],
                                       minimumVersion: SemanticVersion("0.3.0-rc.2")!,
                                       sessionModes: [:], approvesEverything: [], resume: true, imageInput: false,
                                       usageReporting: true, loginTargetKind: .modelProvider, probeModelOptions: true,
                                       isolation: AgentIsolation("0.3.0-rc.2", ".dsh/skills", homeDirectories: [".dsh"],
                                                                 homePathVariables: ["DSH_HOME": ".dsh"]),
                                       apiKeySupport: .modelProviders(environmentVariables: [DSHDriver.official: DSHDriver.key], logoutArguments: []))
}

/// The ACP profile accepts session/new without any credentials. Only offer
/// routes configured for this instance, even when DSH advertises a default.
public struct DSHDriver: ProviderDriver {
    static let official = "deepseek-official"
    static let key = "DEEPSEEK_API_KEY"
    public let kind = "dsh"
    public init() {}

    public var descriptor: DriverDescriptor {
        var descriptor = ACPDriver(.dsh).descriptor
        descriptor.supportsPassiveLoginCheck = true
        descriptor.requiresSessionForLogin = false
        descriptor.supportsCustomModelProviders = true
        descriptor.additiveLogin = true
        descriptor.harvestsSlashCommands = false
        return descriptor
    }

    struct Routes {
        var profile = ACPProfile.dsh
        let providers: [PiCustomProvider]
        let officialEnabled: Bool
        var configured: Bool { officialEnabled || !providers.isEmpty }

        init(_ environment: inout [String: String]) throws {
            let custom = try PiCustomProvider.take(from: &environment)
            officialEnabled = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            providers = custom.filter { environment[$0.variable]?.isEmpty == false && !$0.modelIDs.isEmpty }
            profile.modelProviders = [ModelProviderOption(id: official, displayName: "DeepSeek", apiKeyEnvVar: key)]
                + custom.map(\.option)
        }

        // JSON is valid Cordis YAML. Never interpolate model IDs into YAML
        // expressions or put credentials in the patch or process arguments.
        func patch() throws -> Data {
            var routes: [String: Any] = [:]
            for provider in providers {
                routes[provider.id] = [
                    "apiKeyEnv": provider.variable, "api": provider.config.api, "baseURL": provider.config.baseURL,
                    "models": provider.modelIDs.map { ["id": $0] },
                ] as [String: Any]
            }
            var rows: [[String: Any]] = [["id": "llm-pi-ai", "config": ["providers": routes]]]
            if !officialEnabled, let first = providers.first, let model = first.modelIDs.first {
                rows.append(["id": "acp", "config": ["provider": first.id, "model": model]])
                rows.append(["id": "llm-deepseek", "disabled": true])
                rows.append(["id": "llm-deepseek-account", "disabled": true])
            }
            return try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .withoutEscapingSlashes])
        }

        func launch<T>(_ body: (ACPDriver) async throws -> T) async throws -> T {
            guard configured else { throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": profile.kind]) }
            guard !providers.isEmpty else { return try await body(ACPDriver(profile)) }
            // Per-launch files keep concurrent catalog previews and running
            // worktrees independent. DSH reads the patch once before initialize.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-dsh-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appendingPathComponent("routes.yml")
            try patch().write(to: file, options: .withoutOverwriting)
            var launch = profile
            launch.arguments += ["--patch", file.path]
            return try await body(ACPDriver(launch))
        }
    }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        var env = context.environment
        guard let routes = try? Routes(&env) else {
            return ProbeResult(state: .error, capabilities: ACPProfile.dsh.capabilities, error: DomainError(VPErrorCode.isolationFailed))
        }
        let capabilities = routes.profile.capabilities
        switch await probeStandardCLI(context, capabilities: capabilities, environment: env) {
        case .failed(let result): return result
        case .ready(let cli):
            let error = DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind, "need": "model_provider"],
                                    recovery: [.runSetup(instance: context.instanceID, driver: kind)])
            return ProbeResult(state: routes.configured ? .ready : .notLoggedIn, version: cli.version.description,
                               executablePath: cli.path, capabilities: capabilities, error: routes.configured ? nil : error)
        }
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        var request = request
        let routes = try Routes(&request.environment)
        return try await routes.launch { try await $0.openSession(request) }
    }

    public func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        do {
            var context = context
            let routes = try Routes(&context.environment)
            return try await routes.launch { await $0.harvestCatalog(context) }
        } catch let failure as ProviderFailure {
            return HarvestResult(models: [], error: failure.error)
        } catch {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.isolationFailed))
        }
    }
}
