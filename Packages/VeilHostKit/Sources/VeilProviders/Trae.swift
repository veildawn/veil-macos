import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// TRAE CLI speaks app-server over stdio. Its configuration and skills live
/// under TRAE_HOME, while credentials and rollouts live under TRAECLI_HOME.
public struct TraeDriver: ProviderDriver {
    static let cli = DriverCLI("trae")
    public static let isolation = AgentIsolation(cli.minimumVersion.description, ".trae/skills",
                                                supportsSkillReload: true, homeDirectories: [".trae", ".trae/cli"],
                                                homePathVariables: ["TRAE_HOME": ".trae", "TRAECLI_HOME": ".trae/cli"])
    public static let descriptor = DriverDescriptor(cli: cli, readOnlyRoles: .native, sharesSessionProcess: true, receivesBuiltinMCP: true,
                                                   isolation: isolation, supportsCustomModelProviders: true,
                                                   exclusiveProviderAPI: "openai-responses")
        .withPolicy(.init(steeringMedia: .sampledVideo, rollback: .nativeID,
                          loginAccountKinds: ["personal": ["trae_personal"],
                                              "enterprise": ["trae_enterprise", "trae_private_deployment"]]))
    public var descriptor: DriverDescriptor { Self.descriptor }
    public var kind: String { Self.cli.kind }
    public var declaredCapabilities: Capabilities { AppServerAgent.trae.capabilities }
    private let pool = CodexServerPool(agent: .trae)

    public init() {}

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        let launch: CodexLaunch
        do { launch = try CodexLaunch(context.environment, agent: .trae) }
        catch {
            return ProbeResult(state: .error, capabilities: declaredCapabilities,
                               error: DomainError(VPErrorCode.providerUnsupported, ["driver": kind]))
        }
        let cli: VerifiedCLI
        switch await probeStandardCLI(context, capabilities: declaredCapabilities, environment: launch.environment) {
        case .ready(let verified): cli = verified
        case .failed(let result): return result
        }
        if let provider = launch.provider {
            return await AppServerAgent.trae.probe(provider, launch: launch, cli: cli, context: context)
        }
        do {
            return try await AppServerAgent.trae.withProbeServer(executable: cli.path, environment: launch.environment,
                instanceID: context.instanceID, observer: context.processObserver) { rpc in
                let read = try await rpc.request("account/read", ["refreshToken": false], timeout: .seconds(10))
                var caps = declaredCapabilities
                let requiresAuth = AppServerAgent.trae.requiresAuth(read)
                if read["account"]?["type"]?.string == nil && requiresAuth != false {
                    caps.supportsCustomModelProviders = read["account"]?.isNull == true &&
                        requiresAuth == true && AppServerAgent.trae.hasNoCredentials(launch.environment)
                    return ProbeResult(state: .notLoggedIn, version: cli.version.description, executablePath: cli.path,
                                       capabilities: caps, error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind],
                                           recovery: [.runSetup(instance: context.instanceID, driver: kind)]))
                }
                let models = try await AppServerAgent.trae.fetchModels(rpc)
                let skills = (try? await AppServerAgent.fetchSkills(rpc, cwd: launch.environment["HOME"])) ?? []
                var limits: JSONValue?
                if read["account"]?["type"]?.string == "trae" {
                    limits = try? await rpc.request("account/rateLimits/read", timeout: .seconds(10))
                }
                return ProbeResult(state: .ready, version: cli.version.description, executablePath: cli.path,
                                   capabilities: caps, models: models, slashCommands: CodexMapping.slashCommands(skills),
                                   account: TraeMapping.account(read, limits: limits))
            }
        } catch let error as JSONRPCConnection.RemoteError where TraeMapping.needsLogin(error) {
            // An expired credential can still yield an identity before model/list rejects it.
            return ProbeResult(state: .notLoggedIn, version: cli.version.description, executablePath: cli.path,
                               capabilities: declaredCapabilities, error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind],
                                   recovery: [.runSetup(instance: context.instanceID, driver: kind)]))
        } catch {
            let failure = (error as? ProviderFailure)?.error ?? DomainError(VPErrorCode.providerProtocolError, ["driver": kind, "step": "probe"])
            return ProbeResult(state: .error, version: cli.version.description, executablePath: cli.path,
                               capabilities: declaredCapabilities, error: failure)
        }
    }

    public func accountUsage(_ context: ProbeContext) async throws -> AccountInfo? {
        if context.environment[ModelProviderBinding.catalogVariable] != nil { return nil }
        guard let path = context.executablePath else { throw ProviderFailure(VPErrorCode.providerNotInstalled) }
        return try await AppServerAgent.trae.withProbeServer(executable: path, environment: context.environment,
            instanceID: context.instanceID, observer: context.processObserver) { rpc in
            let read = try await rpc.request("account/read", ["refreshToken": false], timeout: .seconds(10))
            guard let type = read["account"]?["type"]?.string else {
                if AppServerAgent.trae.requiresAuth(read) == false { return nil }
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": kind])
            }
            let limits = type == "trae" ? try await rpc.request("account/rateLimits/read", timeout: .seconds(10)) : nil
            return TraeMapping.account(read, limits: limits)
        }
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        try await pool.openSession(request)
    }

    public func closeInstance(_ instanceID: InstanceID) async {
        await pool.close(instance: instanceID)
    }
}

