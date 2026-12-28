import Foundation
import VeilEngine
import VeilProtocol

/// The public template catalog is independent of ZCode installation and login.
/// Only a user-initiated catalog preview reads it. Neither GET takes a provider key.
package struct ProviderTemplateCatalog: Sendable {
    package private(set) var modelIDs: [String] = []
    package private(set) var modelAPIs: [String: [String]] = [:]

    // Request the schema used by ZCode Desktop 4.2.1. The catalog revision and
    // download URL are resolved anew on every preview.
    #if arch(arm64)
    private static let platform = "darwin-aarch64"
    #else
    private static let platform = "darwin-x86_64"
    #endif
    static let configURL = URL(string: "https://zcode.z.ai/api/v1/client/configs?app_version=4.2.1&platform=" + platform)!

    private static var unavailable: DomainError {
        DomainError(VPErrorCode.providerModelUnavailable, ["reason": "preset_catalog"])
    }

    package static func load(templates: [String], fetch: UsageHTTPFetch? = nil) async throws -> Self {
        let config = try await read(configURL, fetch: fetch)
        guard config["code"] == 0, let address = config["data"]?["configs"]?["builtin_provider_config_json"]?.string,
              address.wholeMatch(of: #/https://cdn-zcode\.z\.ai/zcode/assets/zcode-builtin-production-[a-zA-Z0-9._-]+\.json/#) != nil,
              let url = URL(string: address) else { throw unavailable }
        let release = try await read(url, fetch: fetch)
        return try parse(release, templates: templates)
    }

    private static func read(_ url: URL, fetch: UsageHTTPFetch?) async throws -> JSONValue {
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let response: (statusCode: Int, data: Data)
            if let fetch { response = try await fetch(request) }
            else { response = try await ProviderCatalogHTTP.fetch(request, skipVerification: false) }
            try Task.checkCancellation()
            guard response.statusCode == 200, response.data.count <= ProviderCatalogHTTP.maxBytes else { throw unavailable }
            return try JSONValue.parse(response.data)
        } catch {
            try Task.checkCancellation()
            throw unavailable
        }
    }

    static func parse(_ release: JSONValue, templates: [String]) throws -> Self {
        guard release["schemaVersion"] == 1, let revision = release["revision"]?.int, revision > 0,
              let config = release["config"],
              let entries = config["providerConfigRules"]?["templateRules"]?.array,
              let rules = config["modelConfigRules"]?["templateModelRules"]?.array else { throw unavailable }

        var result = Self()
        var seen = Set<String>()
        for template in templates {
            let matches = entries.filter { $0["templateId"]?.string == template }
            guard matches.count == 1, let entry = matches.first?["config"],
                  let ids = entry["builtinModelIds"]?.array else { throw unavailable }

            // A template's default adapter does not constrain Veil's other routes.
            // Only products with separate protocol catalogs declare per-model APIs.
            let api: String?
            if templates.count == 1 { api = nil }
            else {
                switch entry["api"]?["type"]?.string {
                case "openai-chat-completions": api = VPCustomModelProvider.completionsAPI
                case "openai-responses": api = VPCustomModelProvider.responsesAPI
                case "anthropic-messages": api = VPCustomModelProvider.messagesAPI
                default: throw unavailable
                }
            }

            let disabled = Set(rules.compactMap { rule -> String? in
                guard rule["templateId"]?.string == template, rule["config"]?["enabled"] == false else { return nil }
                return rule["modelId"]?.string
            })
            for value in ids {
                guard let id = value.string, ModelProviderBinding.validModelID(id),
                      !id.hasPrefix("-"), id != "default" else { throw unavailable }
                guard !disabled.contains(id) else { continue }
                if seen.insert(id).inserted { result.modelIDs.append(id) }
                if let api, result.modelAPIs[id]?.contains(api) != true {
                    result.modelAPIs[id, default: []].append(api)
                }
            }
        }
        guard (1...4096).contains(result.modelIDs.count) else { throw unavailable }
        return result
    }
}
