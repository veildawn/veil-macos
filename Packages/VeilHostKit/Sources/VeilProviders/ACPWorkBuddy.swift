import Foundation
import VeilEngine
import VeilProtocol
import VeilToolchain

extension ACPProfile {
    /// WorkBuddy Code's standalone CLI is published as CodeBuddy Code. Its
    /// --acp transport uses one project per process and resumes via session/load.
    public static let workbuddy: ACPProfile = {
        let cli = DriverCLI("workbuddy")
        let login = ACPBrowserLogin(defaultTarget: "mainland-cn", routes: [
            "mainland-cn": .init(site: "codebuddy.cn", method: "internal"),
            "global": .init(site: "codebuddy.ai", method: "external"),
        ])
        var profile = ACPProfile(
            cli: cli, arguments: ProviderManifest.workBuddyArguments, steering: .workBuddy,
            clientMetadata: ["codebuddy.ai": ["question": true, "requestChangesDiff": true]],
            sessionModes: [.supervised: "default", .autoAcceptEdits: "acceptEdits", .auto: "auto", .fullAccess: "fullAccess"],
            approvesEverything: [], resume: true, imageInput: true, usageReporting: true, compaction: true,
            usageFetcher: { try await WorkBuddyAccountUsage.fetch($0) },
            accountLoginTargets: login.routes.mapValues(\.site), loginTargetKind: .region,
            isolation: AgentIsolation(cli.minimumVersion.description, ".codebuddy/skills",
                                      skillImportDirectories: [".agents/skills"],
                                      homeDirectories: [".codebuddy", ".codebuddy/auth"],
                                      homePathVariables: ["CODEBUDDY_CONFIG_DIR": ".codebuddy",
                                                          "CODEBUDDY_AUTH_FILE_PATH": ".codebuddy/auth/session.info"],
                                      // A warm CLI can answer session/new from an old account
                                      // catalog and only publish the current one seconds later.
                                      staticVariables: ["DISABLE_AUTOUPDATER": "1", "CODEBUDDY_DISABLE_PRODUCT_CACHE": "1"]),
            apiKeySupport: .environmentVariable("CODEBUDDY_API_KEY"))
        profile.browserLogin = login
        profile.extensions.sessionWideEffort = true
        profile.extensions.permissions.userInput = .interruption(request: WorkBuddyInteraction.question, resolve: WorkBuddyInteraction.resolve)
        profile.extensions.sessionSignal = WorkBuddyInteraction.signal
        profile.extensions.promptFailure = { $0.data.flatMap(WorkBuddyInteraction.promptFailure) }
        profile.extensions.rollback = .init(boundary: .init(prefix: "workbuddy:"), resultKey: "userMessageId",
                                            errorDataKey: "codebuddy.ai/userMessageId", rewind: WorkBuddyInteraction.rewind)
        // Prefixing the first text block turns /context and /cost into model
        // requests. The launch option keeps the rules through load and rollback.
        profile.transport.appendSystemPromptFlag = "--append-system-prompt"
        profile.transport.startupRefresh = WorkBuddySessionFile.startupRefresh
        // Live sessions publish commands. A missing list alone doesn't warrant
        // another credential-mutating launch on a periodic probe.
        profile.transport.retryMissingCommands = false
        // A generic -32000 during refresh doesn't establish that the account
        // is signed out. Keep explicit authentication errors authoritative.
        profile.extensions.isTransientCatalogError = { error in
            guard error.code == -32000, error.data?["category"] != "auth",
                  ProviderFailureClassifier.declaredKind(error.data) == nil else { return false }
            let text = ProviderFailureClassifier.text(message: error.message, data: error.data).lowercased()
            guard !text.contains("session has been revoked"), !ProviderFailureClassifier.isAuthentication(text) else { return false }
            return text.contains("session site mismatch") || text.contains("status code 401")
        }
        profile.apiKeyEnvironment = ["CODEBUDDY_INTERNET_ENVIRONMENT": "internal"]
        // The international service selects a different catalog for CodeBuddy,
        // the standalone CLI's default application name. Keep its own version.
        profile.extensions.sessionEnvironment = { instance, env in
            guard env["CLIENT_INFO_APPLICATION_NAME"] == nil,
                  WorkBuddyAccountUsage.isInternational(instance, environment: env) else { return env }
            var result = env
            result["CLIENT_INFO_APPLICATION_NAME"] = "WorkBuddy"
            return result
        }
        profile.extensions.catalogSnapshot = { instance, env in
            let membership = await WorkBuddyAccountUsage.internationalMembership(instance, environment: env)
            return WorkBuddyCatalog.snapshot(environment: env, membership: membership)
        }
        profile.extensions.modelLoad = { models in
            var result: [String: String] = [:]
            for (region, group) in Dictionary(grouping: models, by: { $0.loadRegion ?? .mainland }) {
                let levels = await WorkBuddyCatalog.load(group.map(\.id), region: region)
                result.merge(levels) { _, latest in latest }
            }
            return result
        }
        profile.extensions.readModelMetadata = { entry, model in
            model.creditMultiplier = WorkBuddyCatalog.creditMultiplier(entry["_meta"]?["credits"])
            if model.creditMultiplier == 0 { model.freeAccess = .free }
            guard let metadata = entry["_meta"], metadata["supportsReasoning"] == false || metadata["effortOptions"]?.array != nil else { return }
            model.effortOptionsKnown = true
            model.efforts = metadata["supportsReasoning"] == false ? [] : ACPMapping.values(metadata["effortOptions"])
            if let preferred = model.defaultEffort, !model.efforts.contains(preferred) { model.defaultEffort = nil }
        }
        profile.extensions.tools = .init(presentation: WorkBuddyTools.presentation, patch: WorkBuddyTools.changes,
                                         commandDuration: WorkBuddyTools.commandDuration, structuredOutputWhileRunning: true,
                                         readSource: WorkBuddyTools.readSource)
        profile.extensions.checklist = .workBuddy
        profile.extensions.turnDiff = .init(notification: "_codebuddy.ai/requestChangesDiff", promptMetadata: { metadata in
            metadata?["codebuddy.ai"]?["requestChangesDiff"] == true ? ["codebuddy.ai/requestChangesDiff": true] : nil
        }, updates: WorkBuddyTools.diffUpdates)
        profile.extensions.usageFromUpdate = WorkBuddyTools.usage
        return profile
    }()
}

