import Foundation
import VeilEngine
import VeilProtocol

/// Source compatibility for clients of the original Pi-only catalog.
public typealias PiCustomProvider = ModelProviderBinding

/// Shared public configuration. The legacy environment variable names stay
/// stable so existing instance keys and isolated launch environments work.
public struct ModelProviderBinding: Codable, Sendable, Equatable {
    public let id: String
    public let config: CustomModelProvider
    public let modelIDs: [String]
    public let usesKey: Bool

    /// The same endpoint, key and model list with other declared capabilities.
    public func declaring(_ models: [CustomModelSettings]) throws -> Self {
        var config = config
        config.models = try Self.validated(models)
        return Self(id: id, config: config, modelIDs: modelIDs, usesKey: usesKey)
    }

    public var displayName: String { VPCustomModelProvider.resolvedDisplayName(config.displayName, id: id) }
    public var variable: String { "VEIL_PI_" + id.uppercased().replacingOccurrences(of: "-", with: "_") + "_API_KEY" }
    public var option: ModelProviderOption {
        var result = ModelProviderOption(id: id, displayName: displayName, apiKeyEnvVar: usesKey ? variable : nil)
        result.custom = config
        return result
    }

    // Protect every driver's built-ins against a custom endpoint inheriting
    // an unrelated subscription or environment key.
    private static let reservedIDs = Set(DriverRegistry.builtInDrivers().flatMap {
        $0.declaredCapabilities.modelProviders.map(\.id)
    })

    public static func validated(id: String, config: CustomModelProvider) throws -> CustomModelProvider {
        guard id.wholeMatch(of: /veil-[a-z0-9][a-z0-9-]{0,39}/) != nil,
              !reservedIDs.contains(id) else {
            throw invalid("model_provider")
        }
        let messages = config.api == VPCustomModelProvider.messagesAPI
        guard messages || ["openai-completions", "openai-responses"].contains(config.api),
              !messages || !config.skipCertificateVerification else { throw invalid("api") }
        let rawName = config.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName: String?
        if let rawName, !rawName.isEmpty {
            guard VPCustomModelProvider.validDisplayName(rawName) else { throw invalid("display_name") }
            displayName = rawName
        } else {
            displayName = nil
        }
        let endpoint = try normalized(config.baseURL, messages: messages)
        var result = CustomModelProvider(baseURL: endpoint.absoluteString, api: config.api,
                                         manualModelIDs: try validatedModelIDs(config.manualModelIDs),
                                         models: try validated(config.models),
                                         skipCertificateVerification: endpoint.scheme == "https" && config.skipCertificateVerification,
                                         displayName: displayName, anthropicBearer: messages && config.anthropicBearer)
        let reviewed = Set(result.manualModelIDs)
        let allowed = VPCustomModelProvider.providerAPIs
        guard config.modelAPIs.allSatisfy({ id, apis in
            reviewed.contains(id) && apis.count <= allowed.count && apis.allSatisfy(allowed.contains)
        }), config.modelAPIOverrides.allSatisfy({ reviewed.contains($0.key) && allowed.contains($0.value) }) else {
            throw invalid("api")
        }
        result.modelAPIs = config.modelAPIs.mapValues { apis in allowed.filter(apis.contains) }
        result.modelAPIOverrides = config.modelAPIOverrides
        if config.explicitEndpoints {
            result.explicitEndpoints = true
            result.alternateRoutes = config.alternateRoutes
        }
        return result
    }

    public static func validatedModelIDs(_ ids: [String]) throws -> [String] {
        // A reviewed selection can include the entire discovered catalog.
        guard ids.count <= 4096, ids.allSatisfy(validModelID) else { throw invalid("manual_models") }
        return unique(ids)
    }

    /// Keep empty declarations only when they explicitly disable a preset.
    public static func validated(_ models: [CustomModelSettings]) throws -> [CustomModelSettings] {
        let levels = CustomModelSettings.levels
        let tokens = 1...100_000_000
        guard models.count <= 512, Set(models.map(\.id)).count == models.count else { throw invalid("model_settings") }
        return try models.compactMap { model in
            let offered = Set(model.efforts)
            let names = model.effortNames ?? [:]
            guard validModelID(model.id), offered.count == model.efforts.count, offered.isSubset(of: levels),
                  offered.isEmpty || offered != ["off"],
                  names.allSatisfy({ offered.contains($0.key) && VPCustomModelSettings.validEffortName($0.value) }),
                  Set(names.values.map { $0.lowercased() }).count == names.count,
                  model.effortValues.allSatisfy({ offered.contains($0.key) && VPCustomModelSettings.validEffortValue($0.value) }),
                  model.contextWindow.map(tokens.contains) ?? true,
                  model.maxOutputTokens.map(tokens.contains) ?? true,
                  model.maxOutputTokens ?? 0 <= model.contextWindow ?? .max else {
                throw invalid("model_settings")
            }
            var result = model
            result.efforts = levels.filter(offered.contains)
            // An omitted "off" suppresses the parameter. An explicit "off" is a wire value.
            result.effortValues = model.effortValues.filter { $0.key == "off" || $0.key != $0.value }
            // A blank override disables a matching preset. An absent override follows it.
            return result.isDefault && CustomModelPreset.match(result.id) == nil ? nil : result
        }
    }

