import Foundation
import VeilEngine
import VeilProtocol

/// Non-secret launch specification passed from `AgentLibrary` to `ClaudeDriver`
/// via an internal environment variable that is stripped before spawning `claude`.
struct ClaudeProxyLaunchSpec: Codable, Sendable, Equatable {
    var baseURL: String
    var settingsPath: String?
    var settingsDigest: String?
    var defaultModel: String?
    var extraModels: [String]
    var missingLocalConfig: Bool

    init(
        baseURL: String = "",
        settingsPath: String? = nil,
        settingsDigest: String? = nil,
        defaultModel: String? = nil,
        extraModels: [String] = [],
        missingLocalConfig: Bool = false
    ) {
        self.baseURL = baseURL
        self.settingsPath = settingsPath
        self.settingsDigest = settingsDigest
        self.defaultModel = defaultModel
        self.extraModels = extraModels
        self.missingLocalConfig = missingLocalConfig
    }
}

/// Discovery, strict allowlist sanitization, isolated settings projection, and
/// launch preparation for running Claude Code without Claude.ai login against
/// Magpie or any custom Anthropic-compatible proxy.
public enum ClaudeProxy {
    static let specEnvKey = "VEIL_CLAUDE_PROXY_SPEC"
    static let projectedSettingsRelativePath = ".claude/veil-proxy-settings.json"
    static let firstPartyHosts: Set<String> = ["api.anthropic.com"]

    /// Tier keys exposed through `Capabilities.customProxy.tierModelKeys` -> Claude env var names.
    static let tierEnvMapping: [(key: String, envVar: String)] = [
        ("sonnet", "ANTHROPIC_DEFAULT_SONNET_MODEL"),
        ("opus", "ANTHROPIC_DEFAULT_OPUS_MODEL"),
        ("haiku", "ANTHROPIC_DEFAULT_HAIKU_MODEL"),
        ("small_fast", "ANTHROPIC_SMALL_FAST_MODEL"),
        ("reasoning", "ANTHROPIC_REASONING_MODEL"),
    ]

    /// Allowlisted non-secret model-behavior environment keys that may be projected
    /// from `~/.claude/settings.json` into the isolated proxy settings file.
    /// Host hooks, statusLine, plugins, permissions, MCP servers and OAuth files are never copied.
    static let allowlistedNonSecretEnvKeys: Set<String> = [
        "ANTHROPIC_MODEL",
        "ANTHROPIC_DEFAULT_SONNET_MODEL",
        "ANTHROPIC_DEFAULT_OPUS_MODEL",
        "ANTHROPIC_DEFAULT_HAIKU_MODEL",
        "ANTHROPIC_SMALL_FAST_MODEL",
        "ANTHROPIC_REASONING_MODEL",
        "CLAUDE_CODE_MODEL_CAPABILITIES",
        "CLAUDE_CODE_AUTO_COMPACT_WINDOW",
        "CLAUDE_CODE_MAX_OUTPUT_TOKENS",
        "CLAUDE_CODE_AUTO_MODE_SERVER",
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC",
        "ENABLE_TOOL_SEARCH",
    ]

    public static let capabilities = CustomProxyCapabilities(
        wireAPIs: [],
        tierModelKeys: tierEnvMapping.map(\.key),
        supportsCustomHeaders: false,
        authStyles: [.bearerToken, .apiKey, .none]
    )

    // MARK: - Local Detection (Read-Only)

