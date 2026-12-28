import Foundation
import VeilEngine

/// Only the lookup key is normalized. The ID in agent configuration and
/// requests must always be the exact string discovered at the endpoint.
public struct CustomModelPreset: Sendable {
    public let source: String
    public let settings: CustomModelSettings

    public static func match(_ raw: String) -> Self? {
        guard ModelProviderBinding.validModelID(raw), !raw.hasSuffix("/") else { return nil }
        let path = raw.lowercased().split(separator: "/")
        guard let last = path.last else { return nil }
        let channel = path.count > 1 ? String(path[0]) : ""
        guard var settings = catalog.match(String(last), channel: channel) else { return nil }
        let source = settings.id
        settings.id = raw
        return Self(source: source, settings: settings)
    }

    private static let catalog = Catalog()

    /// Keep literal records (including dated models) alongside their floating
    /// aliases. A provider's explicit floating record wins over its dated pin.
    private struct Catalog {
        var defaults: [String: CustomModelSettings] = [:]
        var channels: [String: [String: CustomModelSettings]] = [:]
        var aliases: [String: String] = [:]
        var versions: [String: [(Version, String)]] = [:]

        init() {
            var order: [String] = []
            registry { provider, ids, context, output, image, levels in
                if channels[provider] == nil { order.append(provider) }
                let facts = Self.settings(context, output, image, levels)
                for raw in ids {
                    guard let bare = raw.split(separator: "/").last else { continue }
                    let id = spelling(String(bare))
                    var row = facts
                    row.id = id
                    channels[provider, default: [:]][id] = row
                    let alias = unpinned(id)
                    if alias != id {
                        aliases[id] = alias
                        row.id = alias
                        if channels[provider]?[alias] == nil {
                            channels[provider, default: [:]][alias] = row
                        }
                    }
                }
            }
            for provider in order {
                defaults.merge(channels[provider, default: [:]]) { first, _ in first }
            }
            for id in defaults.keys {
                guard aliases[id] == nil, let (family, version) = series(id) else { continue }
                versions[family, default: []].append((version, id))
            }
            for family in versions.keys {
                versions[family]?.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }
            }
            defaults.merge(legacy) { registered, _ in registered }
        }

        /// Project the registry's wire values onto Pi and DSH's stable slots.
        /// A sole "none" indicates no selectable reasoning, not an off-only picker.
        static func settings(_ context: Int, _ output: Int?, _ image: Bool, _ levels: [String]) -> CustomModelSettings {
            var model = CustomModelSettings(id: "", imageInput: image, contextWindow: context, maxOutputTokens: output)
            guard levels != ["none"] else { return model }
            for value in levels {
                switch value {
                case "none": model.effortValues["off"] = value
                case "instant":
                    model.effortValues["minimal"] = value
                    model.effortNames = ["minimal": value]
                default: break
                }
            }
            model.efforts = CustomModelSettings.levels.filter { levels.contains($0) || model.effortValues[$0] != nil }
            return model
        }

