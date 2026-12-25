import Foundation
import VeilEngine
import VeilProtocol

/// Only public configuration is persisted. Credentials enter Pi via an
/// instance-scoped variable; models.json contains only the variable reference.
public struct PiCustomProvider: Codable, Sendable, Equatable {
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

    // A dedicated namespace prevents a custom endpoint from shadowing a Pi
    // built-in and inheriting an unrelated subscription or environment key.
    public static func validated(id: String, config: CustomModelProvider) throws -> CustomModelProvider {
        guard id.wholeMatch(of: /veil-[a-z0-9][a-z0-9-]{0,39}/) != nil,
              !PiProviders.options.contains(where: { $0.id == id }) else {
            throw invalid("model_provider")
        }
        guard ["openai-completions", "openai-responses"].contains(config.api) else { throw invalid("api") }
        let rawName = config.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName: String?
        if let rawName, !rawName.isEmpty {
            guard VPCustomModelProvider.validDisplayName(rawName) else { throw invalid("display_name") }
            displayName = rawName
        } else {
            displayName = nil
        }
        let endpoint = try normalized(config.baseURL)
        return CustomModelProvider(baseURL: endpoint.absoluteString, api: config.api,
                                   manualModelIDs: try validatedModelIDs(config.manualModelIDs),
                                   models: try validated(config.models),
                                   skipCertificateVerification: endpoint.scheme == "https" && config.skipCertificateVerification,
                                   displayName: displayName)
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

    static func normalized(_ input: String) throws -> URL {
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
        if parts.path.isEmpty { parts.path = "/v1" }
        guard let url = parts.url, url.host?.lowercased() == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { throw invalid("base_url") }
        return url
    }

    static func loopback(_ host: String) -> Bool {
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

    public static func prepare(id: String, config: CustomModelProvider, key: String, manualOnly: Bool, driver: String = "pi") async throws -> Self {
        try await prepare(id: id, config: config, key: key, manualOnly: manualOnly, driver: driver, fetch: nil)
    }

    static func prepare(id: String, config: CustomModelProvider, key: String, manualOnly: Bool, driver: String = "pi",
                        fetch: UsageHTTPFetch?) async throws -> Self {
        var config = try validated(id: id, config: config)
        config.manualOnly = manualOnly
        let endpoint = try normalized(config.baseURL)
        guard key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }),
              !key.isEmpty || loopback(endpoint.host ?? "") else { throw invalid("api_key") }
        var ids = config.manualModelIDs
        if !manualOnly {
            var request = URLRequest(url: endpoint.appendingPathComponent("models"), timeoutInterval: 12)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
            let response: (statusCode: Int, data: Data)
            do {
                if let fetch {
                    response = try await fetch(request)
                } else {
                    response = try await PiCatalogHTTP.fetch(request, skipVerification: config.skipCertificateVerification)
                }
            } catch { throw unavailable("network", driver: driver) }
            guard response.statusCode != 401 && response.statusCode != 403 else { throw unavailable("auth", driver: driver) }
            guard response.statusCode == 200, response.data.count <= PiCatalogHTTP.maxBytes,
                  let rows = try? JSONValue.parse(response.data)["data"]?.array else { throw unavailable("catalog", driver: driver) }
            // Never accept API keys, headers, endpoints or capabilities from a catalog.
            let found = unique(rows.compactMap { row -> String? in
                guard let model = row["id"]?.string, validModelID(model),
                      model != key, key.utf8.count < 8 || !model.contains(key),
                      row["type"]?.string.map({ $0 == "chat" || $0 == "model" }) ?? true else { return nil }
                return model
            })
            guard !found.isEmpty else { throw unavailable("empty", driver: driver) }
            ids = unique(ids + found)
        }
        guard !ids.isEmpty else { throw invalid("manual_models") }
        guard ids.count <= 4096 else { throw unavailable("catalog", driver: driver) }
        return Self(id: id, config: config, modelIDs: ids, usesKey: !key.isEmpty)
    }

