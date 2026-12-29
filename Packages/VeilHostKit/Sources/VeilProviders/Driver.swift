import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem
import VeilToolchain

/// How an agent accepts a user-supplied API key (ONB-04, PRV-10).
public enum APIKeySupport: Sendable, Equatable {
    /// Stored in Veil's Keychain and injected only into this instance's child process env.
    case environmentVariable(String)
    /// Passed via stdin to the vendor's official CLI login command inside the isolated home;
    /// never persisted by Veil. Cleared via the vendor's official logout command.
    case vendorCLILogin(envLabel: String, loginArguments: [String], logoutArguments: [String])
    /// Multiple upstream model providers in a single instance (e.g. Pi):
    /// each provider with an env var stores its key per-instance in Keychain,
    /// and disconnection clears both Keychain (if any) and vendor CLI auth.
    case modelProviders(environmentVariables: [String: String], logoutArguments: [String])

    public var environmentVariableLabel: String {
        switch self {
        case let .environmentVariable(name): name
        case let .vendorCLILogin(label, _, _): label
        case .modelProviders: ""
        }
    }
}

/// Cloud-provider authentication modes supported by an agent driver (PRV-11).
public struct CloudProviderSupport: Sendable, Equatable {
    public var providers: [String]
    public var environmentFlags: [String: [String: String]]

    public init(providers: [String], environmentFlags: [String: [String: String]] = [:]) {
        self.providers = providers
        self.environmentFlags = environmentFlags
    }
}

/// One built-in CLI identity for setup, version checks, and runtime launches.
/// A downloaded manifest can update installation instructions, but cannot
/// silently lower a compiled adapter's compatibility floor.
public struct DriverCLI: Sendable, Equatable {
    public var kind: String
    public var executable: String
    public var defaultDirectories: [String]
    public var minimumVersion: SemanticVersion
    public var versionArguments: [String]

    public init(kind: String, executable: String, defaultDirectories: [String], minimumVersion: SemanticVersion,
                versionArguments: [String] = ["--version"]) {
        self.kind = kind
        self.executable = executable
        self.defaultDirectories = defaultDirectories
        self.minimumVersion = minimumVersion
        self.versionArguments = versionArguments
    }

    init(_ kind: String) {
        guard let entry = ProviderManifest.entry(for: kind), let version = SemanticVersion(entry.minimumVersion) else {
            preconditionFailure("Missing or invalid built-in CLI manifest for \(kind)")
        }
        self.kind = kind
        executable = entry.executable
        defaultDirectories = entry.defaultDirectories
        minimumVersion = version
        versionArguments = entry.versionArguments
    }
}

/// Static lifecycle and capability metadata declared by a driver (§7.2).
public struct DriverDescriptor: Sendable, Equatable {
    var policy = DriverPolicy()
    public var isSynthetic: Bool
    public var isPlaceholder: Bool
    public var supportsPassiveLoginCheck: Bool
    /// The executable probe only checks installation. A session must confirm authentication.
    public var requiresSessionForLogin: Bool
    public enum ReadOnlyRoles: Sendable { case unsupported, native, sandbox }
    public var readOnlyRoles: ReadOnlyRoles
    public var sharesSessionProcess: Bool
    public var receivesBuiltinMCP: Bool
    public var supportsCatalogHarvest: Bool
    /// A background snapshot cannot satisfy a manual sync for these drivers.
    public var refreshesCatalogSources: Bool
    public var harvestsSlashCommands: Bool
    public var executable: String?
    public var defaultDirectories: [String]
    public var minimumVersion: SemanticVersion?
    public var versionArguments: [String]
    public var isolation: AgentIsolation?
    public var apiKeySupport: APIKeySupport?
    /// Additional nonsecret settings applied only when this instance has a key.
    public var apiKeyEnvironment: [String: String] = [:]
    public var cloudProviderSupport: CloudProviderSupport?
    /// This driver can project a user-supplied OpenAI-compatible catalog.
    public var supportsCustomModelProviders: Bool
    public var exclusiveProviderAPI: String?
    /// True when logging in adds another provider to an already-runnable instance
    /// instead of replacing the instance's sole account.
    public var additiveLogin: Bool

