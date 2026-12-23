import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// OpenCode 1.x uses HTTP/SSE. OpenCode 2.x uses a private ACP process per session.
public struct OpenCodeDriver: ProviderDriver {
    public let kind = "opencode"
    public static let minimumVersion = SemanticVersion("2.6.6")!
    public static let defaultDirectories = [
        "~/.opencode/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
        "~/.npm-global/bin", "~/.bun/bin",
    ]
    public static let isolation = AgentIsolation(
        "1.14.19",
        ".agents/skills",
        homeDirectories: [".agents/skills"],
        staticVariables: ["OPENCODE_CONFIG_CONTENT": "{}"]
    )
    public static let descriptor = DriverDescriptor(
        supportsPassiveLoginCheck: false,
        receivesBuiltinMCP: true,
        supportsCatalogHarvest: true,
        harvestsSlashCommands: true,
        executable: "opencode",
        defaultDirectories: defaultDirectories,
        minimumVersion: minimumVersion,
        isolation: isolation,
        apiKeySupport: .modelProviders(
            environmentVariables: OpenCodeProviders.environmentVariables,
            logoutArguments: OpenCodeProviders.logoutArguments
        ),
        supportsCustomModelProviders: true,
        additiveLogin: true
    )
    public var descriptor: DriverDescriptor { Self.descriptor }

    public init() {}

    public static var capabilities: Capabilities { acp.capabilities }

