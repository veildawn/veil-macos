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

    public var variable: String { "VEIL_PI_" + id.uppercased().replacingOccurrences(of: "-", with: "_") + "_API_KEY" }
    var option: ModelProviderOption {
        var result = ModelProviderOption(id: id, displayName: id, apiKeyEnvVar: usesKey ? variable : nil)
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
        let endpoint = try normalized(config.baseURL)
        guard config.manualModelIDs.count <= 512, config.manualModelIDs.allSatisfy(validModelID) else {
            throw invalid("manual_models")
        }
        return CustomModelProvider(baseURL: endpoint.absoluteString, api: config.api, manualModelIDs: unique(config.manualModelIDs))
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
              scheme == "https" || (scheme == "http" && loopback(host)),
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
        try await prepare(id: id, config: config, key: key, manualOnly: manualOnly, driver: driver, fetch: PiCatalogHTTP.fetch)
    }

    static func prepare(id: String, config: CustomModelProvider, key: String, manualOnly: Bool, driver: String = "pi",
                        fetch: UsageHTTPFetch) async throws -> Self {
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
            do { response = try await fetch(request) }
            catch { throw unavailable("network", driver: driver) }
            guard response.statusCode != 401 && response.statusCode != 403 else { throw unavailable("auth", driver: driver) }
            guard response.statusCode == 200, response.data.count <= PiCatalogHTTP.maxBytes,
                  let rows = try? JSONValue.parse(response.data)["data"]?.array else { throw unavailable("catalog", driver: driver) }
            // Never accept API keys, headers, endpoints or capabilities from a catalog.
            let found = unique(rows.compactMap { row -> String? in
                guard let model = row["id"]?.string, validModelID(model),
                      model != key, key.utf8.count < 8 || !model.contains(key),
                      row["type"]?.string.map({ $0 == "chat" }) ?? true else { return nil }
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

    var entry: JSONValue {
        ["baseUrl": .string(config.baseURL), "api": .string(config.api), "apiKey": .string("$" + variable),
         "models": .array(modelIDs.map { ["id": .string($0)] })]
    }

    // Internal transport from the isolated host environment builder to the
    // driver. Remove this value before spawning Pi, including during probes.
    static let catalogVariable = "VEIL_PI_CUSTOM_CATALOG"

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
    static let fetch: UsageHTTPFetch = { request in
        let (bytes, response) = try await UsageHTTP.session.bytes(for: request)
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