enum TraeMapping {
    static func needsLogin(_ error: JSONRPCConnection.RemoteError) -> Bool {
        error.message.localizedCaseInsensitiveContains("No Trae auth token available") ||
            ProviderFailureClassifier.classify(message: error.message, data: error.data) == .authentication
    }

    static func model(_ value: JSONValue) -> ModelInfo? {
        guard value["businessMetadata"]?["access"]?["assessment"]?["type"]?.string != "blocked",
              var model = CodexMapping.model(value) else { return nil }
        model.providerID = value["modelProviderId"]?.string
        model.effortOptionsKnown = value["supportedReasoningEfforts"]?.array != nil
        return model
    }

    static func account(_ read: JSONValue, limits: JSONValue?) -> AccountInfo? {
        guard let account = read["account"], account["type"]?.string == "trae" else {
            return CodexMapping.account(read, limits: nil)
        }
        let kind = switch account["accountKind"]?.string {
        case "personal": "trae_personal"
        case "enterprise": "trae_enterprise"
        case "privateDeployment": "trae_private_deployment"
        case "employee": "trae_employee"
        default: "trae"
        }
        let identity = AccountIdentity.resolve(email: nil, username: account["displayName"]?.string, id: account["userId"]?.string)
        var usage: [AccountInfo.UsageWindow] = []
        let buckets = limits?["rateLimitsByLimitId"]
        let snapshots = [buckets?[kind], buckets?["default"], limits?["rateLimits"]].compactMap { $0 }
        var credits = snapshots.lazy.compactMap { CodexMapping.creditBalance($0["credits"]) }.first
        var plan: String?
        if let personal = limits?["personalPlan"] {
            switch personal["type"]?.string {
            case "noActiveSubscription":
                plan = "no_active_subscription"
            case "active":
                if let remaining = UsageMapping.usedPercent(personal["remainingPercent"]) {
                    usage.append(.init(usedPercent: max(0, 100 - remaining), resetsAt: UsageMapping.epoch(personal["endsAt"]), kind: .monthly))
                }
            case "unlimited" where credits == nil:
                credits = .init(amount: nil, unlimited: true, hasCredits: true)
            default:
                break
            }
        }
        if let agent = limits?["agentPlan"] {
            if let period = agent["currentPeriod"], let used = UsageMapping.spend(used: period["used"], limit: period["quota"]) {
                usage.append(.init(usedPercent: min(100, used), resetsAt: UsageMapping.epoch(period["resetsAt"]), kind: .monthly))
            }
            if let addon = UsageMapping.number(agent["addonRemainingAfp"]), credits == nil {
                credits = .init(amount: String(addon), unlimited: false, hasCredits: addon > 0)
            }
        }
        // Legacy and keyed snapshots may mirror one another. Take each measurement once.
        usage += snapshots.lazy.map { CodexMapping.windows($0, scope: nil) }.first { !$0.isEmpty } ?? []
        // A personal account can hold spendable credits without an active subscription.
        let layout: AccountInfo.UsageLayout = usage.isEmpty && credits != nil ? .creditVault : .cadenceArcs
        return AccountInfo(kind: kind, plan: plan, usage: usage, credits: credits,
                           accountName: identity?.name, accountNameKind: identity?.kind, layout: layout, accent: .emerald)
    }
}