    package static func normalized(_ input: String, messages: Bool = false, automatic: Bool = false) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 2048, !text.contains("\\"),
              var parts = URLComponents(string: text, encodingInvalidCharacters: false),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedHost?.contains("%") == false,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              !parts.percentEncodedPath.contains("%"),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw invalid("base_url")
        }
        parts.scheme = scheme
        parts.host = host
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        if parts.path.hasSuffix("/models") { parts.path.removeLast("/models".count) }
        if automatic {
            for suffix in ["/chat/completions", "/responses", "/messages"] where parts.path.hasSuffix(suffix) {
                parts.path.removeLast(suffix.count)
                break
            }
        }
        if messages {
            if parts.path.hasSuffix("/v1/messages") { parts.path.removeLast("/messages".count) }
            if !parts.path.hasSuffix("/v1") { parts.path += "/v1" }
        } else if parts.path.isEmpty { parts.path = "/v1" }
        guard let url = parts.url, url.host?.lowercased() == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { throw invalid("base_url") }
        return url
    }

    package static func loopback(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
    }

    static func validModelID(_ value: String) -> Bool {
        !value.isEmpty && value != "unknown" && value.utf8.count <= 256 &&
            value.unicodeScalars.allSatisfy { !$0.properties.isWhitespace && !$0.properties.isBidiControl &&
                !CharacterSet.controlCharacters.contains($0) }
    }

    static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    static func invalid(_ field: String) -> DomainError {
        DomainError(VPErrorCode.invalidArgument, ["field": field])
    }

    public static func prepare(id: String, config: CustomModelProvider, key: String, manualOnly: Bool, driver: String? = nil) async throws -> Self {
        try await prepare(id: id, config: config, key: key, manualOnly: manualOnly, driver: driver, fetch: nil)
    }

    static func prepare(id: String, config: CustomModelProvider, key: String, manualOnly: Bool, driver: String? = nil,
                        fetch: UsageHTTPFetch?) async throws -> Self {
        var config = try validated(id: id, config: config)
        config.manualOnly = manualOnly
        let endpoint = try normalized(config.baseURL)
        guard key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }),
              !key.isEmpty || loopback(endpoint.host ?? "") else { throw invalid("api_key") }
        var ids = config.manualModelIDs
        if !manualOnly {
            var catalogURL = endpoint.appendingPathComponent("models")
            if config.api == VPCustomModelProvider.messagesAPI,
               let path = AnthropicEndpoint.presets.first(where: { $0.baseURL + "/v1" == config.baseURL })?.catalogPath,
               var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) {
                parts.path = path
                if let url = parts.url { catalogURL = url }
            }
            var request = URLRequest(url: catalogURL, timeoutInterval: 12)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if config.api == VPCustomModelProvider.messagesAPI {
                Self.authorizeMessages(&request, key: key, bearer: config.anthropicBearer)
            } else if !key.isEmpty {
                request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            }
            let response: (statusCode: Int, data: Data)
            do {
                if let fetch {
                    response = try await fetch(request)
                } else {
                    response = try await ProviderCatalogHTTP.fetch(request, skipVerification: config.skipCertificateVerification)
                }
            } catch { throw unavailable("network", driver: driver) }
            guard response.statusCode != 401 && response.statusCode != 403 else { throw unavailable("auth", driver: driver) }
            guard response.statusCode == 200, response.data.count <= ProviderCatalogHTTP.maxBytes,
                  let rows = try? JSONValue.parse(response.data)["data"]?.array else { throw unavailable("catalog", driver: driver) }
            // Catalogs can narrow the protocol list, never supply destinations,
            // SDK modules, headers, credentials or model parameters.
            let found = unique(rows.compactMap { row -> String? in
                guard let model = row["id"]?.string, validModelID(model),
                      model != key, key.utf8.count < 8 || !model.contains(key),
                      row["type"]?.string.map({ $0 == "chat" || $0 == "model" }) ?? true else { return nil }
                if let apis = Self.catalogAPIs(row) {
                    let combined = (config.modelAPIs[model] ?? []) + apis
                    config.modelAPIs[model] = VPCustomModelProvider.providerAPIs.filter(combined.contains)
                }
                return model
            })
            guard !found.isEmpty else { throw unavailable("empty", driver: driver) }
            ids = unique(ids + found)
        }
        if config.api == VPCustomModelProvider.messagesAPI {
            guard !ids.contains(where: { $0 == "default" || $0.hasPrefix("-") }) else { throw invalid("manual_models") }
        }
        guard !ids.isEmpty else { throw invalid("manual_models") }
        guard ids.count <= 4096 else { throw unavailable("catalog", driver: driver) }
        return Self(id: id, config: config, modelIDs: ids, usesKey: !key.isEmpty)
    }

    /// OpenCode Zen and Go expose a models.dev protocol map. A model may
    /// advertise several protocols, and the same ID can differ between plans.
    private static func catalogAPIs(_ row: JSONValue) -> [String]? {
        guard let api = row["api"]?.object, api.values.contains(where: { $0.object != nil }) else { return nil }
        return api.compactMap { key, value in
            guard value.object != nil else { return nil }
            switch key {
            case "chat-completions": return VPCustomModelProvider.completionsAPI
            case "responses": return VPCustomModelProvider.responsesAPI
            case "messages": return VPCustomModelProvider.messagesAPI
            default: return nil
            }
        }
    }

    private static func authorizeMessages(_ request: inout URLRequest, key: String, bearer: Bool) {
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        guard !key.isEmpty else { return }
        if bearer { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        else { request.setValue(key, forHTTPHeaderField: "x-api-key") }
    }

    private static let maxVerificationDetailCharacters = 180

    private enum ProbeFailure: Error {
        case fatal(DomainError)
        case retryable(DomainError)
        var error: DomainError {
            switch self {
            case .fatal(let error), .retryable(let error): error
            }
        }
    }

    private enum MessagesStreamResult {
        case valid
        case rateLimited(String?)
        case incompatible(String?)
    }

    /// A public catalog or a manually supplied model ID cannot authenticate a key.
    /// Send only a fixed prompt, never a conversation, to the exact inference route.
    /// Try up to `maxProbeModels` compatible models on model-level or 429 failures.
    package func verifyConnection(key: String, driver: String? = nil, probeLocal: Bool = false, fetch: UsageHTTPFetch? = nil) async throws {
        guard !usesKey || !key.isEmpty else { throw Self.invalid("api_key") }
        let messages = config.api == VPCustomModelProvider.messagesAPI
        let base = try Self.normalized(config.baseURL, messages: messages)
        guard usesKey || Self.loopback(base.host ?? "") else { throw Self.invalid("api_key") }
        let models = probeModels(for: config.api)
        guard !models.isEmpty else { throw Self.invalid("api") }
        if !usesKey && !probeLocal && config.api == "openai-completions" { return }
        var retryableErrors: [DomainError] = []
        for model in models {
            try Task.checkCancellation()
            do {
                try await verifyModel(model, base: base, key: key, driver: driver, fetch: fetch)
                return
            } catch ProbeFailure.fatal(let error) {
                throw error
            } catch ProbeFailure.retryable(let error) {
                retryableErrors.append(error)
            }
        }
        var chosen = retryableErrors.first { $0.args["reason"] == "verification_limit" } ?? retryableErrors[0]
        if retryableErrors.count > 1 { chosen.args["attempted"] = String(retryableErrors.count) }
        throw chosen
    }

    private func verifyModel(_ model: String, base: URL, key: String, driver: String?, fetch: UsageHTTPFetch?) async throws {
        let messages = config.api == VPCustomModelProvider.messagesAPI
        let path: String
        let body: JSONValue
        switch config.api {
        case VPCustomModelProvider.messagesAPI:
            guard !config.skipCertificateVerification else { throw ProbeFailure.fatal(Self.invalid("api")) }
            path = "messages"
            body = ["model": .string(model), "messages": [["role": "user", "content": "Hi"]],
                    "max_tokens": 1, "stream": true]
        case "openai-completions":
            path = "chat/completions"
            let limit = base.host == "api.openai.com" ? "max_completion_tokens" : "max_tokens"
            body = .object(["model": .string(model), "messages": [["role": "user", "content": "Hi"]],
                            limit: 1, "stream": false])
        case "openai-responses":
            path = "responses"
            body = ["model": .string(model), "input": "Hi", "max_output_tokens": 16, "store": false, "stream": false]
        default: throw ProbeFailure.fatal(Self.invalid("api"))
        }
        var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(messages ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        if messages {
            Self.authorizeMessages(&request, key: usesKey ? key : "local", bearer: config.anthropicBearer)
        } else if usesKey {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try body.serialized()
        let data = try await Self.verificationResponse(request, driver: driver, model: model, key: key,
                                                       skipTLS: config.skipCertificateVerification, fetch: fetch)
        if messages {
            switch Self.inspectMessagesStream(data, key: key) {
            case .valid: return
            case .rateLimited(let detail):
                throw ProbeFailure.retryable(Self.unavailable("verification_limit", driver: driver, model: model, detail: detail))
            case .incompatible(let detail):
                throw ProbeFailure.fatal(Self.unavailable("anthropic_messages", driver: driver, model: model, detail: detail))
            }
        }
        guard let json = try? JSONValue.parse(data) else {
            throw ProbeFailure.fatal(Self.unavailable("verification_failed", driver: driver, model: model))
        }
        if json["error"] != nil && json["error"] != .null {
            throw ProbeFailure.retryable(Self.unavailable("verification_failed", driver: driver, model: model,
                                                          detail: Self.verificationErrorDetail(json, key: key)))
        }
        let incompatible = ProbeFailure.fatal(Self.unavailable("verification_failed", driver: driver, model: model))
        if config.api == "openai-completions" {
            guard let choice = json["choices"]?.array?.first, choice["message"]?["role"]?.string == "assistant",
                  ["stop", "length"].contains(choice["finish_reason"]?.string ?? "") else { throw incompatible }
        } else {
            guard json["object"]?.string == "response", json["output"]?.array != nil,
                  json["status"]?.string == "completed" ||
                    (json["status"]?.string == "incomplete" &&
                     json["incomplete_details"]?["reason"]?.string == "max_output_tokens") else { throw incompatible }
        }
    }

    static func verificationData(_ request: URLRequest, driver: String?, model: String? = nil, key: String = "",
                                 skipTLS: Bool = false, fetch: UsageHTTPFetch?) async throws -> Data {
        do {
            return try await verificationResponse(request, driver: driver, model: model, key: key, skipTLS: skipTLS, fetch: fetch)
        } catch let failure as ProbeFailure {
            throw failure.error
        }
    }

    private static func verificationResponse(_ request: URLRequest, driver: String?, model: String?, key: String,
                                             skipTLS: Bool = false, fetch: UsageHTTPFetch?) async throws -> Data {
        let response: (statusCode: Int, data: Data)
        do {
            if let fetch { response = try await fetch(request) }
            else { response = try await ProviderCatalogHTTP.fetch(request, skipVerification: skipTLS) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProbeFailure.fatal(unavailable("verification_network", driver: driver, model: model))
        }
        try Task.checkCancellation()
        switch response.statusCode {
        case 401, 403:
            throw ProbeFailure.fatal(unavailable("auth", driver: driver))
        case 429:
            throw ProbeFailure.retryable(unavailable("verification_limit", driver: driver, model: model,
                                                     detail: Self.verificationErrorDetail(response.data, key: key)))
        case 200 where response.data.count <= ProviderCatalogHTTP.maxBytes:
            return response.data
        case 400, 422, 500...599:
            throw ProbeFailure.retryable(unavailable("verification_failed", driver: driver, model: model,
                                                     detail: Self.verificationErrorDetail(response.data, key: key)))
        case 404:
            let detail = Self.verificationErrorDetail(response.data, key: key)
            let error = unavailable("verification_failed", driver: driver, model: model, detail: detail)
            throw detail != nil ? ProbeFailure.retryable(error) : ProbeFailure.fatal(error)
        default:
            throw ProbeFailure.fatal(unavailable("verification_failed", driver: driver, model: model,
                                                 detail: Self.verificationErrorDetail(response.data, key: key)))
        }
    }

    static func verificationErrorDetail(_ data: Data, key: String = "") -> String? {
        guard !data.isEmpty, let json = try? JSONValue.parse(data) else { return nil }
        return verificationErrorDetail(json, key: key)
    }

    static func verificationErrorDetail(_ json: JSONValue, key: String = "") -> String? {
        let candidates = [
            json["error"]?["message"]?.string,
            json["error"]?.string,
            json["message"]?.string,
            json["detail"]?["message"]?.string,
            json["detail"]?.string,
            json["msg"]?.string,
        ]
        guard let raw = candidates.compactMap({ $0 }).first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return nil
        }
        let cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.map { scalar in
            (scalar == "\t" || scalar == "\r" || scalar == "\n") ? " " : scalar
        }.filter { $0.value >= 0x20 && $0.value != 0x7F }))
        let collapsed = cleaned.replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        var text = ProcessDiagnostics.redact(collapsed)
        if key.utf8.count >= 4 {
            text = text.replacingOccurrences(of: key, with: "[redacted]")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard text.count > maxVerificationDetailCharacters else { return text }
        return String(text.prefix(maxVerificationDetailCharacters)) + "…"
    }

    private static func inspectMessagesStream(_ data: Data, key: String) -> MessagesStreamResult {
        var started = false
        var sawDataLine = false
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) where line.hasPrefix("data:") {
            sawDataLine = true
            guard let event = try? JSONValue.parse(Data(line.dropFirst(5).utf8)) else { return .incompatible(nil) }
            switch event["type"]?.string {
            case "message_start":
                started = event["message"]?["type"]?.string == "message" && event["message"]?["role"]?.string == "assistant"
            case "message_stop":
                return started ? .valid : .incompatible(nil)
            case "error":
                let detail = Self.verificationErrorDetail(event, key: key)
                if event["error"]?["type"]?.string == "rate_limit_error" {
                    return .rateLimited(detail)
                }
                return .incompatible(detail)
            default: break
            }
        }
        if !sawDataLine, let json = try? JSONValue.parse(data), json["type"]?.string == "error" {
            let detail = Self.verificationErrorDetail(json, key: key)
            if json["error"]?["type"]?.string == "rate_limit_error" {
                return .rateLimited(detail)
            }
            return .incompatible(detail)
        }
        return .incompatible(nil)
    }

    static func unavailable(_ reason: String, driver: String?, model: String? = nil, detail: String? = nil) -> DomainError {
        var args = ["reason": reason]
        args["driver"] = driver
        if let model, !model.isEmpty { args["model"] = model }
        if let detail, !detail.isEmpty { args["detail"] = detail }
        return DomainError(VPErrorCode.providerModelUnavailable, args)
    }

    var settings: [String: CustomModelSettings] {
        var effective = Dictionary(config.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in modelIDs where effective[id] == nil {
            effective[id] = CustomModelPreset.match(id)?.settings
        }
        return effective
    }

    // Internal transport from the isolated host environment builder to the
    // driver. Remove this value before spawning a CLI, including during probes.
    public static let catalogVariable = "VEIL_PI_CUSTOM_CATALOG"

    public static func inject(_ providers: [Self], into env: inout [String: String], driver: String? = nil) throws {
        env[catalogVariable] = nil
        guard !providers.isEmpty else { return }
        guard env["VEIL_AGENT_INSTANCE"] != nil else { throw DomainError(VPErrorCode.isolationFailed) }
        let exclusive = driver.flatMap { DriverRegistry.builtInDescriptors[$0]?.exclusiveProviderAPI } != nil
        let active = try providers.map { provider in
            if exclusive { return provider }
            return try provider.forBinding(nil)
        }
        let data = try JSONEncoder().encode(active)
        guard data.count <= 96 << 10 else { throw unavailable("catalog", driver: driver) }
        env[catalogVariable] = String(decoding: data, as: UTF8.self)
        for provider in providers where !provider.usesKey {
            // Pi needs a nonempty key even for unauthenticated local servers.
            env[provider.variable] = "local"
        }
    }

    static func take(from env: inout [String: String]) throws -> [Self] {
        guard let catalog = env.removeValue(forKey: catalogVariable) else { return [] }
        guard env["VEIL_AGENT_INSTANCE"] != nil,
              let providers = try? JSONDecoder().decode([Self].self, from: Data(catalog.utf8)) else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        return providers
    }
}

enum ProviderCatalogHTTP {
    static let maxBytes = 2 << 20
    static let maxErrorBytes = 16 << 10
    static func fetch(_ request: URLRequest, skipVerification: Bool) async throws -> (Int, Data) {
        guard let url = request.url else { throw URLError(.badURL) }
        let session = skipVerification ? ProviderHTTPS.session(for: url, configuration: UsageHTTP.session.configuration) : UsageHTTP.session
        defer { if skipVerification { session.invalidateAndCancel() } }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var data = Data()
        if http.statusCode != 200 {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= maxErrorBytes { break }
            }
            return (http.statusCode, data)
        }
        guard http.expectedContentLength <= maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
        for try await byte in bytes {
            guard data.count < maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return (http.statusCode, data)
    }
}