    static func unavailable(_ reason: String, driver: String) -> DomainError {
        DomainError(VPErrorCode.providerModelUnavailable, ["driver": driver, "reason": reason])
    }

    var settings: [String: CustomModelSettings] {
        var effective = Dictionary(config.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in modelIDs where effective[id] == nil {
            effective[id] = CustomModelPreset.match(id)?.settings
        }
        return effective
    }

    var entry: JSONValue { entry(baseURL: nil) }

    func entry(baseURL: String?) -> JSONValue {
        let settings = settings
        return ["baseUrl": .string(baseURL ?? config.baseURL), "api": .string(config.api), "apiKey": .string("$" + variable),
                "models": .array(modelIDs.map { .object(Self.piModel($0, settings[$0])) })]
    }

    /// Pi offers off through high for any reasoning model and treats xhigh
    /// and max as opt-in, so hide the former with null and name the latter.
    static func piModel(_ id: String, _ settings: CustomModelSettings?) -> [String: JSONValue] {
        var model: [String: JSONValue] = ["id": .string(id)]
        guard let settings else { return model }
        if !settings.efforts.isEmpty {
            var map: [String: JSONValue] = [:]
            for level in CustomModelSettings.levels {
                let optIn = level == "xhigh" || level == "max"
                if !settings.efforts.contains(level) {
                    if !optIn { map[level] = .null }
                } else if let value = settings.effortValues[level] {
                    map[level] = .string(value)
                } else if optIn {
                    map[level] = .string(level)
                }
            }
            model["reasoning"] = true
            if !map.isEmpty { model["thinkingLevelMap"] = .object(map) }
        }
        if settings.imageInput { model["input"] = ["text", "image"] }
        if let window = settings.contextWindow { model["contextWindow"] = .int(Int64(window)) }
        if let tokens = settings.maxOutputTokens { model["maxTokens"] = .int(Int64(tokens)) }
        return model
    }

    /// DSH offers exactly the declared levels. An empty `off` sends no parameter.
    static func dshModel(_ id: String, _ settings: CustomModelSettings?) -> [String: Any] {
        var model: [String: Any] = ["id": id]
        guard let settings else { return model }
        if !settings.efforts.isEmpty {
            model["reasoningEfforts"] = Dictionary(uniqueKeysWithValues: settings.efforts.map { level -> (String, Any) in
                (level, settings.effortValues[level] ?? (level == "off" ? NSNull() as Any : level))
            })
        }
        if settings.imageInput { model["input"] = ["text", "image"] }
        if let window = settings.contextWindow { model["contextWindow"] = window }
        if let tokens = settings.maxOutputTokens { model["maxTokens"] = tokens }
        return model
    }

    // Internal transport from the isolated host environment builder to the
    // driver. Remove this value before spawning Pi, including during probes.
    public static let catalogVariable = "VEIL_PI_CUSTOM_CATALOG"

    public static func inject(_ providers: [Self], into env: inout [String: String], driver: String = "pi") throws {
        env[catalogVariable] = nil
        guard !providers.isEmpty else { return }
        guard env["VEIL_AGENT_INSTANCE"] != nil else { throw DomainError(VPErrorCode.isolationFailed) }
        let data = try JSONEncoder().encode(providers)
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

private enum PiCatalogHTTP {
    static let maxBytes = 2 << 20
    static func fetch(_ request: URLRequest, skipVerification: Bool) async throws -> (Int, Data) {
        guard let url = request.url else { throw URLError(.badURL) }
        let session = skipVerification ? ProviderHTTPS.session(for: url, configuration: UsageHTTP.session.configuration) : UsageHTTP.session
        defer { if skipVerification { session.invalidateAndCancel() } }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { return (http.statusCode, Data()) }
        guard http.expectedContentLength <= maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return (http.statusCode, data)
    }
}
