import Foundation
import VeilProtocol

/// An explicit override, even an empty one, takes precedence over the preset.
public struct ModelCapabilities: Identifiable {
    public let id: String
    let saved: VPCustomModelSettings?
    public let preset: VPCustomModelPreset?

    public var effective: VPCustomModelSettings? { saved ?? preset?.settings }
    public var isCustomized: Bool { saved != nil }

    public init(id: String, custom: VPCustomModelProvider) {
        self.init(id: id, saved: custom.models.first { $0.id == id },
                  preset: custom.presets.first { $0.settings.id == id })
    }

    init(id: String, saved: VPCustomModelSettings?, preset: VPCustomModelPreset?) {
        self.id = id
        self.saved = saved
        self.preset = preset
    }
}

/// The same edit can be staged in a catalog or sent directly to the host.
public struct ModelSettingsDraft {
    public struct Level: Identifiable {
        public let id: String
        public var name: String
        public var value: String
    }

    public struct Change {
        let id: String
        let settings: VPCustomModelSettings?

        public func configuration(for custom: VPCustomModelProvider) -> VPCustomModelProvider {
            .with {
                if custom.supportsModelSettingsTarget {
                    $0.modelSettingsTarget = id
                } else {
                    // Legacy hosts replace the entire override list.
                    $0.models = custom.models.filter { $0.id != id }
                }
                if let settings { $0.models.append(settings) }
            }
        }
    }

    public enum Issue { case invalidLevels, invalidSettings }

    public struct Review {
        public let issue: Issue?
        public let canRestore: Bool
        public let change: Change?
    }

    public let model: ModelCapabilities
    public var thinking: Bool
    public var image: Bool
    public var context: String
    public var maxOutput: String
    public var levels: [Level]

    public init(_ model: ModelCapabilities) {
        self.init(model, settings: model.effective ?? .init())
    }

    private init(_ model: ModelCapabilities, settings: VPCustomModelSettings) {
        self.model = model
        image = settings.imageInput
        context = settings.contextWindow > 0 ? String(settings.contextWindow) : ""
        maxOutput = settings.maxOutputTokens > 0 ? String(settings.maxOutputTokens) : ""
        thinking = !settings.efforts.isEmpty
        let ids = thinking ? settings.efforts : ["off", "low", "medium", "high"]
        levels = VPCustomModelSettings.agentLevels.filter(ids.contains).map {
            Level(id: $0, name: settings.effortNames[$0] ?? "", value: settings.effortValues[$0] ?? "")
        }
    }

    public mutating func restore() {
        guard let preset = model.preset else { return }
        self = Self(model, settings: preset.settings)
    }

    public var availableLevels: [String] {
        VPCustomModelSettings.agentLevels.filter { id in !levels.contains { $0.id == id } }
    }

    public mutating func addLevel(_ id: String) {
        guard availableLevels.contains(id) else { return }
        let order = VPCustomModelSettings.agentLevels
        let index = order.prefix { $0 != id }.filter { key in levels.contains { $0.id == key } }.count
        levels.insert(Level(id: id, name: "", value: ""), at: index)
    }

    public var review: Review {
        func invalid(_ issue: Issue) -> Review {
            Review(issue: issue, canRestore: model.preset != nil, change: nil)
        }
        var settings = VPCustomModelSettings()
        settings.id = model.id
        settings.imageInput = image
        if thinking {
            var labels = Set<String>()
            for level in levels {
                let name = level.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = name.isEmpty ? VeilLabels.effort(level.id) : name
                let value = level.value.trimmingCharacters(in: .whitespaces)
                guard VPCustomModelSettings.validEffortName(label),
                      labels.insert(label.lowercased()).inserted,
                      value.isEmpty || VPCustomModelSettings.validEffortValue(value) else {
                    return invalid(.invalidLevels)
                }
                settings.efforts.append(level.id)
                if !name.isEmpty { settings.effortNames[level.id] = name }
                // An explicit "off" sends a value. A blank one omits the parameter.
                if !value.isEmpty, level.id == "off" || value != level.id {
                    settings.effortValues[level.id] = value
                }
            }
            guard settings.efforts.contains(where: { $0 != "off" }) else { return invalid(.invalidSettings) }
        }
        guard let window = Self.tokens(context), let output = Self.tokens(maxOutput),
              window == 0 || output <= window else { return invalid(.invalidSettings) }
        settings.contextWindow = window
        settings.maxOutputTokens = output

        let defaults = model.preset?.settings ?? VPCustomModelSettings.with { $0.id = model.id }
        let override = settings == defaults ? nil : settings
        let change = override == model.saved ? nil : Change(id: model.id, settings: override)
        return Review(issue: nil, canRestore: model.preset != nil && override != nil, change: change)
    }

    /// Zero is the protocol's unspecified count. Only an empty field maps to zero.
    private static func tokens(_ text: String) -> Int64? {
        var digits = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !digits.isEmpty else { return 0 }
        digits = digits.replacingOccurrences(of: ",", with: "")
        var scale: Int64 = 1
        if digits.hasSuffix("k") { scale = 1000; digits.removeLast() }
        else if digits.hasSuffix("m") { scale = 1_000_000; digits.removeLast() }
        guard let number = Int64(digits), number > 0, number <= 100_000_000 / scale else { return nil }
        return number * scale
    }
}
