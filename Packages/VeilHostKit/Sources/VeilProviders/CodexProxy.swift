import Foundation
import VeilEngine
import VeilProtocol

/// Non-secret launch specification passed from `AgentLibrary` to `CodexDriver`
/// via an internal environment variable that is stripped before spawning `codex`.
struct CodexProxyLaunchSpec: Codable, Sendable, Equatable {
    var baseURL: String
    var wireAPI: String
    var defaultModel: String?
    var extraModels: [String]
    var reasoningEffort: String?
    var serviceTier: String?
    var envKey: String?
    var envHeaderVars: [String: String]
    var catalogPath: String?
    var catalogDigest: String?
    var missingLocalConfig: Bool

    init(
        baseURL: String = "",
        wireAPI: String = "responses",
        defaultModel: String? = nil,
        extraModels: [String] = [],
        reasoningEffort: String? = nil,
        serviceTier: String? = nil,
        envKey: String? = nil,
        envHeaderVars: [String: String] = [:],
        catalogPath: String? = nil,
        catalogDigest: String? = nil,
        missingLocalConfig: Bool = false
    ) {
        self.baseURL = baseURL
        self.wireAPI = wireAPI
        self.defaultModel = defaultModel
        self.extraModels = extraModels
        self.reasoningEffort = reasoningEffort
        self.serviceTier = serviceTier
        self.envKey = envKey
        self.envHeaderVars = envHeaderVars
        self.catalogPath = catalogPath
        self.catalogDigest = catalogDigest
        self.missingLocalConfig = missingLocalConfig
    }
}

/// Discovery, sanitization, isolated projection, and CLI override building for
/// running Codex without OpenAI login against Magpie or any custom OpenAI-compatible proxy.
public enum CodexProxy {
    static let specEnvKey = "VEIL_CODEX_PROXY_SPEC"
    static let secretEnvKey = "VEIL_CODEX_PROXY_KEY"
    static let headerEnvPrefix = "VEIL_CODEX_HEADER_"
    static let providerID = "veil_proxy"
    static let projectedCatalogRelativePath = ".codex/veil-model-catalog.json"
    static let firstPartyHosts: Set<String> = ["api.openai.com", "chatgpt.com"]
    static let supportedWireAPIs = ["responses", "chat"]

    public static let capabilities = CustomProxyCapabilities(
        wireAPIs: supportedWireAPIs,
        tierModelKeys: [],
        supportsCustomHeaders: true,
        authStyles: [.bearerToken, .none]
    )

    // MARK: - Local Detection (Read-Only)

    public static func detectLocal(baseEnvironment: [String: String]) -> ResolvedCustomProxy? {
        let home = CustomProxyValidation.realHomeDirectory(from: baseEnvironment)
        let configDir: String
        if let explicit = baseEnvironment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty, explicit.hasPrefix("/") {
            configDir = explicit
        } else {
            configDir = (home as NSString).appendingPathComponent(".codex")
        }
        let configPath = (configDir as NSString).appendingPathComponent("config.toml")
        if let data = CustomProxyValidation.readLocalRegularFile(at: configPath),
           let text = String(data: data, encoding: .utf8),
           let parsed = parseLocalConfig(text: text, sourcePath: configPath, home: home, baseEnvironment: baseEnvironment) {
            return parsed
        }
        // Fallback: non-first-party OPENAI_BASE_URL in the user's login shell environment.
        if let rawURL = baseEnvironment["OPENAI_BASE_URL"],
           let normalized = try? CustomProxyValidation.normalizeBaseURL(rawURL),
           !CustomProxyValidation.isFirstPartyBaseURL(normalized, hosts: firstPartyHosts) {
            let secret = try? CustomProxyValidation.validateSecret(baseEnvironment["OPENAI_API_KEY"])
            return ResolvedCustomProxy(
                detectedSource: isMagpieHint(baseURL: normalized, rawText: nil, providerID: nil, catalogPath: nil, token: secret) ? "magpie" : "local",
                sourcePath: nil,
                baseURL: normalized,
                authStyle: secret != nil ? .bearerToken : .none,
                secret: secret,
                wireAPI: "responses"
            )
        }
        return nil
    }