    public init(cli: DriverCLI? = nil, readOnlyRoles: ReadOnlyRoles = .unsupported, isSynthetic: Bool = false, isPlaceholder: Bool = false,
                supportsPassiveLoginCheck: Bool = true, requiresSessionForLogin: Bool = false,
                sharesSessionProcess: Bool = false, receivesBuiltinMCP: Bool = false,
                supportsCatalogHarvest: Bool = false, refreshesCatalogSources: Bool = false,
                harvestsSlashCommands: Bool = false, executable: String? = nil,
                defaultDirectories: [String] = [], minimumVersion: SemanticVersion? = nil,
                versionArguments: [String] = ["--version"],
                isolation: AgentIsolation? = nil,
                apiKeySupport: APIKeySupport? = nil,
                cloudProviderSupport: CloudProviderSupport? = nil,
                supportsCustomModelProviders: Bool = false,
                exclusiveProviderAPI: String? = nil,
                additiveLogin: Bool = false) {
        self.readOnlyRoles = readOnlyRoles
        self.isSynthetic = isSynthetic
        self.isPlaceholder = isPlaceholder
        self.supportsPassiveLoginCheck = supportsPassiveLoginCheck
        self.requiresSessionForLogin = requiresSessionForLogin
        self.sharesSessionProcess = sharesSessionProcess
        self.receivesBuiltinMCP = receivesBuiltinMCP
        self.supportsCatalogHarvest = supportsCatalogHarvest
        self.refreshesCatalogSources = refreshesCatalogSources
        self.harvestsSlashCommands = harvestsSlashCommands
        self.executable = cli?.executable ?? executable
        self.defaultDirectories = cli?.defaultDirectories ?? defaultDirectories
        self.minimumVersion = cli?.minimumVersion ?? minimumVersion
        self.versionArguments = cli?.versionArguments ?? versionArguments
        self.isolation = isolation
        self.apiKeySupport = apiKeySupport
        self.cloudProviderSupport = cloudProviderSupport
        self.supportsCustomModelProviders = supportsCustomModelProviders
        self.exclusiveProviderAPI = exclusiveProviderAPI
        self.additiveLogin = additiveLogin
    }
}

public typealias SetupStepKind = SetupAction

public struct SetupLaunchRequest: Sendable {
    public var kind: SetupStepKind
    public var instanceID: InstanceID
    public var executable: String?
    public var arguments: [String]
    public var environment: [String: String]
    public var executableOverride: String?
    public var versionArguments: [String]
    public var isolated: Bool
    public var commandDisplay: String
    public var loginTarget: String

    public init(kind: SetupStepKind, instanceID: InstanceID, executable: String?, arguments: [String],
                environment: [String: String], executableOverride: String?, versionArguments: [String],
                isolated: Bool, commandDisplay: String = "", loginTarget: String = "") {
        self.kind = kind
        self.instanceID = instanceID
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.executableOverride = executableOverride
        self.versionArguments = versionArguments
        self.isolated = isolated
        self.commandDisplay = commandDisplay
        self.loginTarget = loginTarget
    }

    public func standardLaunch(login: PreparedSetupLaunch.Login? = nil) throws -> PreparedSetupLaunch {
        guard let executable else {
            throw DomainError(VPErrorCode.setupExecutableMissing, ["command": commandDisplay])
        }
        return PreparedSetupLaunch(executable: executable, arguments: arguments, environment: environment,
                                   versionArguments: versionArguments, login: login)
    }
}

public final class PreparedSetupLaunch: @unchecked Sendable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let versionArguments: [String]
    /// Protocol logins use pipes instead of a terminal. They run under the same
    /// instance, version gate, cancellation, deadline and post-login probe.
    public typealias Login = @Sendable (any ProcessObserver) async throws -> Void
    public let login: Login?
    private let retention: Any?
    private let onComplete: (@Sendable (Int32) throws -> Void)?
    private let onAsyncComplete: (@Sendable (Int32) async throws -> Void)?

    public init(executable: String, arguments: [String], environment: [String: String],
                versionArguments: [String], login: Login? = nil, retention: Any? = nil,
                onComplete: (@Sendable (Int32) throws -> Void)? = nil,
                onAsyncComplete: (@Sendable (Int32) async throws -> Void)? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.versionArguments = versionArguments
        self.login = login
        self.retention = retention
        self.onComplete = onComplete
        self.onAsyncComplete = onAsyncComplete
    }

    public func complete(exitCode: Int32) async throws {
        try onComplete?(exitCode)
        try await onAsyncComplete?(exitCode)
    }
}

