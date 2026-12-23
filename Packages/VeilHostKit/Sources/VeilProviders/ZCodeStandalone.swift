import Darwin
import Foundation
import Security
import VeilEngine
import VeilProtocol

/// The standalone CLI handles its own OAuth and entitlement resolution. Its
/// supported account families come from the public app resources. A listed
/// model is a candidate for that login, never proof of an active subscription.
struct ZCodePlanCatalog: Sendable {
    private(set) var models: [ModelInfo]

    init(_ manifest: JSONValue) {
        let config = manifest["config"]
        let rules = config?["providerConfigRules"]?["providerRules"]?.array ?? []
        let effortRules = ZCodeEffortRules(config?["modelConfigRules"])
        let enabled = config?["modelConfigRules"]?["builtinProviderModelRules"]?.array ?? []
        var disabled = Set<String>()
        for row in enabled where row["config"]?["enabled"]?.bool == false {
            if let provider = row["providerId"]?.string, let model = row["modelId"]?.string {
                disabled.insert(provider + "/" + model)
            }
        }
        var candidates: [ModelInfo] = []
        var seen = Set<String>()
        for rule in rules {
            guard let provider = rule["providerId"]?.string, !provider.isEmpty, !provider.contains("/"),
                  let settings = rule["config"] else { continue }
            let access = settings["access"]
            for value in settings["builtinModelIds"]?.array ?? [] {
                guard let model = value.string, !model.isEmpty else { continue }
                let id = provider + "/" + model
                guard seen.insert(id).inserted else { continue }
                guard !disabled.contains(id), rule["enabled"]?.bool != false, settings["visibility"]?.string != "hidden",
                      settings["executionOnly"]?.bool != true, access?["type"]?.string == "zhipu-account",
                      access?["mode"]?.string == "individual-coding-plan",
                      let family = access?["accountType"]?.string, ["bigmodel", "zai"].contains(family) else { continue }
                let label = rule["providerName"]?.string?.components(separatedBy: " Individual Coding Plan").first
                let name = label.flatMap { $0.isEmpty ? nil : $0 } ?? family
                let levels = effortRules.levels(for: model, provider: rule)
                // 0.18.4 completeNewModelSelection uses the last declared level.
                var info = ModelInfo(id: id, displayName: "\(model) · \(name)", efforts: levels, defaultEffort: levels.last,
                                     providerID: provider, providerName: name)
                info.promptLoginTarget = family
                candidates.append(info)
            }
        }
        models = candidates
    }

    var targets: [String: String] {
        var names: [String: String] = [:]
        for model in models {
            if let target = model.promptLoginTarget { names[target] = model.providerName ?? target }
        }
        return names
    }

    static func providerID(for target: String) -> String {
        "account:" + target + "-individual-coding-plan"
    }

    /// Login must not override the interactive server's model or reasoning level.
    static func loginConfiguration() throws -> Data {
        let config: JSONValue = [
            "providerConfigRules": ["providerRules": []],
            "modelConfigRules": ["providerModelRules": [], "manualProviderModelRules": []],
        ]
        return try JSONValue.object(["schemaVersion": 1, "config": config]).serialized()
    }

    static var unavailable: ProviderFailure { ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "zcode"]) }
}

extension InstanceRecord {
    public func hasAccountPlan(_ target: String) -> Bool {
        models.contains { model in
            if driver == "zcode" {
                return model.supportsInteractiveApproval && model.providerID == ZCodePlanCatalog.providerID(for: target)
            }
            return model.promptLoginTarget == target
        }
    }
}

/// ZCode's built-in ModelConfigRules overlay in file order within each layer.
/// Read just the option values. In particular a later request mapping without
/// values must not erase the model's list. Never evaluate mapping expressions.
private struct ZCodeEffortRules {
    private let layers: [(String, [JSONValue])]

