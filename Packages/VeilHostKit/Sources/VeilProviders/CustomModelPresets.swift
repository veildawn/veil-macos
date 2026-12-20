import Foundation
import VeilEngine

/// Local defaults for OpenAI-compatible endpoints. Keep variants separate:
/// a new Flash release should never pick up the limits of a Pro model.
public struct CustomModelPreset: Sendable {
    public let source: String
    public let settings: CustomModelSettings

    private struct Version: Comparable {
        let major: Int
        let minor: Int
        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
        }
    }

    private static func normalized(_ raw: String) -> String {
        var id = String(raw.lowercased().split(separator: "/").last ?? "")
            .replacingOccurrences(of: "_", with: "-")
        id = id.replacing(/(:free|:online|:thinking|:nitro|:extended)$/, with: "")
        id = id.replacing(/(@|-)(20[0-9]{2}-?[0-9]{2}-?[0-9]{2}|[0-9]{4})$/, with: "")
        id = id.replacing(/(-latest|-preview|-highspeed|-thinking|-exp)+$/, with: "")
        if let m = id.wholeMatch(of: /claude-([0-9])(?:-([0-9]))?-(sonnet|haiku|opus)/) {
            id = "claude-\(m.3)-\(m.1)" + (m.2.map { ".\($0)" } ?? "")
        }
        return id
    }

    private static func series(_ id: String) -> (String, Version)? {
        guard let m = id.wholeMatch(of: /([a-z-]+)([0-9]{1,2})(?:[.-]([0-9]{1,2}))?([a-z-]*)/),
              let major = Int(m.2) else { return nil }
        return ("\(m.1)#\(m.4)", Version(major: major, minor: m.3.flatMap { Int($0) } ?? 0))
    }

    public static func match(_ raw: String) -> Self? {
        let id = normalized(raw)
        let source: String
        if catalog[id] != nil {
            source = id
        } else if let (family, version) = series(id),
                  let older = versions[family]?.first(where: { $0.0 <= version }) {
            source = older.1
        } else {
            return nil
        }
        guard var settings = catalog[source] else { return nil }
        settings.id = raw
        return Self(source: source, settings: settings)
    }

    private static let versions: [String: [(Version, String)]] = {
        var groups: [String: [(Version, String)]] = [:]
        for id in catalog.keys {
            guard let (family, version) = series(id) else { continue }
            groups[family, default: []].append((version, id))
        }
        return groups.mapValues { $0.sorted { $0.0 > $1.0 } }
    }()

    /// Token counts and wire levels follow the vendors' model tables and
    /// Pi's adapter catalog. Leave effort unset on fixed-reasoning models.
    private static let catalog: [String: CustomModelSettings] = {
        var result: [String: CustomModelSettings] = [:]
        let basic = ["low", "medium", "high"]
        let extended = basic + ["xhigh"]
        let full = extended + ["max"]
        let sparse = ["low", "high", "max"]
        func add(_ ids: [String], _ context: Int, _ output: Int, _ vision: Bool, _ levels: [String] = []) {
            for id in ids {
                result[id] = CustomModelSettings(id: id, efforts: levels,
                    effortValues: levels.contains("off") ? ["off": "none"] : [:],
                    imageInput: vision, contextWindow: context, maxOutputTokens: output)
            }
        }

        add(["glm-4.5", "glm-4.5-air"], 131072, 98304, false)
        add(["glm-4.6", "glm-4.7", "glm-4.7-flash", "glm-5", "glm-5-turbo", "glm-5.1"], 202752, 131072, false)
        add(["glm-4.5v"], 65536, 16384, true)
        add(["glm-4.6v", "glm-4.6v-flash"], 131072, 32768, true)
        add(["glm-5.2"], 1000000, 131072, false, ["off", "high", "max"])
        add(["glm-5.3"], 1000000, 131072, false, sparse)
        add(["glm-5.3-flash", "glm-5.4"], 1000000, 131072, true, sparse)

        add(["minimax-m2", "minimax-m2.1", "minimax-m2.5", "minimax-m2.7"], 204800, 131072, false)
        add(["minimax-m3"], 1000000, 524288, true)
        add(["minimax-m3.1-flash"], 1000000, 524288, true, full)
        add(["minimax-m4"], 1000000, 262144, true, full)

        add(["deepseek-chat", "deepseek-v3", "deepseek-v3.2"], 128000, 8192, false)
        add(["deepseek-reasoner", "deepseek-r1"], 128000, 64000, false)
        add(["deepseek-v4-pro"], 1000000, 384000, false, ["high", "max"])
        add(["deepseek-flash", "deepseek-v4-flash", "deepseek-v4.1-flash"], 1000000, 384000, true, sparse)

        add(["gpt-4o", "gpt-4o-mini"], 128000, 16384, true)
        add(["gpt-4.1", "gpt-4.1-mini", "gpt-4.1-nano"], 1047576, 32768, true)
        add(["o1", "o3", "o3-pro", "o4-mini"], 200000, 100000, true, basic)
        add(["o3-mini"], 200000, 100000, false, basic)
        add(["gpt-5", "gpt-5-mini", "gpt-5-nano"], 400000, 128000, true, ["minimal"] + basic)
        add(["gpt-5-pro"], 400000, 128000, true, ["high"])
        add(["gpt-5.1"], 400000, 128000, true, ["off"] + basic)
        add(["gpt-5-codex", "gpt-5.1-codex"], 400000, 128000, true, basic)
        add(["gpt-5.2-codex", "gpt-5.3-codex"], 400000, 128000, true, extended)
        add(["gpt-5.2", "gpt-5.4-mini", "gpt-5.4-nano"], 400000, 128000, true, ["off"] + extended)
        add(["gpt-5.2-pro"], 400000, 128000, true, ["medium", "high", "xhigh"])
        add(["gpt-5.4", "gpt-5.5"], 1050000, 128000, true, ["off"] + extended)
        add(["gpt-5.4-pro", "gpt-5.5-pro"], 1050000, 128000, true, ["medium", "high", "xhigh"])
        add(["gpt-5.6-luna", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-6-luna", "gpt-6-sol", "gpt-6.1-terra"],
            272000, 128000, true, ["off"] + full)
        add(["gpt-6-astra", "gpt-6.1-sol", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.3-astra"], 272000, 128000, true, full)

        add(["grok-3"], 131072, 16384, false)
        add(["grok-3-mini"], 131072, 16384, false, ["low", "high"])
        add(["grok-4"], 256000, 64000, true)
        add(["grok-4-fast", "grok-4-fast-reasoning", "grok-4-fast-non-reasoning"], 2000000, 30000, true)
        add(["grok-4.3"], 1000000, 30000, true, ["off"] + extended)
        add(["grok-4.5", "grok-4.6", "grok-4.7"], 500000, 500000, true, extended)

        add(["gemini-2.5-pro", "gemini-2.5-flash", "gemini-2.5-flash-lite"], 1048576, 65536, true, basic)
        add(["gemini-3-pro"], 1048576, 65536, true, ["low", "high"])
        add(["gemini-3.1-pro", "gemini-pro", "gemini-3.7-flash", "gemini-3.8-flash"], 1048576, 65536, true, basic)
        add(["gemini-3-flash", "gemini-3.1-flash-lite", "gemini-3.5-flash", "gemini-3.5-flash-lite",
             "gemini-3.6-flash", "gemini-flash", "gemini-flash-lite"], 1048576, 65536, true, ["minimal"] + basic)
        add(["gemini-4-argon", "gemini-4-carbon"], 1048576, 32768, true, basic)
        add(["gemini-4-neon", "gemini-4-hydrogen"], 1048576, 65536, true, extended)

        add(["claude-sonnet-3.5", "claude-haiku-3.5"], 200000, 8192, true)
        add(["claude-opus-4", "claude-opus-4.1"], 200000, 32000, true)
        add(["claude-sonnet-3.7", "claude-sonnet-4", "claude-sonnet-4.5", "claude-haiku-4.5"], 200000, 64000, true)
        add(["claude-opus-4.5"], 200000, 64000, true, basic)
        add(["claude-opus-4.6", "claude-sonnet-4.6"], 1000000, 128000, true, basic + ["max"])
        add(["claude-opus-4.7", "claude-opus-4.8", "claude-opus-5", "claude-sonnet-5", "claude-opus-5.5",
             "claude-sonnet-5.5", "claude-haiku-5.5", "claude-fable-5", "claude-fable-5.1", "claude-fable-5.2"],
            1000000, 128000, true, full)
        add(["kimi-k2.5", "kimi-k2.6", "kimi-k2.7-code"], 262144, 262144, true)
        add(["kimi-k3", "kimi-k3.1-pro"], 1048576, 1048576, true, sparse)
        return result
    }()
}
