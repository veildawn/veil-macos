import Foundation
import VeilProtocol

/// A draft from an explicitly chosen file. Never project hooks, arbitrary
/// environment variables, headers or credentials into an instance.
public struct ProviderConnectionImport: Sendable {
    public let api: String
    public let baseURL: String
    public let bearer: Bool
    public let models: [String]

    public static let byteLimit = 512 * 1024

    public init?(data: Data, requiredAPI: String? = nil) {
        guard data.count <= Self.byteLimit else { return nil }
        let endpoint: String
        let candidates: [String]
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let env = json["env"] as? [String: Any], let url = env["ANTHROPIC_BASE_URL"] as? String {
            api = VPCustomModelProvider.messagesAPI
            endpoint = url
            bearer = env["ANTHROPIC_AUTH_TOKEN"] != nil && env["ANTHROPIC_API_KEY"] == nil
            let names = ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                         "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL"]
            candidates = [json["model"] as? String].compactMap { $0 } + names.compactMap { env[$0] as? String }
        } else {
            guard let text = String(data: data, encoding: .utf8), let profile = Self.codexProfile(text) else { return nil }
            api = "openai-responses"
            endpoint = profile.url
            bearer = false
            candidates = [profile.model].compactMap { $0 }
        }
        guard requiredAPI == nil || requiredAPI == api,
              endpoint.utf8.count <= 2048, !endpoint.contains("\\"),
              let parts = URLComponents(string: endpoint, encodingInvalidCharacters: false),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.scheme == "https" || (parts.scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)),
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil,
              !endpoint.contains("%"), parts.url != nil else { return nil }
        baseURL = endpoint
        var seen = Set<String>()
        models = candidates.filter {
            !$0.isEmpty && $0.utf8.count <= 256 && !$0.contains("$") &&
                !$0.unicodeScalars.contains { $0.properties.isWhitespace || $0.properties.isBidiControl || $0.value < 32 } &&
                seen.insert($0).inserted
        }
    }

    /// Only accept simple quoted assignments from the active Codex provider.
    /// Decline ambiguous/multiline TOML instead of guessing a destination.
    private static func codexProfile(_ text: String) -> (url: String, model: String?)? {
        guard !text.contains("\"\"\""), !text.contains("'''") else { return nil }
        var section = ""
        var values: [String: [String: String]] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.isEmpty { continue }
            if line.hasPrefix("[") {
                guard let end = line.firstIndex(of: "]") else { return nil }
                section = String(line[line.index(after: line.startIndex)..<end]).trimmingCharacters(in: .whitespaces)
                guard !section.isEmpty else { return nil }
                continue
            }
            guard let split = line.firstIndex(of: "=") else { continue }
            let name = line[..<split].trimmingCharacters(in: .whitespaces)
            let wanted = section.isEmpty ? ["model_provider", "model", "openai_base_url"] : ["base_url", "wire_api"]
            guard wanted.contains(name) else { continue }
            let value = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
            guard let quote = value.first, quote == "\"" || quote == "'",
                  let end = value.dropFirst().firstIndex(of: quote), values[section]?[name] == nil else { return nil }
            let rest = value[value.index(after: end)...].trimmingCharacters(in: .whitespaces)
            guard rest.isEmpty || rest.hasPrefix("#") else { return nil }
            values[section, default: [:]][name] = String(value.dropFirst().prefix { $0 != quote })
        }
        let root = values[""] ?? [:]
        if let name = root["model_provider"], name != "openai" {
            guard let provider = values["model_providers." + name],
                  provider["wire_api", default: "responses"] == "responses",
                  let url = provider["base_url"] else { return nil }
            return (url, root["model"])
        }
        guard let url = root["openai_base_url"] else { return nil }
        return (url, root["model"])
    }
}