        func match(_ raw: String, channel: String) -> CustomModelSettings? {
            let scoped = channels[channel]
            func lookup(_ id: String) -> CustomModelSettings? {
                guard var row = scoped?[id] ?? defaults[id] else { return nil }
                // A pin can have different limits. Only show the shorter
                // source name when it describes exactly the same settings.
                if let alias = aliases[id] {
                    row.id = alias
                    if row != (scoped?[alias] ?? defaults[alias]) { row.id = id }
                }
                if row != defaults[row.id] { row.id = channel + "/" + row.id }
                return row
            }
            if let direct = lookup(raw) { return direct }
            let id = spelling(raw)
            if let exact = lookup(id) { return exact }
            var candidate = unpinned(id)
            while !candidate.isEmpty {
                if let exact = lookup(candidate) { return exact }
                if let (family, version) = series(candidate),
                   let older = versions[family]?.first(where: { $0.0 <= version }) {
                    return lookup(older.1)
                }
                // Strip optional gateway decorations only after looking for
                // a real branch, e.g. MiniMax highspeed or Grok fast.
                guard let dash = candidate.lastIndex(of: "-") else { return nil }
                switch candidate[candidate.index(after: dash)...] {
                case "highspeed", "ultraspeed", "fast", "thinking", "tiered", "low", "medium", "high", "xhigh": break
                case "max" where candidate.hasPrefix("claude-"): break
                default: return nil
                }
                candidate = unpinned(String(candidate[..<dash]))
            }
            return nil
        }
    }

    private static func spelling(_ raw: String) -> String {
        var id = raw.contains("_") ? raw.replacingOccurrences(of: "_", with: "-") : raw
        if id.contains(":") {
            id = id.replacing(/(?::(?:free|online|thinking|nitro|extended|batch|exacto|floor|flex|priority|cloud))+$/, with: "")
        }
        if id.contains("anthropic."), let bedrock = id.wholeMatch(of: /(?:(?:global|us-gov|us|eu|au|jp|apac)\.)?anthropic\.(claude-.+)/) {
            id = String(bedrock.1).replacing(/-v[0-9]+(?::[0-9]+)?$/, with: "")
        }
        if id.hasPrefix("person-") { id.removeFirst("person-".count) }
        if id.hasPrefix("qwen-") || id.hasPrefix("kimi-k-") || id.hasPrefix("minimax-m-") {
            id = id.replacing(/^(kimi-k|minimax-m|qwen)-(?=[0-9])/) { String($0.1) }
        }
        if id.hasPrefix("k3") { id = id.replacing(/^k3(?=$|[.-])/, with: "kimi-k3") }
        if id.hasPrefix("deepseek-") { id = id.replacing(/^deepseek-(?=[0-9])/, with: "deepseek-v") }
        // Claude uses both "3-5-sonnet" and "sonnet-4-6". A suffix such
        // as "-32b" is a model size and must never become a minor version.
        if id.hasPrefix("claude-") {
            id = id.replacing(/^claude-([0-9]+(?:[.-][0-9]+)?)-(sonnet|haiku|opus|fable|mythos)(?=-|$)/) {
                "claude-\($0.2)-\($0.1)"
            }
        }
        return id.replacing(/^([a-z-]+[0-9]{1,2})-([0-9]{1,2})(?=-|$)/) { "\($0.1).\($0.2)" }
    }

    private static func unpinned(_ id: String) -> String {
        var base = id
        for suffix in ["-batch", "-free", "-cloud"] where base.hasSuffix(suffix) {
            base.removeLast(suffix.count)
        }
        if base.last?.isNumber == true {
            if base.contains("-preview-") {
                base = base.replacing(/-preview-(?:[0-9]{2}-[0-9]{2,4}|[0-9]{4}-[0-9]{2})$/, with: "")
            }
            base = base.replacing(/(?:-ga)?[-@](?:20[0-9]{2}-?[0-9]{2}-?[0-9]{2}|[0-9]{6}|[0-9]{3,4})$/, with: "")
        }
        for suffix in ["-latest", "-preview", "-exp"] where base.hasSuffix(suffix) {
            base.removeLast(suffix.count)
        }
        return base
    }

    private struct Version: Comparable {
        let major: Int
        let minor: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
        }
    }

    /// Keep both the series and the entire variant. A Pro must never take
    /// its limits from a Flash, nor a 32B checkpoint from a 14B checkpoint.
    private static func series(_ id: String) -> (String, Version)? {
        guard let m = id.wholeMatch(of: /([a-z-]+)([0-9]{1,2})(?:\.([0-9]{1,2}))?([a-z]*(?:-[a-z0-9]+)*)/),
              m.4 != "b", !m.4.hasPrefix("b-"), let major = Int(m.2) else { return nil }
        return ("\(m.1)#\(m.4)", Version(major: major, minor: m.3.flatMap { Int($0) } ?? 0))
    }

    /// Frozen compatibility for 0.2.11 IDs missing from the registry. These
    /// never seed new models and are superseded as soon as a row is published.
    private static let legacy: [String: CustomModelSettings] = {
        var result: [String: CustomModelSettings] = [:]
        func keep(_ ids: [String], _ context: Int, _ output: Int, _ image: Bool, _ levels: [String] = []) {
            for id in ids {
                result[id] = CustomModelSettings(id: id, efforts: levels, imageInput: image,
                    contextWindow: context, maxOutputTokens: output)
            }
        }
        keep(["glm-4.6v", "glm-4.6v-flash"], 131072, 32768, true)
        keep(["o1", "o3", "o3-pro", "o4-mini"], 200000, 100000, true, ["low", "medium", "high"])
        keep(["gpt-5-pro"], 400000, 128000, true, ["high"])
        keep(["grok-3"], 131072, 16384, false)
        keep(["grok-3-mini"], 131072, 16384, false, ["low", "high"])
        keep(["grok-4"], 256000, 64000, true)
        keep(["grok-4-fast", "grok-4-fast-reasoning", "grok-4-fast-non-reasoning"], 2000000, 30000, true)
        keep(["claude-sonnet-3.5", "claude-haiku-3.5"], 200000, 8192, true)
        keep(["claude-opus-4", "claude-opus-4.1"], 200000, 32000, true)
        keep(["claude-sonnet-3.7"], 200000, 64000, true)
        return result
    }()
}
