import Foundation
import VeilProtocol

/// The same trimmed addresses go to catalog preview and connection verification.
public struct ProviderEndpointDraft {
    public var values: [String: String]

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
    private var presets: [String: VPCustomModelPreset] = [:]
    private var overrides: [String: VPCustomModelSettings] = [:]
    private var manual: [String]
    private var excluded: Set<String> = []
    private let original: [String: VPCustomModelSettings]

    public init(custom: VPCustomModelProvider, savedIDs: [String]) {
        original = Dictionary(custom.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        overrides = original
        manual = custom.manualOnly ? [] : custom.manualModelIds
        merge(savedIDs + custom.manualModelIds, presets: custom.presets)
    }

    public var selected: [String] { ids.filter(isSelected) }

    public func isSelected(_ id: String) -> Bool { !excluded.contains(id) }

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
            $0.editedModelIds = $0.manualModelIds.filter { original[$0] != overrides[$0] }
            $0.models = $0.editedModelIds.compactMap { overrides[$0] }
        }
    }
}
