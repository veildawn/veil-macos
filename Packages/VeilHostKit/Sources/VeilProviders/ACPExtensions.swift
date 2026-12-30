import Foundation
import VeilEngine
import VeilProtocol

package protocol ModelLoadReporting: Sendable {
    func modelLoad(for models: [ModelInfo]) async -> [String: String]
}

extension ACPDriver: ModelLoadReporting {
    package func modelLoad(for models: [ModelInfo]) async -> [String: String] {
        guard let load = profile.extensions.modelLoad else { return [:] }
        return await load(models.filter { $0.reportsLoad == true })
    }
}

/// Optional protocol extensions. A vendor can customize one translation
/// without taking ownership of turn ordering, policy checks or RPC lifetimes.
struct ACPExtensions: Sendable {
    struct UserInput: Sendable {
        var request: @Sendable (String, JSONValue) -> AgentRequest?
        var response: @Sendable ([JSONValue], RequestDecision) -> JSONValue
    }

    struct Permissions: Sendable {
        var userInput: UserInput?
        var request: (@Sendable (String, JSONValue, JSONValue, String) -> AgentRequest?)?
        var allow: @Sendable ([JSONValue]) -> JSONValue? = { ACPMapping.option($0, kinds: ["allow_once", "allow_always"]) }
        var teamTool: (@Sendable (JSONValue, [JSONValue], Set<String>) -> JSONValue?)?
        var acceptRelativeEdits = false
    }

    struct Tools: Sendable {
        var ignore: (@Sendable (JSONValue) -> Bool)?
        var patch: (@Sendable (JSONValue, String) -> [FileChangeRecord]?)?
        var displayKind: (@Sendable (JSONValue) -> String?)?
        var commandOutput: (@Sendable (JSONValue) -> String?)?
        var structuredOutputWhileRunning = false
        var exitCode: (@Sendable (String?) -> Int32?)?
        var workdirKey: String?
        var readSource: (@Sendable (String) -> String)?
    }

    enum Checklist {
        case standard, standaloneSteps, incrementalTasks, prefixedTodos, toolMetadata

        func writerName(_ call: JSONValue, id: String) -> String? {
            switch self {
            case .incrementalTasks: call["_meta"]?["kiro"]?["toolId"]?.string
            case .toolMetadata: call["_meta"]?["x.ai/tool"]?["name"]?.string
            case .prefixedTodos: id.hasPrefix("todo_write:") ? "todo_write" : nil
            default: nil
            }
        }
    }
    enum Refusal { case standard, rateLimit, contentFilter }

    var policy = DriverPolicy()
    var modeConfigCategory = "mode"
    var resolveAPIKeyAuthMethod: (@Sendable ([String: String], [String]) -> String?)?
    var apiKeyAuthTimeout: Duration = .seconds(15)
    var prepareAPIKey: (@Sendable (String, ProbeContext) async throws -> Void)?
    var removeStoredAPIKey: (@Sendable (ProbeContext) throws -> Void)?
    var postLoginArguments: [String]?
    var permissions = Permissions()
    var tools = Tools()
    var checklist = Checklist.standard
    var refusal = Refusal.standard
    var inputExcludesCachedTokens = false
    /// Allow falling back to bare `/compact` when `available_commands_update`
    /// never arrives on a session (e.g. a degraded `session/resume`). An
    /// explicit command list that omits `compact` is still respected.
    var fallbackSlashCompact = false
    var compactMethod: (@Sendable (JSONValue?) -> String?)?
    /// Catalog discovery and interactive sessions must select the same product.
    var sessionEnvironment: @Sendable (InstanceID, [String: String]) -> [String: String] = { _, env in env }
    var readModelMetadata: (@Sendable (JSONValue, inout ModelInfo) -> Void)?
    /// A complete model selector may supersede the startup list. Bind any
    /// instance-specific metadata source without retaining the launch environment.
    typealias CatalogSnapshot = @Sendable ([ModelInfo]) -> [ModelInfo]
    var catalogSnapshot: (@Sendable (InstanceID, [String: String]) async -> CatalogSnapshot)?
    var isTransientCatalogError: (@Sendable (JSONRPCConnection.RemoteError) -> Bool)?
    var modelLoad: (@Sendable ([ModelInfo]) async -> [String: String])?
    var usageFromUpdate: (@Sendable (JSONValue) -> Usage?)?
    var sessionNotification: String?
    var rejectedWhileBusy: (@Sendable (JSONRPCConnection.RemoteError) -> Bool)?

    func acceptsSessionUpdate(_ method: String) -> Bool {
        method == "session/update" || method == sessionNotification
    }

    static let antigravity = Self(
        permissions: .init(userInput: .init(request: ACPAntigravitySupport.userInputRequest,
                                            response: ACPAntigravitySupport.userInputResponse)),
        checklist: .standaloneSteps, refusal: .rateLimit, inputExcludesCachedTokens: true,
        fallbackSlashCompact: true)
    static let kiro = Self(
        policy: .init(steeringMedia: .reference, quota: .init(scope: .all, includeBonus: true)),
        permissions: .init(request: ACPKiroSupport.approvalRequest, allow: ACPKiroSupport.canAutoApprove),
        tools: .init(ignore: ACPKiroSupport.isInternalCloudConfigCall),
        checklist: .incrementalTasks,
        compactMethod: { metadata in
            let method = "_kiro/session/compact"
            return metadata?["kiro"]?["extensionMethods"]?.array?.contains(.string(method)) == true ? method : nil
        })
    static let grok = Self(policy: .init(steeringMedia: .reference, quota: .init(scope: .all)), tools: .init(
        displayKind: { call in
            // Grok sends metadata before the standard tool kind. This is
            // display-only and must never grant permissions.
            if let kind = call["kind"]?.string { return kind }
            let initial = call["_meta"]?["x.ai/tool"]?["kind"]?.string
            return initial == "write" ? "edit" : initial
        }, commandOutput: { $0["rawOutput"]?["output_for_prompt"]?.string }), checklist: .toolMetadata,
        sessionNotification: "_x.ai/session_notification")
    static let kimi = Self(policy: .init(steeringMedia: .video, rollback: .tagged(KimiSession.boundary)), tools: .init(structuredOutputWhileRunning: true),
                           rejectedWhileBusy: { $0.code == -32600 && $0.data?["code"] == "turn.agent_busy" })
    static let devin = Self(policy: .init(quota: .init(scope: .all, allowSingleSpendingWindow: true)),
                            permissions: .init(teamTool: ACPDevinSupport.teamToolApproval), checklist: .prefixedTodos)
    static let openCode = Self(policy: .init(rollback: .disabled, quota: .init(providerID: "opencode-go", accountKind: "opencode_go")),
                               permissions: .init(acceptRelativeEdits: true), refusal: .contentFilter)
    static let dsh = Self(policy: .init(steeringMedia: .conditionalImage),
                          tools: .init(patch: DSHDriver.patchChanges, displayKind: DSHDriver.displayKind,
                                       exitCode: DSHDriver.exitCode, workdirKey: "workdir", readSource: DSHDriver.readSource))
}