/// One kind of agent (Codex, Claude, an ACP profile, the replay agent).
/// The engine and UI never branch on `kind`; they read capabilities (§7.2).
public protocol ProviderDriver: Sendable {
    var kind: String { get }
    var descriptor: DriverDescriptor { get }
    /// Baseline for a new instance, before version, account and session negotiation.
    var declaredCapabilities: Capabilities { get }

    /// Passive probe: version, login state. Must not open sessions, start MCP
    /// servers or trigger a login flow (PRV-06).
    func probe(_ context: ProbeContext) async -> ProbeResult

    /// Re-verifies the installed binary in its isolated environment before releasing MCP secrets.
    func verifyInstallation(_ context: ProbeContext, isolation: AgentIsolation) async throws

    /// Prepares the command, arguments, and environment for a setup/login/configure step.
    func prepareSetupLaunch(_ request: SetupLaunchRequest) throws -> PreparedSetupLaunch

    /// Resolve noninteractive logout against this instance only. Nil means no vendor account.
    func modelProviderLogoutArguments(_ arguments: [String], provider: String, context: ProbeContext) async throws -> [String]?

    /// Validates and prepares a candidate `.environmentVariable` key before it is committed.
    func prepareAPIKey(_ key: String, context: ProbeContext) async throws
    /// Clears a CLI-persisted copy before the host deletes its Keychain entry.
    var removeStoredAPIKey: (@Sendable (ProbeContext) throws -> Void)? { get }

    /// PRV-09. A read-only lookup in the verified instance environment.
    /// A successful lookup can still return no limits for this account type.
    func accountUsage(_ context: ProbeContext) async throws -> AccountInfo?

    /// One-shot model-catalog harvest for session-catalog agents (ONB-04/ONB-06).
    func harvestCatalog(_ context: HarvestContext) async -> HarvestResult

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession
    func closeInstance(_ instanceID: InstanceID) async
}

extension ProviderDriver {
    public var descriptor: DriverDescriptor { DriverDescriptor() }
    public var declaredCapabilities: Capabilities { Capabilities() }

    public func modelProviderLogoutArguments(_ arguments: [String], provider: String,
                                             context: ProbeContext) async throws -> [String]? {
        arguments + [provider]
    }

    public func verifyInstallation(_ context: ProbeContext, isolation: AgentIsolation) async throws {
        guard let path = context.executablePath else {
            throw DomainError(VPErrorCode.isolationUnsupported, ["driver": kind])
        }
        try await verifyIsolation(isolation, executable: path, arguments: descriptor.versionArguments, environment: context.environment)
    }

    func verifyIsolation(_ isolation: AgentIsolation, executable: String, arguments: [String], environment: [String: String]) async throws {
        guard let version = try? await ToolchainDetection.version(of: executable, arguments: arguments, environment: environment,
                                                                 timeout: .seconds(15)), isolation.supports(version) else {
            throw DomainError(VPErrorCode.isolationUnsupported, ["driver": kind])
        }
    }

    public func prepareSetupLaunch(_ request: SetupLaunchRequest) throws -> PreparedSetupLaunch {
        try request.standardLaunch()
    }

    public func prepareAPIKey(_ key: String, context: ProbeContext) async throws {}
    public var removeStoredAPIKey: (@Sendable (ProbeContext) throws -> Void)? { nil }

    public func accountUsage(_ context: ProbeContext) async throws -> AccountInfo? { nil }
    public func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        HarvestResult(models: [], error: DomainError(VPErrorCode.providerUnsupported, ["driver": kind]))
    }
    public func closeInstance(_ instanceID: InstanceID) async {}
}

