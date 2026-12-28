import Foundation
import VeilProtocol

/// The same trimmed addresses go to catalog preview and connection verification.
public struct ProviderEndpointDraft {
    public var values: [String: String]

    /// Display inference URLs, not the model catalog or the base used for discovery.
    /// Keep a row per protocol even when several share a base.
    public static func presetURLs(slug: String, baseURL: String) -> [String: String] {
        let plan = CodingPlanPreset.all.first { $0.slug == slug }
        let messages = AnthropicEndpoint.presets.first { $0.slug == slug }
        var urls: [String: String] = [:]
        if messages == nil || messages?.completions != nil {
            let chat = plan?.completions ?? messages?.completions ?? baseURL
            urls[VPCustomModelProvider.completionsAPI] = chat + "/chat/completions"
            if let responses = plan == nil ? chat : plan?.responses {
                urls[VPCustomModelProvider.responsesAPI] = responses + "/responses"
            }
        }
        if let messages {
            urls[VPCustomModelProvider.messagesAPI] = messages.baseURL + "/v1/messages"
        }
        return urls
    }

    public init(custom: VPCustomModelProvider) {
        values = custom.apiBaseUrls
        if values.isEmpty, !custom.baseURL.isEmpty {
            let api = custom.api.isEmpty ? VPCustomModelProvider.completionsAPI : custom.api
            values[api] = custom.baseURL
        }
    }

    public var addresses: [String: String] {
        values.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
    }

    public var invalidAPI: String? {
        let urls = addresses
        return VPCustomModelProvider.providerAPIs.first { api in
            guard let text = urls[api] else { return false }
            guard let parts = URLComponents(string: text, encodingInvalidCharacters: false),
                  let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  let host = parts.host, !host.isEmpty else { return true }
            return false
        }
    }

    public var usesHTTP: Bool { addresses.values.contains { $0.lowercased().hasPrefix("http://") } }
}

/// The reviewed catalog lives only in the sheet until the user saves.
/// Keep overrides separate from presets so untouched models follow future updates.
public struct ProviderCatalogDraft {
    public private(set) var ids: [String] = []
    public private(set) var modelAPIs: [String: VPModelAPIs]
    public private(set) var apiOverrides: [String: String]
    public var availableAPIs = VPCustomModelProvider.providerAPIs
    private var presets: [String: VPCustomModelPreset] = [:]
    private var overrides: [String: VPCustomModelSettings] = [:]
    private var manual: [String]
    private var excluded: Set<String> = []
    private let original: [String: VPCustomModelSettings]

    public init(custom: VPCustomModelProvider, savedIDs: [String]) {
        modelAPIs = custom.modelApis
        apiOverrides = custom.modelApiOverrides
        original = Dictionary(custom.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        overrides = original
        manual = custom.manualOnly ? [] : custom.manualModelIds
        merge(savedIDs + custom.manualModelIds, presets: custom.presets)
    }

    public var selected: [String] { ids.filter(isSelected) }

    public func apis(for id: String) -> [String]? {
        let declared = apiOverrides[id].map { [$0] } ?? modelAPIs[id]?.apis
        return declared?.filter(availableAPIs.contains)
    }

    public func isSupported(_ id: String) -> Bool { apis(for: id)?.isEmpty != true }

    public mutating func setAPI(_ api: String?, for id: String) {
        apiOverrides[id] = api
    }

    public func isSelected(_ id: String) -> Bool { !excluded.contains(id) && isSupported(id) }

    public mutating func select(_ ids: [String], enabled: Bool) {
        if enabled { excluded.subtract(ids) }
        else { excluded.formUnion(ids) }
    }

    public var presetCount: Int { presets.count }

    public func capabilities(for id: String) -> ModelCapabilities {
        ModelCapabilities(id: id, saved: overrides[id], preset: presets[id])
    }

    public mutating func apply(_ change: ModelSettingsDraft.Change) {
        overrides[change.id] = change.settings
    }

    public mutating func apply(_ result: VPProviderCatalogPreviewResponse, adding: Bool) {
        if adding {
            let existing = Set(manual)
            manual += result.modelIds.filter { !existing.contains($0) }
            excluded.subtract(result.modelIds)
            merge(result.modelIds + ids, presets: result.presets)
        } else {
            modelAPIs = result.modelApis
            merge(result.modelIds + manual, presets: result.presets)
        }
    }

    private mutating func merge(_ models: [String], presets matches: [VPCustomModelPreset]) {
        var seen = Set<String>()
        ids = models.filter { seen.insert($0).inserted }
        presets = presets.filter { seen.contains($0.key) }
        for preset in matches { presets[preset.settings.id] = preset }
    }

    public func configuration(baseURL: String, api: String = "") -> VPCustomModelProvider {
        .with {
            $0.baseURL = baseURL
            $0.api = api
            $0.manualOnly = true
            $0.manualModelIds = selected
            let included = Set($0.manualModelIds)
            $0.modelApis = modelAPIs.filter { included.contains($0.key) }
            $0.modelApiOverrides = apiOverrides.filter { included.contains($0.key) }
            $0.editedModelIds = $0.manualModelIds.filter { original[$0] != overrides[$0] }
            $0.models = $0.editedModelIds.compactMap { overrides[$0] }
        }
    }
}