    init(_ config: JSONValue?) {
        layers = ["modelRules", "modelApiRules", "providerSiteRules", "templateModelRules", "builtinProviderModelRules"].map { key in
            (key, (config?[key]?.array ?? []).filter { row in
                let specs = row["config"]?["optionSpecs"]
                let level = specs?["reasoningLevel"]
                return specs == .null || level == .null || level?["values"] != nil
            })
        }
    }

    func levels(for model: String, provider: JSONValue) -> [String] {
        let api = provider["config"]?["api"]
        let endpoint = api?["baseUrl"]?.string.flatMap(Self.normalizedEndpoint)
        var result: [String] = []
        for (layer, rules) in layers {
            for rule in rules {
                switch layer {
                case "builtinProviderModelRules":
                    guard rule["providerId"] == provider["providerId"], rule["modelId"]?.string == model else { continue }
                case "templateModelRules":
                    guard let template = provider["templateId"]?.string, rule["templateId"]?.string == template,
                          rule["modelId"]?.string == model else { continue }
                default:
                    guard Self.matches(rule["modelMatch"], model, ignoreCase: true) else { continue }
                    if layer == "modelApiRules" || rule["apiTypeMatch"] != nil {
                        guard Self.matches(rule["apiTypeMatch"], api?["type"]?.string) else { continue }
                    }
                    if layer == "providerSiteRules" && !Self.matches(rule["baseUrlMatch"], endpoint) { continue }
                }
                let values = rule["config"]?["optionSpecs"]?["reasoningLevel"]?["values"]?.array ?? []
                let levels = values.compactMap(\.string)
                guard levels.count == values.count, Set(levels).count == levels.count,
                      levels.allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                else { return [] }
                result = levels
            }
        }
        return result
    }

    private static func matches(_ pattern: JSONValue?, _ text: String?, ignoreCase: Bool = false) -> Bool {
        guard let pattern = pattern?.string, let text,
              let regex = try? NSRegularExpression(pattern: "\\A(?:\(pattern))\\z", options: ignoreCase ? [.caseInsensitive] : [])
        else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func normalizedEndpoint(_ url: String) -> String? {
        guard var parts = URLComponents(string: url), let host = parts.host else { return nil }
        parts.host = host.lowercased()
        parts.scheme = parts.scheme?.lowercased()
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        return parts.string
    }
}

extension ZCodeDriver.Installation {
    var serverArguments: [String] { [cliBundle, "app-server", "--stdio", "--surface", "desktop"] }

    var standaloneCatalog: ZCodePlanCatalog? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: providerConfig)),
              let manifest = try? JSONValue.parse(data) else { return nil }
        let catalog = ZCodePlanCatalog(manifest)
        return catalog.models.isEmpty ? nil : catalog
    }
}

/// Launch the installed CLI in its own instance. ZCode's managed-store
/// option takes a file path. Only the official CLI opens the file for reading.
/// Its contents are random encryption material, unrelated to the user's
/// subscription. All login and request credentials remain vendor-owned.
public final class ZCodeStandalone: Sendable {
    public let cli: String
    public let environment: [String: String]
    let account: String?
    private let root: URL

    /// Validate the original instance environment before any vendor process
    /// starts. A project or a symlink must not redirect the personal registry.
    static func isIsolated(_ env: [String: String], for instance: InstanceID) -> Bool {
        guard env["VEIL_AGENT_INSTANCE"] == instance.rawValue,
              let home = env["HOME"], let receipt = receipt(env),
              env["ZCODE_CREDENTIALS_FILE"] == "",
              env["ZCODE_PERSONAL_PROVIDER_CONFIG_FILE"] == home + "/.zcode/v2/provider_config.json" else { return false }
        let file = URL(fileURLWithPath: home).appendingPathComponent(".zcode/v2/provider_config.json")
        for directory in [file.deletingLastPathComponent(), receipt.deletingLastPathComponent()] {
            guard directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path else { return false }
        }
        var info = stat()
        if lstat(file.path, &info) != 0 { return errno == ENOENT }
        return info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() && info.st_nlink == 1
    }

