import VeilEngine
import VeilProtocol

extension ModelProviderBinding {
    var entry: JSONValue { entry(baseURL: nil) }

    /// pi-ai's Anthropic SDK appends /v1/messages. OpenCode and the
    /// verification client append only /messages to the normalized base.
    func piBaseURL(_ relay: String?) -> String {
        let url = relay ?? config.baseURL
        return config.api == VPCustomModelProvider.messagesAPI && url.hasSuffix("/v1") ? String(url.dropLast(3)) : url
    }

    func entry(baseURL: String?) -> JSONValue {
        let settings = settings
        let groups = runtimeGroups
        let primary = groups.first ?? self
        let routes = Dictionary(uniqueKeysWithValues: groups.flatMap { group in
            group.modelIDs.map { ($0, (group.config.api, group.piBaseURL(baseURL))) }
        })
        let models = modelIDs.compactMap { id -> JSONValue? in
            guard let (api, url) = routes[id] else { return nil }
            var row = Self.piModel(id, settings[id])
            if api != primary.config.api {
                row["api"] = .string(api)
                row["baseUrl"] = .string(url)
            }
            return .object(row)
        }
        return ["baseUrl": .string(primary.piBaseURL(baseURL)), "api": .string(primary.config.api),
                "apiKey": .string("$" + variable), "models": .array(models)]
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
}
