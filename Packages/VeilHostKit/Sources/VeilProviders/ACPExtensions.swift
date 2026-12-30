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
    enum UserInput: Sendable {
        case options(request: @Sendable (String, JSONValue) -> AgentRequest?,
                     response: @Sendable ([JSONValue], RequestDecision) -> JSONValue)
        /// A separate answer RPC supersedes the pending permission request.
        case interruption(request: @Sendable (String, JSONValue, JSONValue?) throws -> AgentRequest?,
                          resolve: @Sendable (JSONRPCConnection, JSONValue, AgentRequest, RequestDecision) async throws -> DecisionDelivery)
    }

    struct Rollback: Sendable {
        let boundary: DriverPolicy.Boundary
        let resultKey: String
        let errorDataKey: String
        let rewind: @Sendable (JSONRPCConnection, JSONValue, String) async throws -> Void
    }

    /// Status messages some agents put on the ordinary text/update channel.
    enum SessionSignal {
        case retrying, compaction(CompactionUpdate.Phase), ignore
    }

    /// Reconcile a final, provider-produced patch with individual tool calls.
    struct TurnDiff: Sendable {
        let notification: String
        let promptMetadata: @Sendable (JSONValue?) -> JSONValue?
        let updates: @Sendable (JSONValue, [String: [String: JSONValue]], String) -> [AgentItem]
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
        /// Project the merged call for the timeline only. Returning nil skips
        /// a provisional frame without discarding its id or permission data.
        var presentation: (@Sendable (JSONValue, JSONValue?) -> JSONValue?)?
        var patch: (@Sendable (JSONValue, String) -> [FileChangeRecord]?)?
        var displayKind: (@Sendable (JSONValue) -> String?)?
        var commandOutput: (@Sendable (JSONValue) -> String?)?
        var commandDuration: (@Sendable (JSONValue) -> Int64?)?
        var structuredOutputWhileRunning = false
        var exitCode: (@Sendable (String?) -> Int32?)?
        var workdirKey: String?
        var readSource: (@Sendable (String) -> String)?
    }

    enum Checklist {
        case standard, standaloneSteps, incrementalTasks, prefixedTodos, toolMetadata, workBuddy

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
    var rollback: Rollback?
    var modeConfigCategory = "mode"
    /// A single thought level carries across model switches on this peer.
    var sessionWideEffort = false
    /// Resume returns the thread's last selection, including effort overrides.
    /// Only a fresh session establishes the account defaults.
    var restoresModelSelection = false
    var resolveAPIKeyAuthMethod: (@Sendable ([String: String], [String]) -> String?)?
    var apiKeyAuthTimeout: Duration = .seconds(15)
    var prepareAPIKey: (@Sendable (String, ProbeContext) async throws -> Void)?
    var removeStoredAPIKey: (@Sendable (ProbeContext) throws -> Void)?
    var postLoginArguments: [String]?
    var permissions = Permissions()
    var tools = Tools()
    var turnDiff: TurnDiff?
    var checklist = Checklist.standard
    var refusal = Refusal.standard
    var inputExcludesCachedTokens = false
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
    var usageFromUpdate: (@Sendable (JSONValue) -> (messageID: String?, usage: Usage)?)?
    var sessionSignal: (@Sendable (JSONValue) -> SessionSignal?)?
    var promptFailure: (@Sendable (JSONRPCConnection.RemoteError) -> DomainError?)?
    var sessionNotification: String?
    var rejectedWhileBusy: (@Sendable (JSONRPCConnection.RemoteError) -> Bool)?

    func acceptsSessionUpdate(_ method: String) -> Bool {
        method == "session/update" || method == sessionNotification
    }

    static let antigravity = Self(
        permissions: .init(userInput: .options(request: ACPAntigravitySupport.userInputRequest,
                                               response: ACPAntigravitySupport.userInputResponse)),
        checklist: .standaloneSteps, refusal: .rateLimit, inputExcludesCachedTokens: true)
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