    /// Parses a Codex `config.toml` document and selects a no-login-compatible custom proxy route.
    static func parseLocalConfig(
        text: String,
        sourcePath: String?,
        home: String,
        baseEnvironment: [String: String]
    ) -> ResolvedCustomProxy? {
        let doc = CodexTOMLParser.parse(text)
        let configuredProvider = doc.rootString("model_provider")

        var selectedProviderID: String?
        var selectedTable: CodexTOMLParser.Table?

        if let configuredProvider, !configuredProvider.isEmpty, configuredProvider != "openai",
           let table = doc.modelProvider(configuredProvider), table.string("base_url")?.isEmpty == false {
            selectedProviderID = configuredProvider
            selectedTable = table
        } else if let magpie = doc.modelProvider("magpie"), magpie.string("base_url")?.isEmpty == false {
            selectedProviderID = "magpie"
            selectedTable = magpie
        } else if let custom = doc.modelProvider("custom"), custom.string("base_url")?.isEmpty == false {
            selectedProviderID = "custom"
            selectedTable = custom
        } else {
            for id in doc.modelProviderIDs.sorted() where id != "openai" {
                if let table = doc.modelProvider(id),
                   let raw = table.string("base_url"),
                   let normalized = try? CustomProxyValidation.normalizeBaseURL(raw),
                   !CustomProxyValidation.isFirstPartyBaseURL(normalized, hosts: firstPartyHosts) {
                    selectedProviderID = id
                    selectedTable = table
                    break
                }
            }
        }

        let rawBaseURL: String?
        if let providerURL = selectedTable?.string("base_url") {
            rawBaseURL = providerURL
        } else if let topOpenAIURL = doc.rootString("openai_base_url") {
            rawBaseURL = rewriteBackendCodexBaseURL(topOpenAIURL)
        } else {
            rawBaseURL = nil
        }

        guard let rawBaseURL,
              let normalizedBaseURL = try? CustomProxyValidation.normalizeBaseURL(rawBaseURL),
              !CustomProxyValidation.isFirstPartyBaseURL(normalizedBaseURL, hosts: firstPartyHosts) else {
            return nil
        }

        // Resolve bearer token from config or login shell environment (never vendor OAuth session tokens).
        var secret: String?
        if let bearer = try? CustomProxyValidation.validateSecret(selectedTable?.string("experimental_bearer_token")) {
            secret = bearer
        } else if let envKey = selectedTable?.string("env_key"), !envKey.isEmpty {
            secret = try? CustomProxyValidation.validateSecret(baseEnvironment[envKey])
        } else if let envOpenAI = try? CustomProxyValidation.validateSecret(baseEnvironment["OPENAI_API_KEY"]) {
            secret = envOpenAI
        }

        var rawHeaders: [String: String] = [:]
        if let inlineHeaders = selectedTable?.inlineTables["http_headers"] {
            for (k, v) in inlineHeaders { rawHeaders[k] = v }
        }
        if let envHeaders = selectedTable?.inlineTables["env_http_headers"] {
            for (k, envName) in envHeaders {
                if let val = baseEnvironment[envName], !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    rawHeaders[k] = val
                }
            }
        }
        let customHeaders = (try? CustomProxyValidation.validateHeaders(rawHeaders)) ?? [:]

        let rawWireAPI = selectedTable?.string("wire_api")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wireAPI = (rawWireAPI == "chat" || rawWireAPI == "responses") ? rawWireAPI! : "responses"

        let defaultModel = try? CustomProxyValidation.validateSingleModelID(doc.rootString("model"))
        let reasoningEffort = try? CustomProxyValidation.validateSingleModelID(doc.rootString("model_reasoning_effort"))
        let serviceTier = try? CustomProxyValidation.validateSingleModelID(doc.rootString("service_tier"))

