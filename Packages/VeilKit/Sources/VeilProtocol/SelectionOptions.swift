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