public struct ProbeContext: Sendable {
    public var instanceID: InstanceID
    public var environment: [String: String]
    /// User-specified executable path, if any.
    public var executablePath: String?
    /// The last successful version probe, when querying an existing instance.
    package var installedVersion: SemanticVersion?
    public var processObserver: (any ProcessObserver)?

    public init(instanceID: InstanceID, environment: [String: String], executablePath: String? = nil,
                processObserver: (any ProcessObserver)? = nil) {
        self.instanceID = instanceID
        self.environment = environment
        self.executablePath = executablePath
        self.processObserver = processObserver
    }
}

public struct ProbeResult: Sendable, Equatable {
    public var state: ProviderSetupState
    public var version: String?
    public var executablePath: String?
    public var capabilities: Capabilities
    public var models: [ModelInfo]
    public var slashCommands: [SlashCommandInfo]
    /// The signed-in account, when the agent reports it passively.
    public var account: AccountInfo?
    public var error: DomainError?

    public init(state: ProviderSetupState, version: String? = nil, executablePath: String? = nil, capabilities: Capabilities,
                models: [ModelInfo] = [], slashCommands: [SlashCommandInfo] = [], account: AccountInfo? = nil, error: DomainError? = nil) {
        self.state = state
        self.version = version
        self.executablePath = executablePath
        self.capabilities = capabilities
        self.models = models
        self.slashCommands = slashCommands
        self.account = account
        self.error = error
    }
}

/// Lets the host record every child process it starts, so a restarted host
/// can clean up exactly those and nothing else (§6.6).
public protocol ProcessObserver: Sendable {
    func started(_ stamp: ProcessStamp, kind: String, owner: String)
    func exited(_ stamp: ProcessStamp)
}

public struct SessionRequest: Sendable {
    package var fileAccess: SessionFileAccess = .standard
    public var threadID: ThreadID
    public var sessionID: SessionID
    public var instanceID: InstanceID
    public var workspacePath: String
    public var selection: ModelSelection
    public var runtimeMode: RuntimeMode
    public var resumeNativeSessionID: String?
    /// Host-injected system-level instructions (§7.2): orchestration, roles, reply language.
    public var systemInstructions: String?
    public var environment: [String: String]
    public var executablePath: String?
    public var processObserver: (any ProcessObserver)?
    /// Where drivers write NDJSON protocol traces, when tracing is on.
    public var traceDirectory: String?
    /// In-memory, content-free diagnostic samples. Independent of debug capture.
    public var diagnostics: ProtocolDiagnostics?
    /// The host MCP server for this session (architecture §8.6): agents that
    /// support MCP get Veil's tools (browser, collaboration) through it.
    public var mcp: McpEndpoint?
    public var externalMCP: [SessionMCPServer] = []
    public var environmentRevision: UInt64 = 0
    /// Skill packages that this process must discover at startup.
    package var startupSkillIDs: [String] = []
    package var installedVersion: SemanticVersion?
    /// Lowercased slash command names already advertised by this instance in an
    /// earlier harvest or live session.
    package var advertisedSlashCommands: Set<String> = []
    public var compactWindow: UInt32?
    /// Metadata for the selected model when known at session-open time.
    public var selectedModel: ModelInfo?
    /// Native account default, independent of the model selected in a live session.
    public var defaultModelID: String?

    public init(threadID: ThreadID, sessionID: SessionID, instanceID: InstanceID, workspacePath: String, selection: ModelSelection,
                runtimeMode: RuntimeMode, resumeNativeSessionID: String? = nil, systemInstructions: String? = nil,
                environment: [String: String], executablePath: String? = nil, processObserver: (any ProcessObserver)? = nil,
                traceDirectory: String? = nil, mcp: McpEndpoint? = nil) {
        self.threadID = threadID
        self.sessionID = sessionID
        self.instanceID = instanceID
        self.workspacePath = workspacePath
        self.selection = selection
        self.runtimeMode = runtimeMode
        self.resumeNativeSessionID = resumeNativeSessionID
        self.systemInstructions = systemInstructions
        self.environment = environment
        self.executablePath = executablePath
        self.processObserver = processObserver
        self.traceDirectory = traceDirectory
        self.mcp = mcp
    }
}

/// Where an agent session reaches the host MCP server, with its own bearer token.
public struct McpEndpoint: Sendable, Equatable {
    public var url: String
    public var token: String

