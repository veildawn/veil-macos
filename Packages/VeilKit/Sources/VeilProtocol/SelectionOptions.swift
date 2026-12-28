import Foundation

/// Keys of `VPModelSelection.options` (model.proto). Values come from the
/// model's published catalog; a missing key keeps the agent's own default.
public enum VPSelectionOption {
    /// One of `VPModelInfo.efforts`.
    public static let effort = "effort"
    /// An id from `VPModelInfo.serviceTiers`, or empty for the standard tier.
    public static let serviceTier = "service_tier"
}

extension VPCustomModelSettings {
    /// Stable agent IDs. Names are for display only and API values can differ from both.
    public static let agentLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

    public static func validEffortName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.unicodeScalars.allSatisfy {
                !$0.properties.isBidiControl && !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
            }
    }

    public static func validEffortValue(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

extension VPModelInfo {
    /// Pi names a model `provider/id`; DSH uses the JSON pair `["provider","id"]`.
    public static func upstreamID(_ model: String, provider: String) -> String? {
        if model.hasPrefix("["), let pair = try? JSONDecoder().decode([String].self, from: Data(model.utf8)) {
            return pair.count == 2 && pair[0] == provider ? pair[1] : nil
        }
        return model.hasPrefix(provider + "/") ? String(model.dropFirst(provider.count + 1)) : nil
    }
}

extension VPCapabilities {
    public var bindingAPI: String? {
        if !exclusiveProviderApi.isEmpty { return exclusiveProviderApi }
        return exclusiveResponsesProvider ? "openai-responses" : nil
    }
}

extension VPCustomModelProvider {
    public static let completionsAPI = "openai-completions"
    public static let responsesAPI = "openai-responses"
    public static let messagesAPI = "anthropic-messages"
    public static let providerAPIs = [completionsAPI, responsesAPI, messagesAPI]
    public var verifiesMultipleAPIs: Bool { api.isEmpty || !apiBaseUrls.isEmpty }

    public var availableAPIs: [String] { supportedApis.isEmpty ? [api] : supportedApis }

    public func apis(for model: String) -> [String]? {
        modelApiOverrides[model].map { [$0] } ?? modelApis[model]?.apis
    }

    public func canLink(to caps: VPCapabilities) -> Bool {
        guard caps.supportsCustomModelProviders else { return false }
        let required = caps.bindingAPI
        if required != nil && skipCertificateVerification { return false }
        let ids = manualOnly ? manualModelIds : manualModelIds + Array(modelApis.keys) + Array(modelApiOverrides.keys)
        return availableAPIs.contains { api in
            guard Self.providerAPIs.contains(api) else { return false }
            if let required, api != required { return false }
            let legacy = required != nil || manualOnly || api == Self.completionsAPI || api == Self.responsesAPI
            if ids.isEmpty { return legacy }
            return ids.contains { apis(for: $0)?.contains(api) ?? legacy }
        }
    }

    public static let idPrefix = "veil-"

    /// Historical custom providers without a saved name use the slug after
    /// `veil-` with its first letter capitalized.
    public static func defaultDisplayName(for id: String) -> String {
        let slug = id.hasPrefix(idPrefix) ? String(id.dropFirst(idPrefix.count)) : id
        guard let first = slug.first else { return id }
        return first.uppercased() + slug.dropFirst()
    }

    public static func validDisplayName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.unicodeScalars.allSatisfy {
                !$0.properties.isBidiControl && !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
            }
    }

    public static func resolvedDisplayName(_ raw: String?, id: String) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? defaultDisplayName(for: id) : trimmed
    }
}

extension VPModelProviderOption {
    /// User-facing name for this provider option, applying the historical slug
    /// fallback for custom providers whose display name is missing.
    public var resolvedDisplayName: String {
        if hasCustom {
            return VPCustomModelProvider.resolvedDisplayName(custom.displayName, id: id)
        }
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? id : trimmed
    }
}