    public static func detectLocal(baseEnvironment: [String: String]) -> ResolvedCustomProxy? {
        let home = CustomProxyValidation.realHomeDirectory(from: baseEnvironment)
        let configDir: String
        if let explicit = baseEnvironment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty, explicit.hasPrefix("/") {
            configDir = explicit
        } else {
            configDir = (home as NSString).appendingPathComponent(".claude")
        }
        let settingsPath = (configDir as NSString).appendingPathComponent("settings.json")
        if let data = CustomProxyValidation.readLocalRegularFile(at: settingsPath),
           let root = try? JSONValue.parse(data),
           let parsed = parseLocalSettings(root: root, sourcePath: settingsPath, baseEnvironment: baseEnvironment) {
            return parsed
        }
        // Fallback: non-first-party ANTHROPIC_BASE_URL directly in the user's login shell environment.
        if let rawURL = baseEnvironment["ANTHROPIC_BASE_URL"],
           let normalized = try? CustomProxyValidation.normalizeBaseURL(rawURL),
           !CustomProxyValidation.isFirstPartyBaseURL(normalized, hosts: firstPartyHosts) {
            let (authStyle, secret) = resolveAuth(settingsEnv: [:], baseEnvironment: baseEnvironment)
            let tierModels = extractTierModels(from: baseEnvironment)
            let defaultModel = try? CustomProxyValidation.validateSingleModelID(baseEnvironment["ANTHROPIC_MODEL"])
            let extraEnv = extractAllowlistedEnv(from: baseEnvironment)
            return ResolvedCustomProxy(
                detectedSource: isMagpieHint(baseURL: normalized, modelPicker: nil, token: secret) ? "magpie" : "local",
                sourcePath: nil,
                baseURL: normalized,
                authStyle: authStyle,
                secret: secret,
                defaultModel: defaultModel,
                modelIDs: defaultModel.map { [$0] } ?? [],
                tierModels: tierModels,
                extraEnv: extraEnv
            )
        }
        return nil
    }

    static func parseLocalSettings(
        root: JSONValue,
        sourcePath: String?,
        baseEnvironment: [String: String]
    ) -> ResolvedCustomProxy? {
        let settingsEnv: [String: String] = Dictionary(uniqueKeysWithValues: (root["env"]?.object ?? [:]).compactMap { k, v in
            guard let s = v.string else { return nil }
            return (k, s)
        })
        let rawBaseURL = settingsEnv["ANTHROPIC_BASE_URL"] ?? baseEnvironment["ANTHROPIC_BASE_URL"]
        guard let rawBaseURL,
              let normalizedBaseURL = try? CustomProxyValidation.normalizeBaseURL(rawBaseURL),
              !CustomProxyValidation.isFirstPartyBaseURL(normalizedBaseURL, hosts: firstPartyHosts) else {
            return nil
        }

        let (authStyle, secret) = resolveAuth(settingsEnv: settingsEnv, baseEnvironment: baseEnvironment)
        let defaultModel = try? CustomProxyValidation.validateSingleModelID(
            root["model"]?.string ?? settingsEnv["ANTHROPIC_MODEL"]
        )
        let tierModels = extractTierModels(from: settingsEnv)
        let extraEnv = extractAllowlistedEnv(from: settingsEnv)
        let sanitizedPicker = sanitizeModelPicker(root["modelPicker"])

        var modelIDs: [String] = []
        var seen: Set<String> = []
        if let options = sanitizedPicker?["options"]?.array {
            for option in options {
                if let id = option["model"]?.string, !id.isEmpty, seen.insert(id).inserted {
                    modelIDs.append(id)
                }
            }
        }
        if let defaultModel, seen.insert(defaultModel).inserted {
            modelIDs.insert(defaultModel, at: 0)
        }

        let detectedSource = isMagpieHint(baseURL: normalizedBaseURL, modelPicker: sanitizedPicker, token: secret)
            ? "magpie" : "local"

        return ResolvedCustomProxy(
            detectedSource: detectedSource,
            sourcePath: sourcePath,
            baseURL: normalizedBaseURL,
            authStyle: authStyle,
            secret: secret,
            defaultModel: defaultModel,
            modelIDs: modelIDs,
            tierModels: tierModels,
            extraEnv: extraEnv,
            modelPicker: sanitizedPicker
        )
    }

    private static func resolveAuth(
        settingsEnv: [String: String],
        baseEnvironment: [String: String]
    ) -> (ProxyAuthStyle, String?) {
        if let token = try? CustomProxyValidation.validateSecret(settingsEnv["ANTHROPIC_AUTH_TOKEN"] ?? baseEnvironment["ANTHROPIC_AUTH_TOKEN"]) {
            return (.bearerToken, token)
        }
        if let key = try? CustomProxyValidation.validateSecret(settingsEnv["ANTHROPIC_API_KEY"] ?? baseEnvironment["ANTHROPIC_API_KEY"]) {
            return (.apiKey, key)
        }
        return (.none, nil)
    }