    /// Absolute path to the host that issued the token. Never resolve a bridge via PATH.
    public var bridgeExecutable: String?

    /// Session-specific catalog after host-side group filtering. Empty for external servers.
    public var builtinTools: Set<String>

    /// Host-authorized team operations, limited to this credential's catalog.
    public var collaborationTools: Set<String> = []

    public init(url: String, token: String, bridgeExecutable: String? = nil, builtinTools: Set<String> = []) {
        self.builtinTools = builtinTools
        self.url = url
        self.token = token
        self.bridgeExecutable = bridgeExecutable
    }
}

public struct TurnStart: Sendable {
    public var turnID: TurnID
    public var input: [TurnInput]
    public var selection: ModelSelection
    public var runtimeMode: RuntimeMode

    public init(turnID: TurnID, input: [TurnInput], selection: ModelSelection, runtimeMode: RuntimeMode) {
        self.turnID = turnID
        self.input = input
        self.selection = selection
        self.runtimeMode = runtimeMode
    }
}

/// An agent event plus the agent's own turn id when it reports one, so late
/// events are attributed to the right turn.
public struct SessionEvent: Sendable, Equatable {
    public var event: AgentEvent
    public var nativeTurnID: String?

    public init(_ event: AgentEvent, nativeTurnID: String? = nil) {
        self.event = event
        self.nativeTurnID = nativeTurnID
    }
}

/// The native boundary is inclusive. Only older count-based protocols need
/// the number of accepted, still-present turns in the suffix.
public struct ProviderRollback: Sendable {
    public let nativeTurnID: String?
    public let turns: Int

    public init(nativeTurnID: String?, turns: Int) {
        self.nativeTurnID = nativeTurnID
        self.turns = turns
    }

    public static func supported(by instance: InstanceRecord) -> Bool {
        guard instance.state.isRunnable, instance.capabilities.rollback else { return false }
        // Cached HTTP capabilities from OpenCode 1.x do not apply to ACP.
        return DriverRegistry.builtInDescriptors[instance.driver]?.policy.rollback != .disabled
    }

    public static func hasBoundary(driver: String, nativeTurnID: String?) -> Bool {
        DriverRegistry.builtInDescriptors[driver]?.policy.rollback.accepts(nativeTurnID) ?? true
    }
}

/// A live agent session attached to one Veil thread.
public protocol ProviderSession: AnyObject, Sendable {
    var capabilities: Capabilities { get }
    var events: AsyncStream<SessionEvent> { get }

    /// Returns once the agent accepted the turn (not when it finishes).
    func startTurn(_ turn: TurnStart) async throws
    func reloadSkills() async throws
    func setRuntimeMode(_ mode: RuntimeMode) async throws
    func steer(_ input: TurnInput) async throws
    func steer(_ input: TurnInput, issued: TurnInput) async throws
    func interrupt() async throws
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws
    func deliverDecision(requestID: RequestID, nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws -> DecisionDelivery
    func compact() async throws
    func rollback(turns: Int) async throws
    /// Return a replacement session ID if the provider forked the conversation.
    func rollback(_ target: ProviderRollback) async throws -> String?
    func close() async
}

/// Never expose driver errors, payloads, or user answers through delivery receipts.
public enum DecisionSendError: Error, Sendable {
    case notPending
    case incompleteWrite
}

/// A write may have reached the provider. Retrying it could duplicate work.
public enum SteeringError: Error, Sendable {
    case unconfirmed

    public static func deliveryIsUncertain(_ error: any Error) -> Bool {
        if let http = error as? OpenCodeHTTPError { return http.status == nil || (http.status ?? 0) >= 500 }
        return error is SteeringError || error is JSONRPCConnection.Failure || error is URLError || error is CancellationError
    }
}

public extension ProviderSession {
    func reloadSkills() async throws { throw ProviderFailure(VPErrorCode.providerUnsupported) }

    func steer(_ input: TurnInput, issued: TurnInput) async throws { try await steer(input) }

