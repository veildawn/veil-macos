import Darwin
import Foundation
import VeilEngine
import VeilProtocol

extension ACPProfile {
    /// `mcode acp` (MiniMax Code 0.9.3+): stdio ACP with permission modes in
    /// `_permission` config options, file-based OAuth per isolated data dir and
    /// per-region API key authentication.
    public static let minimax: ACPProfile = {
        let cli = DriverCLI("minimax")
        var profile = ACPProfile(
            cli: cli, arguments: ["acp", "--no-ptc"], steering: .minimax,
            clientMetadata: ["terminal-auth": true,
                             "minimax-code/extensions": ["version": 1, "notifications": true]],
            sessionModes: [.supervised: "default", .auto: "auto", .fullAccess: "bypassPermissions"],
            approvesEverything: [], resume: true, imageInput: true, videoInput: false,
            usageReporting: true, compaction: true,
            usageFetcher: { try await MinimaxAccountUsage.fetch($0) },
            accountLoginTargets: ["mainland-cn": "minimax.cn", "global": "minimax.io"],
            loginTargetKind: .region, probeModelOptions: false, subagentFormat: .minimax,
            isolation: AgentIsolation(cli.minimumVersion.description, ".minimax/skills",
                                      skillImportDirectories: [".agents/skills"],
                                      homeDirectories: [".minimax"],
                                      homePathVariables: ["MINIMAX_DATA_DIR": ".minimax",
                                                          "MAVIS_DATA_DIR": ".minimax"],
                                      staticVariables: ["MCODE_DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "1"]),
            apiKeySupport: .environmentVariable("MCODE_PROVIDER_API_KEY"))
        profile.extensions.policy = DriverPolicy(steeringMedia: .reference)
        profile.extensions.modeConfigCategory = "_permission"
        profile.extensions.restoresModelSelection = true
        profile.extensions.inputExcludesCachedTokens = true
        profile.extensions.apiKeyAuthTimeout = .seconds(90)
        profile.extensions.postLoginArguments = ["provider", "use", "token-plan"]
        profile.extensions.resolveAPIKeyAuthMethod = { environment, methods in
            MinimaxAccountUsage.resolveAPIKeyAuthMethod(environment: environment, methods: methods)
        }
        profile.extensions.prepareAPIKey = { key, context in
            try await MinimaxAccountUsage.prepareAPIKey(key, context: context)
        }
        profile.extensions.removeStoredAPIKey = ACPMinimaxSupport.removeStoredAPIKey
        profile.extensions.readModelMetadata = ACPMinimaxSupport.readModelMetadata
        profile.extensions.promptFailure = ACPMinimaxSupport.promptFailure
        profile.extensions.permissions.userInput = .options(
            request: ACPMinimaxSupport.userInputRequest,
            response: ACPMinimaxSupport.userInputResponse)
        profile.extensions.tools.presentation = MinimaxTools.presentation
        profile.extensions.tools.patch = MinimaxTools.changes
        // `todowrite` contains "write" so mcode labels its ACP kind `edit`; it
        // is a checklist, never a file change.
        profile.extensions.tools.displayKind = { call in
            (call["name"]?.string ?? call["title"]?.string)?.lowercased() == "todowrite" ? "other" : nil
        }
        profile.extensions.permissions.request = { native, params, call, workspace in
            guard (call["name"]?.string ?? call["title"]?.string)?.lowercased() == "todowrite",
                  var copy = call.object else { return nil }
            copy["kind"] = "other"
            return ACPMapping.request(native: native, call: .object(copy),
                                      options: params["options"]?.array ?? [], workspace: workspace)
        }
        return profile
    }()
}

enum ACPMinimaxSupport {
    /// A rejection by a custom endpoint is independent of the MiniMax account.
    /// mcode 0.9.3 embeds the upstream HTTP status in the RPC message, which
    /// can also contain the rejected key. Only expose the normalized reason.
    static func promptFailure(_ error: JSONRPCConnection.RemoteError) -> DomainError? {
        guard error.code == -32603, ProviderFailureClassifier.declaredKind(error.data) == nil,
              let match = error.message.firstMatch(of: /BYOK provider custom_provider:\S+ upstream error: (401|403|404)\b/) else { return nil }
        if match.1 == "404" {
            let detail = error.message[match.range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard detail.hasPrefix("the model "), detail.hasSuffix(" does not exist") else { return nil }
            return DomainError(VPErrorCode.providerModelUnavailable, ["driver": "minimax"])
        }
        let reason = match.1 == "401" ? "invalid_api_key" : "forbidden"
        return DomainError(VPErrorCode.providerTurnFailed, ["driver": "minimax", "reason": reason])
    }

    /// mcode authenticate saves the key in config.yaml. "provider use token-plan"
    /// alone switches the source but leaves the key on disk. Use mcode's lock
    /// directory and replace both settings in one private, atomic write.
    static func removeStoredAPIKey(_ context: ProbeContext) throws {
        guard context.environment["VEIL_AGENT_INSTANCE"] == context.instanceID.rawValue else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let dir = try MinimaxAccountUsage.dataDirectory(in: context.environment)
        let file = dir.data.appendingPathComponent("config.yaml")
        try IsolatedStorage.verifyAncestors(file, inside: dir.home, isolated: true)
        let lock = file.appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { _ = rmdir(lock.path) }
        guard let data = try IsolatedStorage.readRegularFile(file) else { return }
        guard let source = String(data: data, encoding: .utf8) else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let clean = try removingKey(from: source)
        if clean != source { try IsolatedStorage.writePrivateFile(Data(clean.utf8), to: file) }
    }

    /// Edit only mcode's block mapping. Reject unfamiliar representations of
    /// the secret instead of silently leaving it behind or rewriting other providers.
    private static func removingKey(from source: String) throws -> String {
        let failure = ProviderFailure(VPErrorCode.isolationFailed)
        let newline = source.contains("\r\n") ? "\r\n" : "\n"
        var lines = source.components(separatedBy: newline)
        var inAPI = false
        var rootIndent: Int?
        var keyIndent: Int?
        var removedIndent: Int?
        for i in lines.indices {
            let line = lines[i]
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.hasPrefix("#") { continue }
            let indent = line.prefix(while: { $0 == " " }).count
            if let removedIndent, indent > removedIndent { throw failure }
            removedIndent = nil
            if rootIndent == nil { rootIndent = indent }
            if indent == rootIndent {
                let field = text.prefix(while: { $0 != ":" }).trimmingCharacters(in: .whitespaces)
                inAPI = field == "minimax_api"
                keyIndent = nil
                if inAPI {
                    let rest = text.drop(while: { $0 != ":" }).dropFirst().trimmingCharacters(in: .whitespaces)
                    guard rest.isEmpty || rest.hasPrefix("#") || rest == "{}" else { throw failure }
                } else if field == "minimaxModelSource" {
                    lines[i] = String(line.prefix(indent)) + "minimaxModelSource: token_plan"
                } else if field.contains("minimax_api") || field.contains("minimaxModelSource") || field.hasPrefix("{") || field == "<<" {
                    throw failure
                }
            } else if inAPI {
                if keyIndent == nil { keyIndent = indent }
                guard indent == keyIndent else { continue }
                if text.hasPrefix("apiKey:") {
                    lines[i] = ""
                    removedIndent = indent
                } else if text.contains("apiKey") || text.hasPrefix("<<:") {
                    throw failure
                }
            }
        }
        return lines.joined(separator: newline)
    }

    static func readModelMetadata(entry: JSONValue, model: inout ModelInfo) {
        let meta = entry["_meta"]?["minimax-code/model"]
        let thinking = meta?["thinking"]
        let mode = thinking?["mode"]?.string
        let variant = meta?["variant"]?.string
        if thinking == nil || thinking == .null || mode == "forced_off" || variant == "" {
            model.efforts = []
            model.defaultEffort = nil
            model.effortOptionsKnown = true
            return
        }
        var seen = Set<String>()
        let efforts = (thinking?["effortOptions"]?.array ?? []).compactMap { value -> String? in
            guard let text = value.string, !text.isEmpty, seen.insert(text).inserted else { return nil }
            return text
        }
        model.efforts = efforts
        if let preferred = thinking?["defaultEffort"]?.string, efforts.contains(preferred) {
            model.defaultEffort = preferred
        } else {
            model.defaultEffort = nil
        }
        model.effortOptionsKnown = true
    }

    private static func optionIDs(_ params: JSONValue) -> (ids: [String], options: [JSONValue], cancelID: String?)? {
        guard let options = params["options"]?.array, !options.isEmpty else { return nil }
        var ids: [String] = []
        for option in options {
            guard let id = option["optionId"]?.string, !id.isEmpty, id.hasPrefix("questionnaire:") else { return nil }
            ids.append(id)
        }
        let cancel = options.last(where: {
            $0["kind"]?.string == "reject_once" && $0["optionId"]?.string?.hasSuffix(":cancel") == true
        })?["optionId"]?.string ?? (ids.last?.hasSuffix(":cancel") == true ? ids.last : nil)
        return (ids, options, cancel)
    }

    static func userInputRequest(native: String, params: JSONValue) -> AgentRequest? {
        guard let parsed = optionIDs(params) else { return nil }
        let toolCallID = params["toolCall"]?["toolCallId"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? native
        var choices: [QuestionRecord.Option] = []
        for option in parsed.options {
            guard let id = option["optionId"]?.string, id != parsed.cancelID,
                  let label = choiceLabel(for: option) else { continue }
            choices.append(QuestionRecord.Option(label: label))
        }
        guard !choices.isEmpty else { return nil }
        let rawTitle = params["toolCall"]?["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = rawTitle?.isEmpty == false ? rawTitle! : "Choose an option."
        let question = QuestionRecord(id: toolCallID, header: "Question", text: prompt,
                                      options: choices, allowOther: false, secret: false, multiSelect: false)
        return AgentRequest(nativeID: native, kind: .question, nativeItemID: toolCallID,
                            reason: prompt, questions: [question])
    }

    static func userInputResponse(options: [JSONValue], decision: RequestDecision) -> JSONValue {
        let cancelID = options.last(where: {
            $0["kind"]?.string == "reject_once" && $0["optionId"]?.string?.hasSuffix(":cancel") == true
        })?["optionId"]?.string
        func cancelled() -> JSONValue {
            if let cancelID {
                return ["outcome": ["outcome": "selected", "optionId": .string(cancelID)]]
            }
            return ["outcome": ["outcome": "cancelled"]]
        }
        if decision.kind == .cancel { return ["outcome": ["outcome": "cancelled"]] }
        if decision.kind == .decline || decision.kind == .declineForSession { return cancelled() }

        let chosen = decision.answers.first?.values.first ?? decision.optionID ?? decision.feedback
        if let chosen, !chosen.isEmpty {
            for option in options where option["optionId"]?.string != cancelID {
                if option["optionId"]?.string == chosen || choiceLabel(for: option) == chosen,
                   let id = option["optionId"]?.string {
                    return ["outcome": ["outcome": "selected", "optionId": .string(id)]]
                }
            }
        }
        return cancelled()
    }

    /// Single source of truth for the label shown in the question card so the
    /// answer maps back to the exact optionId (trim and length cap included).
    private static func choiceLabel(for option: JSONValue) -> String? {
        guard let id = option["optionId"]?.string, !id.isEmpty else { return nil }
        let name = option["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = name.isEmpty ? String(id.suffix(min(id.count, 60))) : name
        return label.count > 240 ? String(label.prefix(237)) + "..." : label
    }
}
