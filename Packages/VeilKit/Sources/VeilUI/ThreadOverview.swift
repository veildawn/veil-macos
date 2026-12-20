import Foundation
import VeilClientRuntime
import VeilProtocol

/// The account can publish several models' limits together. Only show the
/// selected model's windows and the limits shared across this account.
public struct ModelQuota: Sendable {
    public let modelName: String
    public let windows: [VPUsageWindow]

    public init(selection: VPModelSelection, provider: VPProviderInstance?, windows: [VPUsageWindow]) {
        let model = ModelCatalog.model(of: selection, in: provider)
        modelName = model.map(VeilLabels.modelName) ?? selection.model
        let names = [model?.id ?? selection.model, modelName].map(Self.words)
        var scoped: [VPUsageWindow] = []
        var shared: [VPUsageWindow] = []
        for var window in windows where !window.isBonus {
            let scope = window.scope.trimmingCharacters(in: .whitespacesAndNewlines)
            if scope.isEmpty {
                window.scope = ""
                shared.append(window)
                continue
            }
            // Match an exact model ID or display name, or a whole family name
            // ("Sonnet"). A version number alone never identifies a family.
            let words = Self.words(scope)
            guard let first = words.first else { continue }
            let family = words.count == 1 && first.allSatisfy(\.isLetter)
            if names.contains(where: { $0 == words || (family && $0.contains(first)) }) {
                scoped.append(window)
            }
        }
        self.windows = scoped + shared
    }

    public func summary(preferModel: Bool) -> VPUsageWindow? {
        let scoped = windows.filter { !$0.scope.isEmpty }
        let candidates = preferModel && !scoped.isEmpty ? scoped : windows
        return candidates.max { Self.used($0) < Self.used($1) }
    }

    private static func words(_ value: String) -> [Substring] {
        value.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    private static func used(_ window: VPUsageWindow) -> Double {
        window.hasPreciseUsedPercent ? window.preciseUsedPercent : Double(window.usedPercent)
    }
}

/// One app-wide preference. Keep hidden and temporarily unavailable sections
/// in the order so enabling them restores their previous position.
public struct ThreadOverviewLayout: RawRepresentable, Equatable, Sendable {
    public enum Section: String, CaseIterable, Sendable {
        case quota, workspace, tools, overlap, sources
    }

    public enum ButtonContent: String, CaseIterable, Sendable {
        case icon, lowestQuota, modelQuota, modelName, branch
    }

    public static let storageKey = "thread.overview.layout"
    public var button: ButtonContent = .lowestQuota
    public private(set) var order = Section.allCases
    public var hidden: Set<Section> = []

    public init() {}

    public func visible(hasTools: Bool, hasOverlap: Bool) -> [Section] {
        order.filter { !hidden.contains($0) && ($0 != .tools || hasTools) && ($0 != .overlap || hasOverlap) }
    }

    public mutating func move(_ section: Section, by offset: Int) {
        guard let index = order.firstIndex(of: section), order.indices.contains(index + offset) else { return }
        order.remove(at: index)
        order.insert(section, at: index + offset)
    }

    public var rawValue: String {
        [button.rawValue, order.map(\.rawValue).joined(separator: ","),
         order.filter(hidden.contains).map(\.rawValue).joined(separator: ",")].joined(separator: "|")
    }

    public init?(rawValue: String) {
        let fields = rawValue.components(separatedBy: "|")
        guard fields.count == 3 else { return nil }
        button = ButtonContent(rawValue: fields[0]) ?? .lowestQuota
        order = []
        for section in fields[1].components(separatedBy: ",").compactMap(Section.init(rawValue:)) + Section.allCases {
            if !order.contains(section) { order.append(section) }
        }
        hidden = Set(fields[2].components(separatedBy: ",").compactMap(Section.init(rawValue:)))
    }
}