        var catalogPath: String?
        var modelIDs: [String] = []
        if let rawCatalog = doc.rootString("model_catalog_json"), !rawCatalog.isEmpty {
            let expanded = CustomProxyValidation.expandTilde(rawCatalog, home: home)
            if let slugs = readCatalogModelSlugs(at: expanded) {
                catalogPath = expanded
                modelIDs = slugs
            }
        }
        if let defaultModel, !modelIDs.contains(defaultModel) {
            modelIDs.insert(defaultModel, at: 0)
        }

        let detectedSource = isMagpieHint(
            baseURL: normalizedBaseURL,
            rawText: text,
            providerID: selectedProviderID,
            catalogPath: catalogPath,
            token: secret
        ) ? "magpie" : "local"

        return ResolvedCustomProxy(
            detectedSource: detectedSource,
            sourcePath: sourcePath,
            baseURL: normalizedBaseURL,
            authStyle: secret != nil ? .bearerToken : .none,
            secret: secret,
            wireAPI: wireAPI,
            defaultModel: defaultModel,
            reasoningEffort: reasoningEffort,
            serviceTier: serviceTier,
            modelIDs: modelIDs,
            tierModels: [:],
            customHeaders: customHeaders,
            extraEnv: [:],
            catalogFilePath: catalogPath
        )
    }

    private static func rewriteBackendCodexBaseURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed) else { return trimmed }
        var path = components.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/backend-api/codex") {
            let prefix = String(path.dropLast("/backend-api/codex".count))
            components.path = prefix + "/v1"
            return components.string ?? trimmed
        }
        return trimmed
    }

    private static func isMagpieHint(
        baseURL: String,
        rawText: String?,
        providerID: String?,
        catalogPath: String?,
        token: String?
    ) -> Bool {
        if providerID?.lowercased() == "magpie" { return true }
        if catalogPath?.lowercased().contains("magpie") == true { return true }
        if token?.lowercased() == "magpie" { return true }
        if rawText?.localizedCaseInsensitiveContains("magpie") == true { return true }
        if let comps = URLComponents(string: baseURL),
           CustomProxyValidation.isLoopbackBaseURL(baseURL),
           comps.port == 3425 {
            return true
        }
        return false
    }

    private static func readCatalogModelSlugs(at path: String) -> [String]? {
        guard let data = CustomProxyValidation.readLocalRegularFile(at: path),
              let json = try? JSONValue.parse(data),
              let models = json["models"]?.array else {
            return nil
        }
        var slugs: [String] = []
        var seen: Set<String> = []
        for entry in models {
            guard let slug = entry["slug"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !slug.isEmpty, seen.insert(slug).inserted else { continue }
            slugs.append(slug)
        }
        return slugs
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
        let wire = (config.wireAPI?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "responses"
        guard supportedWireAPIs.contains(wire) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "wire_api"])
        }
        let authStyle: ProxyAuthStyle = config.authStyle == .apiKey ? .bearerToken : config.authStyle
        _ = try CustomProxyValidation.validateSecret(secret)
        let validatedHeaders = try CustomProxyValidation.validateHeaders(headers)
        let defaultModel = try CustomProxyValidation.validateSingleModelID(config.defaultModel)
        let modelIDs = try CustomProxyValidation.validateModelIDs(config.modelIDs)
        return CustomProxyConfig(
            source: .manual,
            baseURL: baseURL,
            authStyle: authStyle,
            wireAPI: wire,
            defaultModel: defaultModel,
            modelIDs: modelIDs,
            tierModels: [:],
            headerNames: validatedHeaders.keys.sorted()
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
                try injectSpec(CodexProxyLaunchSpec(missingLocalConfig: true), into: &environment)
                return ProxyConfigSummary(source: .localSync, baseURL: "")
            }
            resolved = local
        case .manual:
            let clean = try validate(config, secret: secret, headers: headers)
            let validSecret = try CustomProxyValidation.validateSecret(secret)
            let validHeaders = try CustomProxyValidation.validateHeaders(headers)
            resolved = ResolvedCustomProxy(
                detectedSource: "manual",
                baseURL: clean.baseURL,
                authStyle: clean.authStyle,
                secret: clean.authStyle == .none ? nil : validSecret,
                wireAPI: clean.wireAPI ?? "responses",
                defaultModel: clean.defaultModel,
                modelIDs: clean.modelIDs,
                customHeaders: validHeaders
            )
        }

        if CustomProxyValidation.isLoopbackBaseURL(resolved.baseURL) {
            CustomProxyValidation.appendLoopbackNoProxy(to: &environment)
        }

        // Project sanitized model catalog inside the isolated Codex home when available.
        let catalogTarget = isolatedHome.appendingPathComponent(projectedCatalogRelativePath)
        var projectedCatalogPath: String?
        var catalogDigest: String?
        if let sourceCatalogPath = resolved.catalogFilePath,
           let rawData = CustomProxyValidation.readLocalRegularFile(at: sourceCatalogPath),
           let parsed = try? JSONValue.parse(rawData),
           parsed["models"]?.array != nil,
           let sanitizedData = try? parsed.serialized() {
            try CustomProxyValidation.writeIsolatedFile(sanitizedData, to: catalogTarget, inside: isolatedHome)
            projectedCatalogPath = catalogTarget.path
            catalogDigest = CustomProxyValidation.sha256Hex(sanitizedData)
        } else {
            CustomProxyValidation.removeIsolatedFile(catalogTarget, inside: isolatedHome)
        }

        // Inject secrets exclusively through process environment variables (never argv or disk).
        var envKey: String?
        if resolved.authStyle != .none, let token = resolved.secret, !token.isEmpty {
            environment[secretEnvKey] = token
            envKey = secretEnvKey
        } else {
            environment.removeValue(forKey: secretEnvKey)
        }

        var envHeaderVars: [String: String] = [:]
        for (index, key) in resolved.customHeaders.keys.sorted().enumerated() {
            guard let value = resolved.customHeaders[key], !value.isEmpty else { continue }
            let varName = "\(headerEnvPrefix)\(index)"
            environment[varName] = value
            envHeaderVars[key] = varName
        }

        let spec = CodexProxyLaunchSpec(
            baseURL: resolved.baseURL,
            wireAPI: resolved.wireAPI ?? "responses",
            defaultModel: resolved.defaultModel,
            extraModels: resolved.modelIDs,
            reasoningEffort: resolved.reasoningEffort,
            serviceTier: resolved.serviceTier,
            envKey: envKey,
            envHeaderVars: envHeaderVars,
            catalogPath: projectedCatalogPath,
            catalogDigest: catalogDigest,
            missingLocalConfig: false
        )
        try injectSpec(spec, into: &environment)
        return resolved.summary(source: config.source)
    }

    public static func cleanup(isolatedHome: URL) {
        let catalogTarget = isolatedHome.appendingPathComponent(projectedCatalogRelativePath)
        CustomProxyValidation.removeIsolatedFile(catalogTarget, inside: isolatedHome)
    }

    private static func injectSpec(_ spec: CodexProxyLaunchSpec, into environment: inout [String: String]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(spec)
        guard let json = String(data: data, encoding: .utf8) else {
            throw DomainError(VPErrorCode.hostInternal)
        }
        environment[specEnvKey] = json
    }

    // MARK: - Runtime Launch Preparation

    struct Launch {
        var spec: CodexProxyLaunchSpec?
        var arguments: [String]
        var environment: [String: String]
    }

    static func prepareLaunch(environment rawEnvironment: [String: String]) throws -> Launch {
        var env = rawEnvironment
        guard let rawSpec = env.removeValue(forKey: specEnvKey), !rawSpec.isEmpty else {
            return Launch(spec: nil, arguments: ["app-server"], environment: env)
        }
        guard let spec = try? JSONDecoder().decode(CodexProxyLaunchSpec.self, from: Data(rawSpec.utf8)) else {
            throw ProviderFailure(VPErrorCode.providerProxyConfigMissing, ["driver": "codex"])
        }
        guard !spec.missingLocalConfig, !spec.baseURL.isEmpty else {
            throw ProviderFailure(VPErrorCode.providerProxyConfigMissing, ["driver": "codex"])
        }
        var args: [String] = []
        func override(_ key: String, string value: String) {
            args.append("-c")
            args.append("\(key)=\(tomlString(value))")
        }
        func override(_ key: String, bool value: Bool) {
            args.append("-c")
            args.append("\(key)=\(value ? "true" : "false")")
        }

        override("model_provider", string: providerID)
        override("model_providers.\(providerID).name", string: providerID)
        override("model_providers.\(providerID).base_url", string: spec.baseURL)
        override("model_providers.\(providerID).wire_api", string: spec.wireAPI)
        override("model_providers.\(providerID).requires_openai_auth", bool: false)
        if let envKey = spec.envKey, !envKey.isEmpty {
            override("model_providers.\(providerID).env_key", string: envKey)
        }
        for headerName in spec.envHeaderVars.keys.sorted() {
            if let varName = spec.envHeaderVars[headerName], !varName.isEmpty {
                override("model_providers.\(providerID).env_http_headers.\(headerName)", string: varName)
            }
        }
        if let defaultModel = spec.defaultModel, !defaultModel.isEmpty {
            override("model", string: defaultModel)
        }
        if let effort = spec.reasoningEffort, !effort.isEmpty {
            override("model_reasoning_effort", string: effort)
        }
        if let tier = spec.serviceTier, !tier.isEmpty {
            override("service_tier", string: tier)
        }
        if let catalogPath = spec.catalogPath, !catalogPath.isEmpty {
            override("model_catalog_json", string: catalogPath)
        }
        args.append("app-server")
        return Launch(spec: spec, arguments: args, environment: env)
    }

    static func reconcileCatalog(_ models: [ModelInfo], spec: CodexProxyLaunchSpec?) -> [ModelInfo] {
        guard let spec else { return models }
        var result = models
        if let configuredDefault = spec.defaultModel, !configuredDefault.isEmpty {
            if let idx = result.firstIndex(where: { $0.id == configuredDefault }) {
                for i in result.indices { result[i].isDefault = (i == idx) }
            } else {
                for i in result.indices { result[i].isDefault = false }
                result.insert(ModelInfo(id: configuredDefault, displayName: configuredDefault, isDefault: true), at: 0)
            }
        }
        let existing = Set(result.map(\.id))
        var seen = existing
        for id in spec.extraModels where !id.isEmpty && seen.insert(id).inserted {
            let makeDefault = !result.contains(where: \.isDefault)
            result.append(ModelInfo(id: id, displayName: id, isDefault: makeDefault))
        }
        return result
    }

    private static func tomlString(_ value: String) -> String {
        var escaped = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        escaped += "\""
        return escaped
    }
}