    // Only the legacy HTTP transport implements message-boundary forks.
    static var httpCapabilities: Capabilities {
        var capabilities = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .fullAccess])
        capabilities.modeSupport = [
            .supervised: RuntimeModeSupport(nativeID: nil),
            .autoAcceptEdits: RuntimeModeSupport(nativeID: nil),
            .auto: RuntimeModeSupport(fallback: .supervised),
            .fullAccess: RuntimeModeSupport(nativeID: nil),
        ]
        capabilities.steer = true
        capabilities.resume = true
        capabilities.rollback = true
        capabilities.modelSwitchInSession = true
        capabilities.systemInstructions = true
        capabilities.imageInput = true
        capabilities.mcp = .http
        capabilities.nativeSubagents = true
        capabilities.usageReporting = true
        capabilities.accountUsage = true
        // OpenCode can be ready without an OpenCode Go subscription.
        capabilities.accountUsageRequiresQuota = true
        capabilities.compaction = true
        capabilities.declineFeedbackInApproval = true
        capabilities.modelProviders = OpenCodeProviders.options
        capabilities.accountLoginTargets = OpenCodeProviders.accountLoginTargets
        capabilities.loginTargetKind = .modelProvider
        return capabilities
    }

    static func canonicalWorkspace(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        var env = context.environment
        let profile: ACPProfile
        do {
            profile = try Self.configureACP(&env)
        } catch {
            let reason = (error as? ProviderFailure)?.error ?? DomainError(VPErrorCode.isolationFailed)
            return ProbeResult(state: .error, capabilities: Self.capabilities, error: reason)
        }
        let cli: VerifiedCLI
        switch await probeStandardCLI(context, capabilities: profile.capabilities, environment: env) {
        case let .ready(verified): cli = verified
        case let .failed(result): return result
        }
        let usesACP = Self.usesACP(cli.version)
        let capabilities = usesACP ? profile.capabilities : Self.httpCapabilities
        let setup = DomainError.Recovery.runSetup(instance: context.instanceID, driver: kind)
        guard let list = try? await CommandRunner.run(
            cli.path,
            usesACP ? ["models", "--standalone"] : ["models"],
            environment: env,
            timeout: .seconds(20)
        ) else {
            return ProbeResult(
                state: .error,
                version: cli.version.description,
                executablePath: cli.path,
                capabilities: capabilities,
                error: DomainError(VPErrorCode.providerProcessExited, ["driver": kind, "reason": "models"])
            )
        }
        if !list.succeeded {
            let combined = (list.stdout + "\n" + list.stderr).lowercased()
            if combined.contains("unauthorized") || combined.contains("not logged in") || combined.contains("no api key") {
                return ProbeResult(
                    state: .notLoggedIn,
                    version: cli.version.description,
                    executablePath: cli.path,
                    capabilities: capabilities,
                    error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind, "need": "model_provider"], recovery: [setup])
                )
            }
            return ProbeResult(
                state: .error,
                version: cli.version.description,
                executablePath: cli.path,
                capabilities: capabilities,
                error: DomainError(VPErrorCode.providerProtocolError, ["driver": kind, "step": "models"])
            )
        }
        guard OpenCodeMapping.listModelsHasCatalog(list.stdout) else {
            return ProbeResult(
                state: .notLoggedIn,
                version: cli.version.description,
                executablePath: cli.path,
                capabilities: capabilities,
                error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind, "need": "model_provider"], recovery: [setup])
            )
        }
        return ProbeResult(
            state: .ready,
            version: cli.version.description,
            executablePath: cli.path,
            capabilities: capabilities
        )
    }

    public func accountUsage(_ context: ProbeContext) async throws -> AccountInfo? {
        try await OpenCodeAccountUsage.fetch(context)
    }

    public func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        guard let path = locateExecutable(override: context.executablePath, environment: context.environment) else {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotInstalled, ["driver": kind]))
        }
        let workspace = Self.canonicalWorkspace(context.workspacePath)
        try? FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
        do {
            if try await usesACP(path, environment: context.environment, instance: context.instanceID) {
                var isolated = context
                isolated.executablePath = path
                let profile = try Self.configureACP(&isolated.environment)
                let result = await ACPDriver(profile).harvestCatalog(isolated)
                guard result.models.isEmpty, result.error == nil else { return result }
                return HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotLoggedIn,
                    ["driver": kind, "need": "model_provider"], recovery: [.runSetup(instance: context.instanceID, driver: kind)]))
            }
            return try await OpenCodeServerProcess.withTemporaryServer(
                executable: path,
                environment: context.environment,
                directory: workspace,
                owner: context.instanceID.rawValue,
                observer: context.processObserver
            ) { server in
                let client = server.client(directory: workspace)
                let providerJSON = try await client.json(method: "GET", path: "/provider", timeout: 20)
                let mapped = OpenCodeMapping.models(from: providerJSON)
                let commandJSON = try? await client.json(method: "GET", path: "/command", timeout: 10)
                let commands = commandJSON.map { OpenCodeMapping.slashCommands(from: $0) } ?? []
                if mapped.models.isEmpty {
                    let setup = DomainError.Recovery.runSetup(instance: context.instanceID, driver: kind)
                    return HarvestResult(
                        models: [],
                        slashCommands: commands,
                        error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind, "need": "model_provider"], recovery: [setup])
                    )
                }
                return HarvestResult(models: mapped.models, slashCommands: commands)
            }
        } catch let failure as ProviderFailure {
            return HarvestResult(models: [], error: failure.error)
        } catch {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited, ["driver": kind]))
        }
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        guard let path = locateExecutable(override: request.executablePath, environment: request.environment) else {
            throw ProviderFailure(VPErrorCode.providerNotInstalled, ["driver": kind])
        }
        let workspace = Self.canonicalWorkspace(request.workspacePath)
        if try await usesACP(path, environment: request.environment, instance: request.instanceID) {
            var isolated = request
            isolated.workspacePath = workspace
            isolated.executablePath = path
            let profile = try Self.configureACP(&isolated.environment, forSession: true)
            return try await ACPDriver(profile).openSession(isolated)
        }
        let server = try await OpenCodeServerProcess.start(
            executable: path,
            environment: request.environment,
            directory: workspace,
            owner: request.sessionID.rawValue,
            observer: request.processObserver
        )
        let trace = ProtocolTrace.open(in: request.traceDirectory, diagnostics: request.diagnostics, driver: kind, owner: request.sessionID.rawValue)
        let session = OpenCodeSession(
            client: server.client(directory: workspace, trace: trace),
            server: server,
            workspace: workspace,
            request: request,
            trace: trace
        )
        do {
            try await session.initialize()
            return session
        } catch {
            await session.close()
            throw error
        }
    }
}