    /// Record only which manifest command completed, never its output or
    /// anything in the vendor's storage. No fallback to the shell's home.
    private static func receipt(_ env: [String: String]) -> URL? {
        guard let home = env["HOME"], home != NSHomeDirectory(), home.hasPrefix("/"),
              let id = env["VEIL_AGENT_INSTANCE"], !id.isEmpty,
              let config = env["XDG_CONFIG_HOME"], home.hasSuffix("/agents/" + id + "/home"),
              config == (home as NSString).deletingLastPathComponent + "/config",
              env["ZCODE_DATA_BASE_DIR"] == home, env["ZCODE_STORAGE_DIR"] == home + "/.zcode" else { return nil }
        return URL(fileURLWithPath: config).appendingPathComponent("zcode-login-target")
    }

    static func loginTarget(in env: [String: String]) -> String? {
        guard let url = receipt(env), let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular, (attrs[.size] as? Int ?? 100) <= 16,
              let target = try? String(contentsOf: url, encoding: .utf8), ["bigmodel", "zai"].contains(target) else { return nil }
        return target
    }

    static func account(for request: SessionRequest) -> String? {
        // A native entry takes precedence when a future app-server advertises it.
        if let model = request.selectedModel { return model.promptLoginTarget }
        guard let target = loginTarget(in: request.environment),
              request.selection.model?.hasPrefix(ZCodePlanCatalog.providerID(for: target) + "/") == true else { return nil }
        return target
    }

    public func recordSuccessfulLogin(target: String) throws {
        guard let url = Self.receipt(environment), ["bigmodel", "zai"].contains(target) else {
            throw DomainError(VPErrorCode.isolationFailed)
        }
        try Data(target.utf8).write(to: url, options: .atomic)
    }

    /// All entry points use the same store, including the native setup
    /// terminal. A passive server may start with no login. Pin the path even
    /// then, so project dotenv files cannot select another encryption key.
    public static func launchEnvironment(_ environment: [String: String], for instance: InstanceID,
                                         installation: ZCodeDriver.Installation, setup: Bool = false) throws -> [String: String] {
        guard isIsolated(environment, for: instance) else { throw ProviderFailure(VPErrorCode.isolationFailed) }
        let store = try managedStore(in: environment, create: setup)
        var env = environment
        for key in ["NODE_OPTIONS", "NODE_PATH", "NAPI_RS_NATIVE_LIBRARY_PATH", "ZCODE_BUILTIN_PROVIDER_BUNDLED_CONFIG_FILE"] {
            env[key] = nil
        }
        env["ZCODE_CREDENTIAL_SECRET"] = ""
        env["ZCODE_CREDENTIAL_SECRET_FILE"] = store.path
        env["ELECTRON_RUN_AS_NODE"] = "1"
        env["ZCODE_BUILTIN_PROVIDER_CONFIG_FILE"] = installation.providerConfig
        return env
    }

    public convenience init(installation: ZCodeDriver.Installation, environment: [String: String], instance: InstanceID) throws {
        try self.init(installation: installation, environment: environment, instance: instance, account: nil)
    }