/// Focused TOML reader for Codex `config.toml` (top-level keys, `[model_providers.<id>]`
/// tables, quoted/literal strings, booleans, and single-line inline tables).
enum CodexTOMLParser {
    struct Table {
        var strings: [String: String] = [:]
        var bools: [String: Bool] = [:]
        var inlineTables: [String: [String: String]] = [:]

        func string(_ key: String) -> String? { strings[key] }
    }

    struct Document {
        var root = Table()
        var tables: [[String]: Table] = [:]

        func rootString(_ key: String) -> String? { root.string(key) }

        var modelProviderIDs: [String] {
            tables.keys.compactMap { path in
                path.count == 2 && path[0] == "model_providers" ? path[1] : nil
            }
        }

        func modelProvider(_ id: String) -> Table? {
            tables[["model_providers", id]]
        }
    }

    static func parse(_ text: String) -> Document {
        var doc = Document()
        var currentPath: [String] = []
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = stripComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("[[") {
                // Array of tables — skip into an ignored namespace so keys don't pollute root.
                currentPath = ["__array_table__"]
                continue
            }
            if line.hasPrefix("["), line.hasSuffix("]") {
                let inner = String(line.dropFirst().dropLast())
                currentPath = parseDottedKey(inner)
                if !currentPath.isEmpty, doc.tables[currentPath] == nil {
                    doc.tables[currentPath] = Table()
                }
                continue
            }
            guard let (rawKey, rawValue) = splitAssignment(line) else { continue }
            let keyParts = parseDottedKey(rawKey)
            guard !keyParts.isEmpty else { continue }

            let targetPath = currentPath + keyParts.dropLast()
            let leafKey = keyParts.last!
            let value = rawValue.trimmingCharacters(in: .whitespaces)

            func mutateTarget(_ body: (inout Table) -> Void) {
                if targetPath.isEmpty {
                    body(&doc.root)
                } else {
                    var table = doc.tables[targetPath] ?? Table()
                    body(&table)
                    doc.tables[targetPath] = table
                }
            }

            if value.hasPrefix("{"), value.hasSuffix("}") {
                let pairs = parseInlineTable(String(value.dropFirst().dropLast()))
                mutateTarget { $0.inlineTables[leafKey] = pairs }
            } else if let str = parseStringValue(value) {
                mutateTarget { $0.strings[leafKey] = str }
            } else if value == "true" || value == "false" {
                mutateTarget { $0.bools[leafKey] = (value == "true") }
            }
        }
        return doc
    }

    private static func stripComment(_ line: String) -> String {
        var inDouble = false
        var inSingle = false
        var escaped = false
        var out = ""
        for ch in line {
            if inDouble {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                }
            } else if inSingle {
                out.append(ch)
                if ch == "'" { inSingle = false }
            } else if ch == "\"" {
                inDouble = true
                out.append(ch)
            } else if ch == "'" {
                inSingle = true
                out.append(ch)
            } else if ch == "#" {
                break
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func splitAssignment(_ line: String) -> (String, String)? {
        var inDouble = false
        var inSingle = false
        var escaped = false
        for idx in line.indices {
            let ch = line[idx]
            if inDouble {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
            } else if inSingle {
                if ch == "'" { inSingle = false }
            } else if ch == "\"" {
                inDouble = true
            } else if ch == "'" {
                inSingle = true
            } else if ch == "=" {
                let left = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
                let right = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                return (left, right)
            }
        }
        return nil
    }

    private static func parseDottedKey(_ raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inDouble = false
        var inSingle = false
        var escaped = false
        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                parts.append(parseStringValue(trimmed) ?? trimmed)
            }
            current = ""
        }
        for ch in raw {
            if inDouble {
                current.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
            } else if inSingle {
                current.append(ch)
                if ch == "'" { inSingle = false }
            } else if ch == "\"" {
                inDouble = true
                current.append(ch)
            } else if ch == "'" {
                inSingle = true
                current.append(ch)
            } else if ch == "." {
                flush()
            } else {
                current.append(ch)
            }
        }
        flush()
        return parts
    }

    private static func parseInlineTable(_ inner: String) -> [String: String] {
        var entries: [String] = []
        var current = ""
        var inDouble = false
        var inSingle = false
        var escaped = false
        for ch in inner {
            if inDouble {
                current.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
            } else if inSingle {
                current.append(ch)
                if ch == "'" { inSingle = false }
            } else if ch == "\"" {
                inDouble = true
                current.append(ch)
            } else if ch == "'" {
                inSingle = true
                current.append(ch)
            } else if ch == "," {
                entries.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            entries.append(current)
        }
        var result: [String: String] = [:]
        for entry in entries {
            guard let (k, v) = splitAssignment(entry) else { continue }
            let key = parseStringValue(k) ?? k
            if let val = parseStringValue(v), !key.isEmpty {
                result[key] = val
            }
        }
        return result
    }

    private static func parseStringValue(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2 {
            let inner = trimmed.dropFirst().dropLast()
            var out = ""
            var escaped = false
            for ch in inner {
                if escaped {
                    switch ch {
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "\\": out.append("\\")
                    case "\"": out.append("\"")
                    default: out.append(ch)
                    }
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else {
                    out.append(ch)
                }
            }
            return out
        }
        if trimmed.hasPrefix("'"), trimmed.hasSuffix("'"), trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return nil
    }
}