    private static func extractTierModels(from env: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for entry in tierEnvMapping {
            if let value = try? CustomProxyValidation.validateSingleModelID(env[entry.envVar]) {
                result[entry.key] = value
            }
        }
        return result
    }

    private static func extractAllowlistedEnv(from env: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for key in allowlistedNonSecretEnvKeys.sorted() {
            guard let raw = env[key], !raw.isEmpty,
                  raw.utf8.count <= 16_384,
                  !raw.contains("\0"), !raw.contains("\r"), !raw.contains("\n") else { continue }
            result[key] = raw
        }
        return result
    }

    private static func sanitizeModelPicker(_ picker: JSONValue?) -> JSONValue? {
        guard let options = picker?["options"]?.array, !options.isEmpty else { return nil }
        var cleanOptions: [JSONValue] = []
        var seen: Set<String> = []
        for entry in options {
            let rawModel = entry["model"]?.string ?? entry["value"]?.string
            guard let model = try? CustomProxyValidation.validateSingleModelID(rawModel),
                  seen.insert(model).inserted else { continue }
            var item: [String: JSONValue] = ["model": .string(model)]
            if let label = entry["label"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               !label.isEmpty, label.utf8.count <= 256 {
                item["label"] = .string(label)
            }
            if let desc = entry["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               !desc.isEmpty, desc.utf8.count <= 512 {
                item["description"] = .string(desc)
            }
            cleanOptions.append(.object(item))
            if cleanOptions.count >= CustomProxyValidation.maxModelCount { break }
        }
        guard !cleanOptions.isEmpty else { return nil }
        return ["options": .array(cleanOptions)]
    }

    private static func isMagpieHint(baseURL: String, modelPicker: JSONValue?, token: String?) -> Bool {
        if token?.lowercased() == "magpie" { return true }
        if let options = modelPicker?["options"]?.array {
            for option in options {
                if option["description"]?.string?.localizedCaseInsensitiveContains("magpie") == true {
                    return true
                }
            }
        }
        if let comps = URLComponents(string: baseURL),
           CustomProxyValidation.isLoopbackBaseURL(baseURL),
           comps.port == 3425 {
            return true
        }
        return false
    }

    // MARK: - Validation & Projection

    public static func validate(
        _ config: CustomProxyConfig,
        secret: String?,
        headers: [String: String]
    ) throws -> CustomProxyConfig {
        if config.source == .localSync {
            return CustomProxyConfig(source: .localSync)
        }
        let baseURL = try CustomProxyValidation.normalizeBaseURL(config.baseURL)
        _ = try CustomProxyValidation.validateSecret(secret)
        let defaultModel = try CustomProxyValidation.validateSingleModelID(config.defaultModel)
        let modelIDs = try CustomProxyValidation.validateModelIDs(config.modelIDs)
        let allowedTierKeys = Set(tierEnvMapping.map(\.key))
        var cleanTiers: [String: String] = [:]
        for (k, v) in config.tierModels {
            let key = k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard allowedTierKeys.contains(key) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "tier_models"])
            }
            if let model = try CustomProxyValidation.validateSingleModelID(v, field: "tier_models") {
                cleanTiers[key] = model
            }
        }
        return CustomProxyConfig(
            source: .manual,
            baseURL: baseURL,
            authStyle: config.authStyle,
            wireAPI: nil,
            defaultModel: defaultModel,
            modelIDs: modelIDs,
            tierModels: cleanTiers,
            headerNames: []
        )
    }

    public static func apply(
        _ config: CustomProxyConfig,
        secret: String?,
        headers: [String: String],
        baseEnvironment: [String: String],
        isolatedHome: URL,
        into environment: inout [String: String]
    ) throws -> ProxyConfigSummary {
        let resolved: ResolvedCustomProxy
        switch config.source {
        case .localSync:
            guard let local = detectLocal(baseEnvironment: baseEnvironment) else {
                try injectSpec(ClaudeProxyLaunchSpec(missingLocalConfig: true), into: &environment)
                return ProxyConfigSummary(source: .localSync, baseURL: "")
            }
            resolved = local
        case .manual:
            let clean = try validate(config, secret: secret, headers: headers)
            let validSecret = try CustomProxyValidation.validateSecret(secret)
            var manualEnv: [String: String] = [:]
            for entry in tierEnvMapping {
                if let model = clean.tierModels[entry.key], !model.isEmpty {
                    manualEnv[entry.envVar] = model
                }
            }
            var pickerOptions: [JSONValue] = []
            var seen: Set<String> = []
            for id in ([clean.defaultModel].compactMap { $0 } + clean.modelIDs) where seen.insert(id).inserted {
                pickerOptions.append(["model": .string(id), "label": .string(id)])
            }
            resolved = ResolvedCustomProxy(
                detectedSource: "manual",
                baseURL: clean.baseURL,
                authStyle: clean.authStyle,
                secret: clean.authStyle == .none ? nil : validSecret,
                defaultModel: clean.defaultModel,
                modelIDs: clean.modelIDs,
                tierModels: clean.tierModels,
                extraEnv: manualEnv,
                modelPicker: pickerOptions.isEmpty ? nil : ["options": .array(pickerOptions)]
            )
        }

        if CustomProxyValidation.isLoopbackBaseURL(resolved.baseURL) {
            CustomProxyValidation.appendLoopbackNoProxy(to: &environment)
        }

        // Inject endpoint & credentials exclusively via process environment variables.
        environment["ANTHROPIC_BASE_URL"] = resolved.baseURL
        environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        switch resolved.authStyle {
        case .bearerToken:
            environment.removeValue(forKey: "ANTHROPIC_API_KEY")
            if let token = resolved.secret, !token.isEmpty {
                environment["ANTHROPIC_AUTH_TOKEN"] = token
            } else {
                environment.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
            }
        case .apiKey:
            environment.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
            if let key = resolved.secret, !key.isEmpty {
                environment["ANTHROPIC_API_KEY"] = key
            } else {
                environment.removeValue(forKey: "ANTHROPIC_API_KEY")
            }
        case .none:
            environment.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
            environment.removeValue(forKey: "ANTHROPIC_API_KEY")
        }

        // Project a sanitized, non-secret settings file inside the isolated Claude home.
        var settingsObject: [String: JSONValue] = [:]
        if let defaultModel = resolved.defaultModel, !defaultModel.isEmpty {
            settingsObject["model"] = .string(defaultModel)
        }
        if let picker = resolved.modelPicker {
            settingsObject["modelPicker"] = picker
        }
        var nonSecretEnv: [String: JSONValue] = [:]
        for key in resolved.extraEnv.keys.sorted() where allowlistedNonSecretEnvKeys.contains(key) {
            if let val = resolved.extraEnv[key], !val.isEmpty {
                nonSecretEnv[key] = .string(val)
            }
        }
        if !nonSecretEnv.isEmpty {
            settingsObject["env"] = .object(nonSecretEnv)
        }

        let settingsTarget = isolatedHome.appendingPathComponent(projectedSettingsRelativePath)
        var projectedPath: String?
        var settingsDigest: String?
        if !settingsObject.isEmpty {
            let data = try JSONValue.object(settingsObject).serialized()
            try CustomProxyValidation.writeIsolatedFile(data, to: settingsTarget, inside: isolatedHome)
            projectedPath = settingsTarget.path
            settingsDigest = CustomProxyValidation.sha256Hex(data)
        } else {
            CustomProxyValidation.removeIsolatedFile(settingsTarget, inside: isolatedHome)
        }

        let spec = ClaudeProxyLaunchSpec(
            baseURL: resolved.baseURL,
            settingsPath: projectedPath,
            settingsDigest: settingsDigest,
            defaultModel: resolved.defaultModel,
            extraModels: resolved.modelIDs,
            missingLocalConfig: false
        )
        try injectSpec(spec, into: &environment)
        return resolved.summary(source: config.source)
    }

    public static func cleanup(isolatedHome: URL) {
        let target = isolatedHome.appendingPathComponent(projectedSettingsRelativePath)
        CustomProxyValidation.removeIsolatedFile(target, inside: isolatedHome)
    }

    private static func injectSpec(_ spec: ClaudeProxyLaunchSpec, into environment: inout [String: String]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(spec)
        guard let json = String(data: data, encoding: .utf8) else {
            throw DomainError(VPErrorCode.hostInternal)
        }
        environment[specEnvKey] = json
    }

    // MARK: - Runtime Launch Preparation & Helpers

    struct Launch {
        var spec: ClaudeProxyLaunchSpec?
        var environment: [String: String]

        var settingsArguments: [String] {
            guard let path = spec?.settingsPath, !path.isEmpty else { return [] }
            return ["--settings", path]
        }
    }

    static func prepareLaunch(environment rawEnvironment: [String: String]) throws -> Launch {
        var env = rawEnvironment
        guard let rawSpec = env.removeValue(forKey: specEnvKey), !rawSpec.isEmpty else {
            return Launch(spec: nil, environment: env)
        }
        guard let spec = try? JSONDecoder().decode(ClaudeProxyLaunchSpec.self, from: Data(rawSpec.utf8)) else {
            throw ProviderFailure(VPErrorCode.providerProxyConfigMissing, ["driver": "claude"])
        }
        guard !spec.missingLocalConfig, !spec.baseURL.isEmpty else {
            throw ProviderFailure(VPErrorCode.providerProxyConfigMissing, ["driver": "claude"])
        }
        return Launch(spec: spec, environment: env)
    }

    static func peekSpec(in environment: [String: String]) -> ClaudeProxyLaunchSpec? {
        guard let raw = environment[specEnvKey], !raw.isEmpty else { return nil }
        return try? JSONDecoder().decode(ClaudeProxyLaunchSpec.self, from: Data(raw.utf8))
    }

    /// Reads non-secret `env.ANTHROPIC_BASE_URL` and credential presence from an
    /// isolated `<CLAUDE_CONFIG_DIR>/settings.json` if the user configured it manually.
    static func isolatedSettingsProxyInfo(in environment: [String: String]) -> (baseURL: String?, hasCredential: Bool) {
        guard let homeURL = try? IsolatedStorage.verifiedHome(in: environment) else { return (nil, false) }
        let isolated = environment["VEIL_AGENT_INSTANCE"] != nil
        let settingsURL: URL
        if let cfgDir = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !cfgDir.isEmpty {
            guard let dirURL = try? IsolatedStorage.resolvePath(cfgDir, inside: homeURL, isolated: isolated) else {
                return (nil, false)
            }
            settingsURL = dirURL.appendingPathComponent("settings.json")
        } else {
            settingsURL = homeURL.appendingPathComponent(".claude/settings.json")
        }
        guard (try? IsolatedStorage.verifyAncestors(settingsURL, inside: homeURL, isolated: isolated)) != nil,
              let data = try? IsolatedStorage.readRegularFile(settingsURL), !data.isEmpty,
              let root = try? JSONValue.parse(data),
              let envObj = root["env"]?.object else {
            return (nil, false)
        }
        let baseURL = envObj["ANTHROPIC_BASE_URL"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCred = envObj["ANTHROPIC_AUTH_TOKEN"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || envObj["ANTHROPIC_API_KEY"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        return (baseURL?.isEmpty == false ? baseURL : nil, hasCred)
    }

    static func hasCustomBaseURL(in environment: [String: String]) -> Bool {
        if peekSpec(in: environment) != nil { return true }
        if let envURL = environment["ANTHROPIC_BASE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envURL.isEmpty, !CustomProxyValidation.isFirstPartyBaseURL(envURL, hosts: firstPartyHosts) {
            return true
        }
        if let fileURL = isolatedSettingsProxyInfo(in: environment).baseURL,
           !CustomProxyValidation.isFirstPartyBaseURL(fileURL, hosts: firstPartyHosts) {
            return true
        }
        return false
    }

    static func reconcileCatalog(_ models: [ModelInfo], spec: ClaudeProxyLaunchSpec?) -> [ModelInfo] {
        guard let spec else { return models }
        var result = models
        var seen = Set(result.map(\.id))
        let candidates = ([spec.defaultModel].compactMap { $0 } + spec.extraModels).filter { !$0.isEmpty }
        for id in candidates where seen.insert(id).inserted {
            let makeDefault = !result.contains(where: \.isDefault)
            result.append(ModelInfo(id: id, displayName: id, isDefault: makeDefault))
        }
        return result
    }
}