    /// The CLI writes a default model on login and on interactive model switches.
    /// Keep those writes private to this invocation, including during discovery.
    init(installation: ZCodeDriver.Installation, environment: [String: String], instance: InstanceID,
         account: String?, servers: [SessionMCPServer] = []) throws {
        let fm = FileManager.default
        guard let temp = environment["TMPDIR"], temp.hasPrefix("/"),
              Self.isIsolated(environment, for: instance) else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        guard let catalog = installation.standaloneCatalog else { throw ZCodePlanCatalog.unavailable }
        let config = try ZCodePlanCatalog.loginConfiguration()
        var env = try Self.launchEnvironment(environment, for: instance, installation: installation, setup: account == nil)
        let root = URL(fileURLWithPath: temp).appendingPathComponent("veil-zcode-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        self.account = account
        self.root = root
        do {
            cli = installation.cliBundle
            let file = root.appendingPathComponent("provider_config.json")
            try config.write(to: file, options: .atomic)
            env["ZCODE_PERSONAL_PROVIDER_CONFIG_FILE"] = file.path
            if let account {
                let provider = ZCodePlanCatalog.providerID(for: account)
                guard account == Self.loginTarget(in: environment),
                      catalog.models.contains(where: { $0.promptLoginTarget == account && $0.providerID == provider }) else {
                    throw ZCodePlanCatalog.unavailable
                }
                env["VEIL_ZCODE_PROVIDER"] = provider
                try Self.accountClient.write(to: root.appendingPathComponent("client.mjs"), atomically: true, encoding: .utf8)
                if !servers.isEmpty { try Self.configureMCP(servers, in: root, environment: &env) }
            }
            self.environment = env
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func accountArguments(resume: String? = nil) throws -> [String] {
        var arguments = ["--import", root.appendingPathComponent("client.mjs").absoluteString, cli, "tui",
                         "--mode", "build", "--agent-always-background", "off",
                         "--disallowed-tools", ZCodeAppServer.unsupportedAutomationTools.joined(separator: ",")]
        if let resume {
            guard resume.wholeMatch(of: /sess_[A-Za-z0-9_-]{1,120}/) != nil else {
                throw ProviderFailure(VPErrorCode.providerSessionLost)
            }
            arguments += ["--resume", resume]
        }
        return arguments
    }

    /// Standalone sessions read MCP servers from the user config fallback.
    /// A per-process home prevents another thread from inheriting the MCP bearer.
    private static func configureMCP(_ servers: [SessionMCPServer], in root: URL, environment: inout [String: String]) throws {
        guard let storage = environment["ZCODE_STORAGE_DIR"] else { throw ProviderFailure(VPErrorCode.isolationFailed) }
        let agents = root.appendingPathComponent(".agents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(".zcode").path, withDestinationPath: storage)
        var entries: [String: JSONValue] = [:]
        for server in servers {
            var config = server.config(format: .standard).object ?? [:]
            if server.hostEndpoint != nil { config["timeoutMs"] = 180_000 }
            entries[server.name] = .object(config)
        }
        let document: JSONValue = ["mcpServers": .object(entries)]
        guard FileManager.default.createFile(atPath: agents.appendingPathComponent("mcp.json").path,
                                             contents: try document.serialized(), attributes: [.posixPermissions: 0o600])
        else { throw ProviderFailure(VPErrorCode.isolationFailed) }
        environment["HOME"] = root.path
    }

    /// Create the wrapping key only during explicit setup. Never
    /// rotate or repair it during a probe, a retry or a model invocation.
    /// Publish only complete files and reject redirected or shared paths.
    private static func managedStore(in env: [String: String], create: Bool) throws -> URL {
        guard let directory = receipt(env)?.deletingLastPathComponent(),
              directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let url = directory.appendingPathComponent("zcode-store.key")
        let fail = ProviderFailure(VPErrorCode.isolationFailed, ["driver": "zcode"])
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard errno == ENOENT, loginTarget(in: env) == nil else { throw fail }
            guard create else { return url }
            let temporary = directory.appendingPathComponent(UUID().uuidString)
            let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw fail }
            defer { close(fd); unlink(temporary.path) }
            var random = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw fail }
            let encoded = Data(random).base64EncodedData()
            let n = encoded.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard n == encoded.count, fsync(fd) == 0,
                  renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 || errno == EEXIST,
                  lstat(url.path, &info) == 0 else { throw fail }
        }
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              info.st_nlink == 1, info.st_size == 44 else { throw fail }
        return url
    }
}