enum WorkBuddyInteraction {
    /// CodeBuddy 2.192.0 handles session/steer without advertising it in initialize.
    static func steer(_ rpc: JSONRPCConnection, params: JSONValue) async throws {
        let result = try await rpc.request("session/steer", params, timeout: .seconds(10))
        guard let steered = result["steered"]?.bool else { throw SteeringError.unconfirmed }
        guard steered else { throw ProviderFailure(VPErrorCode.threadNotRunning) }
    }

    static func promptFailure(_ data: JSONValue) -> DomainError? {
        // A custom endpoint can reject its own key while the WorkBuddy
        // account is healthy. The upstream text may contain the key itself.
        if data["category"] == "custom_model_auth" {
            return DomainError(VPErrorCode.providerTurnFailed, ["driver": "workbuddy", "reason": "invalid_api_key"])
        }
        if data["statusCode"] == 404, let message = data["message"]?.string?.lowercased(),
           message.hasPrefix("the model "), message.hasSuffix(" does not exist") {
            return DomainError(VPErrorCode.providerModelUnavailable, ["driver": "workbuddy"])
        }
        return nil
    }

    static func signal(_ update: JSONValue) -> ACPExtensions.SessionSignal? {
        guard let meta = update["_meta"] else { return nil }
        // Team members share the wire but their text, calls and usage do not
        // belong to the foreground assistant's response.
        if let member = meta["codebuddy.ai/memberEvent"]?.string, !member.isEmpty { return .ignore }
        if update["sessionUpdate"] == "session_info_update", meta["codebuddy.ai/agentPhase"]?["phase"] == "retrying" {
            return .retrying
        }
        guard update["sessionUpdate"] == "agent_message_chunk", meta["codebuddy.ai/isCompactInternal"] == true else { return nil }
        // 2.192.0 sends an opening fragment and then a complete XML snapshot.
        // Only the tagged closing record proves the context was compacted.
        let text = update["content"]?["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.hasSuffix("</conversation_history_summary>") { return .compaction(.completed) }
        if text.hasPrefix("<conversation_history_summary>") { return .compaction(.started) }
        return .ignore
    }

    /// Questions arrive on the permission channel even in full access mode.
    /// Only the native AskUserQuestion payload can start an answer exchange.
    static func question(native: String, params: JSONValue, tracked: JSONValue?) throws -> AgentRequest? {
        guard let call = params["toolCall"],
              call["_meta"]?["codebuddy.ai/toolName"] == "AskUserQuestion"
                || tracked?["_meta"]?["codebuddy.ai/toolName"] == "AskUserQuestion" else { return nil }
        // Verify both frames independently. Merging the request first can
        // overwrite a conflicting command or MCP tool's name and arguments.
        func isQuestion(_ value: JSONValue) -> Bool {
            WorkBuddyTools.nativeName(value) == "AskUserQuestion"
                && (value["kind"] == nil || value["kind"] == "other")
                && !ACPMapping.hasExplicitShellCommandInput(value)
        }
        guard isQuestion(call), tracked.map(isQuestion) != false,
              let tool = call["toolCallId"]?.string, !tool.isEmpty, let input = call["rawInput"],
              let entries = input["questions"]?.array, !entries.isEmpty else { throw DecisionSendError.notPending }
        var questions = ClaudeMapping.askQuestions(input)
        guard questions.count == entries.count else { throw DecisionSendError.notPending }
        for index in questions.indices { questions[index].id = "q_\(index)" }
        return AgentRequest(nativeID: native, kind: .question, nativeItemID: tool, questions: questions)
    }

    /// Selecting "allow" on its own leaves AskUserQuestion waiting forever.
    /// The CLI settles the tool and acknowledges the answer on a separate RPC.
    static func resolve(rpc: JSONRPCConnection, session: JSONValue, question: AgentRequest,
                        decision: RequestDecision) async throws -> DecisionDelivery {
        guard let tool = question.nativeItemID else { throw DecisionSendError.notPending }
        var params: [String: JSONValue] = ["sessionId": session, "toolCallId": .string(tool)]
        var noteDelivered: Bool?
        switch decision.kind {
        case .answer:
            var answers: [String: JSONValue] = [:]
            for answer in decision.answers {
                guard let field = question.questions.first(where: { $0.id == answer.questionID }),
                      answers[field.id] == nil, let first = answer.values.first,
                      field.multiSelect || answer.values.count == 1 else { throw DecisionSendError.notPending }
                answers[field.id] = field.multiSelect ? .array(answer.values.map(JSONValue.string)) : .string(first)
            }
            guard answers.count == question.questions.count else { throw DecisionSendError.notPending }
            params["answers"] = .object(answers)
            params["decision"] = "allow"
        case .cancel, .decline, .declineForSession:
            params["decision"] = "deny"
            // The CLI discards feedback inside "deny". Queue the note while
            // the question is still blocking the next model request.
            if let text = decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                do {
                    try await steer(rpc, params: ["sessionId": session, "contentBlocks": [["type": "text", "text": .string(text)]]])
                    noteDelivered = true
                } catch { noteDelivered = false }
            }
        default: throw DecisionSendError.notPending
        }
        let result: JSONValue
        do {
            result = try await rpc.request("_codebuddy.ai/resolveInterruption", .object(params), timeout: .seconds(10))
        } catch {
            throw DecisionSendError.incompleteWrite
        }
        if let noteDelivered, !noteDelivered || result["resolved"] != true { return .uncertain }
        if result["resolved"] == false { throw DecisionSendError.notPending }
        return result["resolved"] == true ? .confirmed : .uncertain
    }

    static func rewind(rpc: JSONRPCConnection, session: JSONValue, id: String) async throws {
        // The host owns file restoration and validates the checkpoint separately.
        let failure = ProviderFailure(VPErrorCode.turnRollbackUnsupported, ["driver": "workbuddy"])
        let result: JSONValue
        do {
            result = try await rpc.request("_codebuddy.ai/session/rollback", [
                "sessionId": session, "targetMessageId": .string(id), "reason": "resend_edit", "files": false,
            ], timeout: .seconds(30), orderedReply: true)
        } catch { throw failure }
        guard result["applied"] == true else { throw failure }
    }
}