    /// One-way protocols can prove a write, not receipt by the agent.
    func deliverDecision(requestID: RequestID, nativeRequestID: String, kind: RequestKind,
                         decision: RequestDecision) async throws -> DecisionDelivery {
        try await respond(nativeRequestID: nativeRequestID, kind: kind, decision: decision)
        return .sent
    }

    func setRuntimeMode(_ mode: RuntimeMode) async throws {}
    /// Compaction is opt-in (§7.3): sessions without it report unsupported.
    func compact() async throws { throw ProviderFailure(VPErrorCode.turnCompactionUnsupported) }
    func rollback(_ target: ProviderRollback) async throws -> String? {
        try await rollback(turns: target.turns)
        return nil
    }

    /// Rollback is opt-in (THR-07, §7.3): sessions without it reject before touching files.
    func rollback(turns: Int) async throws { throw ProviderFailure(VPErrorCode.turnRollbackUnsupported) }
}

public struct ProviderFailure: Error, Sendable, Equatable {
    public var error: DomainError
    public init(_ error: DomainError) { self.error = error }
    public init(_ code: String, _ args: [String: String] = [:]) { error = DomainError(code, args) }
}

/// The drivers known to this host build.
public final class DriverRegistry: Sendable {
    /// An earlier build persisted these instances even on Macs without the app installed.
    package static let retiredKinds: Set<String> = ["gemini"]

    public let drivers: [String: any ProviderDriver]

    public init(_ drivers: [any ProviderDriver]) {
        self.drivers = Dictionary(drivers.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public subscript(kind: String) -> (any ProviderDriver)? {
        drivers[kind]
    }

    public var kinds: [String] {
        drivers.keys.sorted()
    }

    /// Read-only lookup for persisted instances. Never share live session pools
    /// or process state between registries.
    static let builtInDescriptors = Dictionary(uniqueKeysWithValues: builtInDrivers().map { ($0.kind, $0.descriptor) })

    /// Every real agent driver built into this host binary, in canonical order.
    public static func builtInDrivers() -> [any ProviderDriver] {
        [CodexDriver(), TraeDriver(), ClaudeDriver(), ACPDriver(.antigravity), ACPDriver(.kiro),
         ACPDriver(.grok), ACPDriver(.kimi), DSHDriver(), ACPDriver(.workbuddy),
         ACPDriver(.devin), ZCodeDriver(), PiDriver(), OpenCodeDriver(), ACPDriver(.minimax)]
    }
}

/// What a one-shot catalog harvest needs. The workspace is a host-owned
/// scratch directory, never one of the user's (§6.1).
public struct HarvestContext: Sendable {
    public var instanceID: InstanceID
    /// Only an explicit user refresh may ask a CLI to update its local catalogs.
    public var refreshSources: Bool
    public var environment: [String: String]
    public var executablePath: String?
    public var workspacePath: String
    public var processObserver: (any ProcessObserver)?
    public var onPreliminary: (@Sendable (HarvestResult) async -> Void)?

    public init(instanceID: InstanceID, environment: [String: String], executablePath: String? = nil,
                workspacePath: String, processObserver: (any ProcessObserver)? = nil,
                refreshSources: Bool = false,
                onPreliminary: (@Sendable (HarvestResult) async -> Void)? = nil) {
        self.instanceID = instanceID
        self.refreshSources = refreshSources
        self.environment = environment
        self.executablePath = executablePath
        self.workspacePath = workspacePath
        self.processObserver = processObserver
        self.onPreliminary = onPreliminary
    }
}

/// What a harvest learned. The error is informational too: agents without a
/// passive login check surface their true login state here (kimi, zcode,
/// Antigravity report it only when a session opens).
public struct HarvestResult: Sendable, Equatable {
    public var models: [ModelInfo]
    public var slashCommands: [SlashCommandInfo]
    public var error: DomainError?
    /// Model IDs are authoritative, but switches that failed or timed out
    /// yielded no evidence about those particular models' options.
    public var partialModelOptions: Bool

    public init(models: [ModelInfo], slashCommands: [SlashCommandInfo] = [], error: DomainError? = nil, partialModelOptions: Bool = false) {
        self.models = models
        self.slashCommands = slashCommands
        self.error = error
        self.partialModelOptions = partialModelOptions
    }
}
