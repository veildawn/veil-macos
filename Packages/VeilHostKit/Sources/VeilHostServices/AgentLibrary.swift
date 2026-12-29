import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

/// Serializes library changes across windows. Only the public catalog, version
/// counters and opaque Keychain references are persisted in host.sqlite.
actor AgentLibrary {
    struct CloudCredentialConfig: Codable, Sendable, Equatable {
        var provider: String
        var region: String
        var projectID: String
        var awsProfile: String
        var endpoint: String
    }

    struct State: Codable {
        enum CodingKeys: String, CodingKey {
            case catalog, keys, revisions, skillRevisions, commands, cloudConfigs, sharedProviders
            case customProviders = "piProviders" // Existing library.v1 databases.
        }

        var catalog = Data()
        var keys: [String: String] = [:]
        var revisions: [String: UInt64] = [:]
        // Older stores include skill edits in revisions. They remain a valid
        // baseline because no live processes survive a host restart.
        var skillRevisions: [String: UInt64]?
        var commands: [String] = []
        var cloudConfigs: [String: CloudCredentialConfig]? = nil
        var customProviders: [String: [ModelProviderBinding]]?
        var sharedProviders: [String: SharedProvider]?
    }
    static let key = "provider.library.v1"
    let environment: AgentEnvironment
    let packages: SkillPackages
    private let store: EngineStore
    private let drivers: DriverRegistry
    private let secrets: any MCPSecretStore
    let skillAccess: SkillGitHubAccess
    var changingSkillToken = false
    var skillMarket: SkillMarket
    private let apiKeys: any SecretVault
    private(set) var state: State
    private(set) var catalog: VPAgentLibrary
    // The isolated home is shared by projects, each of which may enable
    // different skills. A package refresh assigns a new ID even for the same name.
    var projectedSkills: [InstanceID: (ids: [String], generation: UUID)] = [:]

    init(store: EngineStore, environment: AgentEnvironment, drivers: DriverRegistry = DriverRegistry([]),
         secrets: any MCPSecretStore = KeychainMCPSecrets(),
         skillAccess: SkillGitHubAccess = SkillGitHubAccess(vault: InMemorySecretVault()),
         apiKeys: any SecretVault = KeychainSecretVault(service: HostKeychain.provider.service())) throws {
        self.environment = environment
        self.store = store
        self.drivers = drivers
        self.secrets = secrets
        self.skillAccess = skillAccess
        self.skillMarket = SkillMarket(access: skillAccess)
        self.apiKeys = apiKeys
        packages = SkillPackages(root: environment.data.appendingPathComponent(DataDirectory.skills))
        let state = try store.setting(Self.key, as: State.self) ?? State()
        self.state = state
        catalog = try VPAgentLibrary(serializedBytes: state.catalog)
    }

    func isolation(for driver: String) -> AgentIsolation? {
        drivers[driver]?.descriptor.isolation
    }

    func revisions(_ records: [InstanceRecord]) -> [InstanceID: UInt64] {
        Dictionary(uniqueKeysWithValues: records.map { ($0.id, revision($0.id)) })
    }
    func revision(_ id: InstanceID) -> UInt64 {
        max(state.revisions[id.rawValue] ?? 0, state.skillRevisions?[id.rawValue] ?? 0)
    }

    private func apiKeyEntryName(for id: InstanceID, environmentVariable: String? = nil) -> String {
        environmentVariable.map { "\(id.rawValue)/\($0)" } ?? id.rawValue
    }

    func setAPIKey(_ value: String, for id: InstanceID, environmentVariable: String? = nil) throws {
        try apiKeys.set(apiKeyEntryName(for: id, environmentVariable: environmentVariable), value: value)
    }

    func removeAPIKey(for id: InstanceID, environmentVariable: String? = nil) throws {
        try apiKeys.delete(apiKeyEntryName(for: id, environmentVariable: environmentVariable))
    }

    func hasAPIKey(for id: InstanceID, environmentVariable: String? = nil) -> Bool {
        (try? apiKeys.get(apiKeyEntryName(for: id, environmentVariable: environmentVariable)))?.isEmpty == false
    }

    func customProviders(for id: InstanceID) -> [ModelProviderBinding] {
        state.customProviders?[id.rawValue] ?? []
    }

    func hasLinkedProvider(_ id: InstanceID) -> Bool { !linkedProviders(id).isEmpty }

    func linkedProviders(_ id: InstanceID) -> [SharedProvider] {
        (state.sharedProviders ?? [:]).values.filter { $0.instances.contains(id.rawValue) }
            .sorted { $0.provider.id < $1.provider.id }
    }

    /// The URL and saved key must come from the same snapshot. Never pair a
    /// key rotated in another window with a previous endpoint.
    func customProviderPreview(_ record: InstanceRecord, editing target: String) throws -> (UInt64, [ModelProviderBinding], [String: String]) {
        guard let descriptor = drivers[record.driver]?.descriptor, descriptor.supportsCustomModelProviders,
              descriptor.exclusiveProviderAPI == nil else { throw DomainError(VPErrorCode.providerUnsupported) }
        let linked = linkedProviders(record.id)
        guard !linked.contains(where: { $0.provider.id == target }) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
        }
        let env = try variables(record)
        let active = linked.map(\.provider).filter { env[$0.variable] != nil }
        return (revision(record.id), customProviders(for: record.id) + active, env)
    }

    /// Compare revisions so a slow catalog request cannot undo a later edit
    /// or removal. Never store keys in the host database.
    func saveCustomProviders(_ providers: [ModelProviderBinding]?, for id: InstanceID, expectedRevision: UInt64,
                         variable: String, key: String?) throws -> UInt64 {
        guard revision(id) == expectedRevision else { throw DomainError(VPErrorCode.setupAlreadyRunning) }
        var next = state, lib = catalog
        // Native keys change the environment revision but keep the custom catalog intact.
        if let providers {
            var configs = next.customProviders ?? [:]
            let shared = linkedProviders(id).map(\.provider)
            guard !shared.contains(where: { $0.variable == variable }) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            let sharedIDs = Set(shared.map(\.id))
            let local = providers.filter { !sharedIDs.contains($0.id) }
            configs[id.rawValue] = local.isEmpty ? nil : local
            next.customProviders = configs
        }
        lib.revision += 1
        next.catalog = try lib.serializedData()
        next.revisions[id.rawValue] = lib.revision
        let name = apiKeyEntryName(for: id, environmentVariable: variable)
        let old = try apiKeys.get(name)
        if let key, key != old { try apiKeys.set(name, value: key) }
        else if key == nil, old != nil { try apiKeys.delete(name) }
        do { try store.setSetting(Self.key, next) }
        catch {
            if let old { try? apiKeys.set(name, value: old) } else { try? apiKeys.delete(name) }
            throw error
        }
        state = next
        catalog = lib
        return lib.revision
    }

    func setCloudConfig(_ config: CloudCredentialConfig, secret: String?, for id: InstanceID) throws {
        var next = state
        var configs = next.cloudConfigs ?? [:]
        configs[id.rawValue] = config
        next.cloudConfigs = configs
        try store.setSetting(Self.key, next)
        state = next
        let secretKey = "\(id.rawValue)/cloud_secret"
        if let secret, !secret.isEmpty {
            try apiKeys.set(secretKey, value: secret)
        } else if secret == "" {
            try? apiKeys.delete(secretKey)
        }
    }

    func removeCloudConfig(for id: InstanceID) throws {
        var next = state
        next.cloudConfigs?.removeValue(forKey: id.rawValue)
        try store.setSetting(Self.key, next)
        state = next
        try? apiKeys.delete("\(id.rawValue)/cloud_secret")
    }

    func cloudConfig(for id: InstanceID) -> CloudCredentialConfig? {
        state.cloudConfigs?[id.rawValue]
    }

    /// A login or preferences terminal can change native state without
    /// changing any of the public library entries.
    func invalidate(_ id: InstanceID) throws -> UInt64 {
        var next = state, lib = catalog
        lib.revision += 1
        next.revisions[id.rawValue] = lib.revision
        next.catalog = try lib.serializedData()
        try store.setSetting(Self.key, next)
        state = next
        catalog = lib
        return lib.revision
    }

    func removeInstance(_ id: InstanceID) throws {
        projectedSkills[id] = nil
        let raw = id.rawValue
        var next = state, lib = catalog
        var changed = next.revisions.removeValue(forKey: raw) != nil
        if next.skillRevisions?.removeValue(forKey: raw) != nil { changed = true }
        if next.customProviders?.removeValue(forKey: raw) != nil { changed = true }
        for entry in linkedProviders(id) {
            next.sharedProviders?[entry.provider.id]?.instances.remove(raw)
            changed = true
        }
        if next.cloudConfigs?.removeValue(forKey: raw) != nil {
            changed = true
        }
        if lib.environments.contains(where: { $0.instanceID == raw }) {
            lib.environments.removeAll { $0.instanceID == raw }
            changed = true
        }
        for index in lib.skills.indices where lib.skills[index].excludedInstances.contains(raw) {
            lib.skills[index].excludedInstances.removeAll { $0 == raw }
            changed = true
        }
        for index in lib.servers.indices where lib.servers[index].excludedInstances.contains(raw) {
            lib.servers[index].excludedInstances.removeAll { $0 == raw }
            changed = true
        }
        for index in lib.builtinPolicies.indices where lib.builtinPolicies[index].excludedInstances.contains(raw) {
            lib.builtinPolicies[index].excludedInstances.removeAll { $0 == raw }
            changed = true
        }
        lib.builtinPolicies.removeAll { Self.isDefaultBuiltinPolicy($0) }
        if changed {
            lib.revision += 1
            next.catalog = try lib.serializedData()
            try store.setSetting(Self.key, next)
            state = next
            catalog = lib
        }
        environment.remove(id)
        try? apiKeys.delete(id.rawValue)
        let prefix = "\(id.rawValue)/"
        if let names = try? apiKeys.listNames() {
            for name in names where name.hasPrefix(prefix) {
                try? apiKeys.delete(name)
            }
        }
    }

    func removeProject(_ id: ProjectID) throws {
        let raw = id.rawValue
        var next = state, lib = catalog
        var skillsChanged = false
        for index in lib.skills.indices where lib.skills[index].projectOverrides.removeValue(forKey: raw) != nil {
            skillsChanged = true
        }
        var changed = false
        for index in lib.servers.indices where lib.servers[index].projectOverrides.removeValue(forKey: raw) != nil {
            changed = true
        }
        for index in lib.builtinPolicies.indices where lib.builtinPolicies[index].projectOverrides.removeValue(forKey: raw) != nil {
            changed = true
        }
        lib.builtinPolicies.removeAll { Self.isDefaultBuiltinPolicy($0) }
        guard skillsChanged || changed else { return }
        lib.revision += 1
        // Removing a skill override for a deleted project leaves every
        // remaining project's launch configuration intact.
        if changed {
            for instanceID in Set(next.revisions.keys).union((next.skillRevisions ?? [:]).keys) {
                next.revisions[instanceID] = lib.revision
            }
        }
        next.catalog = try lib.serializedData()
        try store.setSetting(Self.key, next)
        state = next
        catalog = lib
    }

    /// The executable may have been replaced after the last passive probe.
    /// Recheck at process boundaries, before releasing any MCP secrets.
    func verifyInstallation(_ record: InstanceRecord) async throws {
        guard let driver = drivers[record.driver], let profile = driver.descriptor.isolation else { return }
        guard let path = record.executablePath, profile.supports(record.version) else {
            throw DomainError(VPErrorCode.isolationUnsupported)
        }
        let env = try variables(record)
        try await driver.verifyInstallation(ProbeContext(instanceID: record.id, environment: env, executablePath: path),
                                            isolation: profile)
    }

    func switchProfile(_ record: InstanceRecord, provider: String?) -> (Bool, Bool, Bool, Bool, Bool, CustomModelProvider?) {
        let env = settings(record)
        let providers = customProviders(for: record.id) + linkedProviders(record.id).map(\.provider)
        return (env.isolated, env.gitConfig, env.sshAgent, env.npmConfig, env.useProxy, providers.first { $0.id == provider }?.config)
    }

    func settings(_ record: InstanceRecord) -> VPAgentEnvironment {
        let id = record.id.rawValue
        let profile = isolation(for: record.driver)
        var row = catalog.environments.first { $0.instanceID == id } ?? VPAgentEnvironment.with {
            guard profile != nil else { return }
            $0.gitConfig = true
            $0.sshAgent = true
            $0.npmConfig = true
        }
        row.instanceID = id
        row.home = environment.home(record.id).path
        if let profile, profile.supports(record.version),
           record.error?.code != VPErrorCode.isolationFailed {
            row.isolated = true
            row.skills = !profile.skillDirectory.isEmpty
            row.http = profile.http
            row.stdio = profile.stdio
        } else {
            row.reason = record.error?.code ?? VPErrorCode.isolationUnsupported
        }
        return row
    }

    func list(_ records: [InstanceRecord]) -> VPAgentLibrary {
        var result = catalog
        let shared = (state.sharedProviders ?? [:]).values.sorted { $0.provider.id < $1.provider.id }
        // Listing the library needs only Keychain metadata, never the secrets.
        let names = shared.contains { $0.provider.usesKey } ? try? Set(apiKeys.listNames()) : nil
        result.sharedProviders = shared.map { $0.summary(keyNames: names) }
        result.environments = environmentsWithSkillImports(records)
        return result
    }

    func isEnabled(_ server: VPMcpServer, forProject projectID: ProjectID?) -> Bool {
        if let pid = projectID?.rawValue, let override = server.projectOverrides[pid] { return override }
        return server.enabled
    }

    private static func isDefaultBuiltinPolicy(_ policy: VPBuiltinMcpPolicy) -> Bool {
        policy.enabled && policy.excludedInstances.isEmpty && policy.projectOverrides.isEmpty
    }

    private func builtinPolicy(for group: VPBuiltinMcpGroup, in data: VPAgentLibrary? = nil) -> VPBuiltinMcpPolicy {
        let source = data ?? catalog
        if let existing = source.builtinPolicies.first(where: { $0.groupID == group.rawValue }) {
            return existing
        }
        return .with {
            $0.groupID = group.rawValue
            $0.enabled = true
        }
    }

    private func isEnabled(_ policy: VPBuiltinMcpPolicy, forProject projectID: ProjectID?) -> Bool {
        if let pid = projectID?.rawValue, let override = policy.projectOverrides[pid] { return override }
        return policy.enabled
    }

    private func isActiveAnywhere(_ policy: VPBuiltinMcpPolicy) -> Bool {
        policy.enabled || policy.projectOverrides.values.contains(true)
    }

    func disabledBuiltinGroups(for record: InstanceRecord, projectID: ProjectID? = nil) -> Set<VPBuiltinMcpGroup> {
        let instanceID = record.id.rawValue
        var disabled: Set<VPBuiltinMcpGroup> = []
        for group in VPBuiltinMcpGroup.allCases {
            let policy = builtinPolicy(for: group)
            if !isEnabled(policy, forProject: projectID) || policy.excludedInstances.contains(instanceID) {
                disabled.insert(group)
            }
        }
        return disabled
    }

    private func isActiveAnywhere(_ skill: VPSkill) -> Bool {
        skill.enabled || skill.projectOverrides.values.contains(true)
    }

    private func isActiveAnywhere(_ server: VPMcpServer) -> Bool {
        server.enabled || server.projectOverrides.values.contains(true)
    }

    func variables(_ record: InstanceRecord, projectID: ProjectID? = nil, projectSkills: Bool = false,
                   preview: SharedChange? = nil) throws -> [String: String] {
        let descriptor = drivers[record.driver]?.descriptor
        let row = settings(record)
        let profile = descriptor?.isolation
        var env = try environment.make(record, isolation: profile, grants: row)
        if row.useProxy, !catalog.proxyURL.isEmpty {
            for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] {
                env[key] = catalog.proxyURL
            }
            if !catalog.proxyURL.hasPrefix("socks5:") { env["NODE_USE_ENV_PROXY"] = "1" }
            env = SessionManager.bypassingProxyForLoopback(env)
        }
        if let required = descriptor?.exclusiveProviderAPI,
           let binding = preview?.entry ?? linkedProviders(record.id).first {
            guard try apiKeys.get(apiKeyEntryName(for: record.id))?.isEmpty != false else {
                throw DomainError(VPErrorCode.providerUnsupported)
            }
            try injectExclusiveProvider(binding, api: required, for: record, preview: preview, into: &env)
        } else if record.authMode == .cloudProvider, let cloud = state.cloudConfigs?[record.id.rawValue] {
            if let flags = descriptor?.cloudProviderSupport?.environmentFlags[cloud.provider] {
                for (k, v) in flags { env[k] = v }
            }
            let baseEnv = environment.base()
            let realHome = baseEnv["HOME"] ?? NSHomeDirectory()
            switch cloud.provider {
            case "bedrock":
                if !cloud.region.isEmpty {
                    env["AWS_REGION"] = cloud.region
                    env["AWS_DEFAULT_REGION"] = cloud.region
                }
                if !cloud.awsProfile.isEmpty {
                    env["AWS_PROFILE"] = cloud.awsProfile
                }
                let defaultCreds = (realHome as NSString).appendingPathComponent(".aws/credentials")
                if let explicit = baseEnv["AWS_SHARED_CREDENTIALS_FILE"], !explicit.isEmpty {
                    env["AWS_SHARED_CREDENTIALS_FILE"] = explicit
                } else if FileManager.default.fileExists(atPath: defaultCreds) {
                    env["AWS_SHARED_CREDENTIALS_FILE"] = defaultCreds
                }
                let defaultConfig = (realHome as NSString).appendingPathComponent(".aws/config")
                if let explicit = baseEnv["AWS_CONFIG_FILE"], !explicit.isEmpty {
                    env["AWS_CONFIG_FILE"] = explicit
                } else if FileManager.default.fileExists(atPath: defaultConfig) {
                    env["AWS_CONFIG_FILE"] = defaultConfig
                }
            case "vertex":
                if !cloud.region.isEmpty {
                    env["CLOUD_ML_REGION"] = cloud.region
                }
                if !cloud.projectID.isEmpty {
                    env["ANTHROPIC_VERTEX_PROJECT_ID"] = cloud.projectID
                    env["GOOGLE_CLOUD_PROJECT"] = cloud.projectID
                }
                if let gac = baseEnv["GOOGLE_APPLICATION_CREDENTIALS"], !gac.isEmpty {
                    env["GOOGLE_APPLICATION_CREDENTIALS"] = gac
                }
            case "azure":
                if !cloud.endpoint.isEmpty {
                    env["AZURE_OPENAI_ENDPOINT"] = cloud.endpoint
                }
                if let secret = try? apiKeys.get("\(record.id.rawValue)/cloud_secret"), !secret.isEmpty {
                    env["AZURE_OPENAI_API_KEY"] = secret
                }
            default:
                break
            }
        } else {
            switch descriptor?.apiKeySupport {
            case let .environmentVariable(varName):
                // A saved key must not override a later browser login.
                if record.authMode == .apiKey, let key = try apiKeys.get(apiKeyEntryName(for: record.id)), !key.isEmpty {
                    env.merge(descriptor?.apiKeyEnvironment ?? [:]) { _, value in value }
                    env[varName] = key
                }
            case let .modelProviders(environmentVariables, _):
                let prefix = "\(record.id.rawValue)/"
                var allowed = Set(environmentVariables.values)
                if descriptor?.supportsCustomModelProviders == true {
                    let providers = customProviders(for: record.id)
                    allowed.formUnion(providers.filter(\.usesKey).map(\.variable))
                    var linked = linkedProviders(record.id)
                    if let preview, let entry = preview.entry {
                        // Use the same ordering as a real launch. Never read the
                        // old credential when replacing a lost Keychain item.
                        guard preview.affected.contains(record.id.rawValue),
                              !providers.contains(where: { $0.id == entry.provider.id }) else {
                            throw DomainError(VPErrorCode.libraryConflict)
                        }
                        linked.removeAll { $0.provider.id == entry.provider.id }
                        linked.append(entry)
                        linked.sort { $0.provider.id < $1.provider.id }
                    }
                    // An absent key disables only that route. Keep its link so
                    // users can repair multiple missing keys one at a time.
                    var active = providers
                    for entry in linked {
                        if entry.provider.usesKey {
                            let key: String?
                            if let preview, preview.entry?.provider.id == entry.provider.id {
                                key = preview.secret
                            } else {
                                key = try entry.savedKey(in: apiKeys)
                            }
                            guard let key, !key.isEmpty else { continue }
                            env[entry.provider.variable] = key
                        }
                        active.append(entry.provider)
                    }
                    try ModelProviderBinding.inject(active, into: &env, driver: record.driver)
                }
                for name in try apiKeys.listNames() where name.hasPrefix(prefix) {
                    let varName = String(name.dropFirst(prefix.count))
                    guard allowed.contains(varName), let key = try apiKeys.get(name), !key.isEmpty else { continue }
                    env[varName] = key
                }
            case .vendorCLILogin, nil:
                break
            }
        }
        if projectSkills, profile != nil { try refreshSkills(record, projectID: projectID, force: true) }
        return env
    }

    /// Isolated environment for host-executed shell commands (`veil_wait_start`,
    /// `veil_window_run`, `veil_secret_exec`). Never injects provider API keys.
    func shellVariables(for record: InstanceRecord?) throws -> [String: String] {
        if let record {
            let row = settings(record)
            let profile = isolation(for: record.driver)
            return try environment.make(record, isolation: profile, grants: row)
        }
        let fallback = InstanceRecord(id: InstanceID("ins_hostshell"), driver: "host", authMode: .vendorCLI,
                                      state: .ready, capabilities: Capabilities(), models: [], createdAt: .distantPast)
        return try environment.make(fallback, isolation: nil, grants: .init())
    }

    func compatServers(for record: InstanceRecord, projectID: ProjectID? = nil) throws -> [CompatServerSpec] {
        let row = settings(record)
        guard row.stdio || row.http else { return [] }
        let active = catalog.servers.filter {
            isEnabled($0, forProject: projectID) && !$0.excludedInstances.contains(row.instanceID) && !$0.compatID.isEmpty
        }
        return try active.map(resolveCompat)
    }

    func test(_ id: String, mcp: HostMCPServer? = nil, observer: any ProcessObserver) async throws -> VPMcpTestResult {
        guard let server = catalog.servers.first(where: { $0.id == id }) else { throw DomainError(VPErrorCode.invalidServer) }
        if !server.compatID.isEmpty {
            guard let mcp else { throw DomainError(VPErrorCode.mcpConnection) }
            let spec = try resolveCompat(server)
            let endpoint = try mcp.issueCompat(spec, thread: nil)
            defer { mcp.revoke(endpoint.token) }
            do {
                let names = try await MCPConnectionTest.tools(endpoint.httpServer(name: server.name), environment: [:], observer: observer)
                return .with { $0.tools = names }
            } catch { throw DomainError(VPErrorCode.mcpConnection) }
        }
        let resolved = try resolve(server)
        let root = environment.data.appendingPathComponent("run/mcp-test/" + UUID().uuidString)
        try AgentEnvironment.directory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let env = ["PATH": AgentEnvironment.searchPath(environment.base()), "HOME": root.path, "TMPDIR": root.path + "/"]
        do {
            let names = try await MCPConnectionTest.tools(resolved, environment: env, observer: observer)
            return .with { $0.tools = names }
        } catch { throw DomainError(VPErrorCode.mcpConnection) }
    }

    func resolve(_ server: VPMcpServer) throws -> SessionMCPServer {
        let fields = try state.keys[server.id].map(secrets.read) ?? [:]
        guard Set(server.secretKeys) == Set(fields.keys) else { throw DomainError(VPErrorCode.secretUnavailable) }
        let transport: SessionMCPServer.Transport = server.url.isEmpty
            ? .stdio(command: server.command, arguments: server.arguments, environment: fields)
            : .http(url: server.url, headers: fields)
        return SessionMCPServer(name: server.name, transport: transport)
    }

    private func resolveCompat(_ server: VPMcpServer) throws -> CompatServerSpec {
        let fields = try state.keys[server.id].map(secrets.read) ?? [:]
        guard Set(server.secretKeys) == Set(fields.keys) else { throw DomainError(VPErrorCode.secretUnavailable) }
        return CompatServerSpec(id: server.id, name: server.name, compatID: server.compatID, options: server.compatOptions, secrets: fields)
    }

    private func validated(_ input: VPMcpServer, old: VPMcpServer?, values: [String: String]) throws -> [String: String] {
        let invalid = DomainError(VPErrorCode.invalidServer)
        let transportCount = [!input.command.isEmpty, !input.url.isEmpty, !input.compatID.isEmpty].filter { $0 }.count
        guard input.name.wholeMatch(of: /[a-zA-Z0-9_-]{1,64}/) != nil, input.name.lowercased() != McpEndpoint.serverName,
              !catalog.servers.contains(where: { $0.id != input.id && $0.name.lowercased() == input.name.lowercased() }),
              transportCount == 1,
              input.arguments.count <= 128, input.arguments.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 8192 }),
              !input.command.contains("\0"), input.command == input.command.trimmingCharacters(in: .whitespacesAndNewlines),
              input.secretKeys.count <= 100, Set(input.secretKeys).isSuperset(of: values.keys)
        else { throw invalid }
        if !input.compatID.isEmpty {
            guard input.arguments.isEmpty,
                  MCPCompatCatalog.validate(compatID: input.compatID, options: input.compatOptions, secretKeys: input.secretKeys) else {
                throw invalid
            }
        } else if input.url.isEmpty {
            guard input.compatOptions.isEmpty,
                  input.command.hasPrefix("/") || input.command.wholeMatch(of: /[a-zA-Z0-9_][a-zA-Z0-9_.+-]*/) != nil,
                  input.command.rangeOfCharacter(from: .newlines) == nil,
                  input.arguments.allSatisfy({ argument in
                      argument.lowercased().firstMatch(of: /(^|\s)(--?)?(api[-_]?key|access[-_]?token|token|password|secret|authorization)([\s=:]|$)/) == nil
                  }) else { throw invalid }
        } else {
            guard input.compatOptions.isEmpty,
                  input.arguments.isEmpty, let components = URLComponents(string: input.url),
                  let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
                  components.fragment == nil, components.query == nil,
                  components.scheme == "https" || (components.scheme == "http" && ["127.0.0.1", "localhost", "[::1]"].contains(host)),
                  Set(input.secretKeys.map { $0.lowercased() }).count == input.secretKeys.count
            else { throw invalid }
        }
        var result = values
        if !Set(input.secretKeys).isSubset(of: values.keys) {
            // Never redirect an already-saved credential to a different recipient.
            guard let old, old.url == input.url, old.command == input.command, old.arguments == input.arguments,
                  old.compatID == input.compatID, old.compatOptions == input.compatOptions,
                  let id = state.keys[input.id] else { throw invalid }
            let previous = try secrets.read(id)
            for key in input.secretKeys where result[key] == nil { result[key] = previous[key] }
        }
        for key in input.secretKeys {
            guard let value = result[key], !value.contains("\0") else { throw invalid }
            if !input.compatID.isEmpty {
                guard key.wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) != nil,
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !value.contains("\r"), !value.contains("\n") else { throw invalid }
            } else if input.url.isEmpty {
                guard key.wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) != nil else { throw invalid }
            } else {
                guard key.wholeMatch(of: /[A-Za-z_0-9-]+/) != nil, !value.contains("\r"), !value.contains("\n"),
                      !["host", "content-length", "connection", "transfer-encoding", "mcp-session-id"].contains(key.lowercased()) else { throw invalid }
            }
        }
        return result
    }

    /// A damaged optional resource must not prevent the host from starting.
    func prepareBundledSkills(records: [InstanceRecord]) async {
        for source in BuiltinSkillPackage.sources {
            do {
                try await installBundledSkills(source: source, records: records)
            } catch {
                Logger(subsystem: "com.veildawn.veil.veild", category: "host")
                    .error("Bundled skill installation failed for \(source, privacy: .public): \(String(describing: error), privacy: .private)")
            }
        }
    }

    func installBundledSkills(source: String, records: [InstanceRecord]) async throws {
        if let current = catalog.skills.first(where: { !$0.builtinVersion.isEmpty && $0.source == source }) {
            // The first-party guide ships with the app. Third-party packages update on request.
            guard source == VeilSkillCreator.source,
                  current.builtinVersion.compare(VeilSkillCreator.bundledVersion, options: .numeric) == .orderedAscending else { return }
        } else if let name = BuiltinSkillPackage.singleSkillName(for: source),
           catalog.skills.contains(where: { $0.name.lowercased() == name }) { return }
        let package = try await BuiltinSkillPackage.bundled(for: source)
        defer { package.discard() }
        _ = try change(.skillPut, request: .with { $0.revision = catalog.revision }, records: records,
                       command: UUID().uuidString, package: package)
    }

    func checkSkillUpdate(id: String) async throws -> VPSkillUpdateInfo {
        guard let skill = catalog.skills.first(where: { $0.id == id }) else { throw DomainError(VPErrorCode.invalidSkill) }
        if !skill.githubURL.isEmpty {
            let snapshot = try await GitHubSkillSource(skill.githubURL, access: skillAccess).snapshot()
            return .with {
                $0.latestVersion = snapshot.revision
                $0.declaredVersion = snapshot.version
            }
        }
        guard !skill.builtinVersion.isEmpty else { throw DomainError(VPErrorCode.invalidSkill) }
        let version = try await BuiltinSkillPackage.latestVersion(for: skill.source, access: skillAccess)
        return .with { $0.latestVersion = version }
    }

    func refreshSkill(_ request: VPLibraryRequest, records: [InstanceRecord], knownProjects: Set<String>,
                      command: String) async throws -> VPAgentLibrary {
        if state.commands.contains(command) { return list(records) }
        guard request.revision == catalog.revision else { throw DomainError(VPErrorCode.libraryConflict) }
        let existing = catalog.skills.first { $0.id == request.id }
        if !request.githubURL.isEmpty || existing?.githubURL.isEmpty == false {
            guard request.importPath.isEmpty, !request.expectedVersion.isEmpty,
                  (request.id.isEmpty && !request.refreshFromSource && !request.githubURL.isEmpty) ||
                  (existing?.githubURL.isEmpty == false && request.refreshFromSource && request.githubURL.isEmpty)
            else { throw DomainError(VPErrorCode.invalidSkill) }
            let source = try GitHubSkillSource(existing?.githubURL ?? request.githubURL, access: skillAccess)
            let snapshot = try await source.snapshot()
            guard snapshot.revision == request.expectedVersion else { throw DomainError(VPErrorCode.libraryConflict) }
            if existing?.githubRevision == snapshot.revision { return list(records) }
            let downloaded = try await source.download(snapshot, selected: existing?.githubFolder ?? request.githubFolder)
            defer { downloaded.discard() }
            return try change(.skillPut, request: request, records: records, knownProjects: knownProjects,
                              command: command, github: downloaded)
        }
        guard let skill = existing, !skill.builtinVersion.isEmpty else {
            return try change(.skillPut, request: request, records: records, knownProjects: knownProjects, command: command)
        }
        guard request.importPath.isEmpty else { throw DomainError(VPErrorCode.invalidSkill) }
        let version = try await checkSkillUpdate(id: skill.id).latestVersion
        guard request.expectedVersion.isEmpty || request.expectedVersion == version else {
            throw DomainError(VPErrorCode.libraryConflict)
        }
        let hasUpdate = BuiltinSkillPackage.isCommitPinned(skill.source)
            ? skill.builtinVersion != version
            : skill.builtinVersion.compare(version, options: .numeric) == .orderedAscending
        guard hasUpdate else { return list(records) }
        let package = try await BuiltinSkillPackage.download(source: skill.source, version: version)
        defer { package.discard() }
        return try change(.skillPut, request: request, records: records, knownProjects: knownProjects,
                          command: command, package: package)
    }

    func change(_ op: VPOperation, request r: VPLibraryRequest, records: [InstanceRecord],
                knownProjects: Set<String>? = nil, command: String, package: BuiltinSkillPackage? = nil,
                github: GitHubSkillSource.Package? = nil) throws -> VPAgentLibrary {
        if state.commands.contains(command) { return list(records) }
        guard r.revision == catalog.revision else { throw DomainError(VPErrorCode.libraryConflict) }
        var next = state, lib = catalog
        var newPackages: [String] = [], oldPackages: [String] = []
        var newKey: String?, oldKey: String?
        var committed = false
        defer {
            for id in committed ? oldPackages : newPackages {
                try? FileManager.default.removeItem(at: packages.root.appendingPathComponent(id))
            }
            if let id = committed ? oldKey : newKey { secrets.remove(id) }
        }
        let profiles = Dictionary(uniqueKeysWithValues: records.compactMap { record in
            isolation(for: record.driver).map { (record.id.rawValue, $0) }
        })
        let ids = Set(profiles.keys)
        func validOverrides(_ overrides: [String: Bool]) -> Bool {
            overrides.keys.allSatisfy { !$0.isEmpty && (knownProjects?.contains($0) ?? true) }
        }
        var affected = ids
        switch op {
        case .agentProxyPut:
            guard r.hasProxyURL, let url = AgentProxy.normalized(r.proxyURL) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "proxy_url"])
            }
            if url == lib.proxyURL { return list(records) }
            lib.proxyURL = url
            affected = Set(lib.environments.filter(\.useProxy).map(\.instanceID))
            if url.isEmpty {
                for index in lib.environments.indices { lib.environments[index].clearUseProxy() }
            }
        case .environmentPut:
            let row = r.environment
            guard ids.contains(row.instanceID) else { throw DomainError(VPErrorCode.providerNotFound) }
            let useProxy = row.hasUseProxy ? row.useProxy : lib.environments.contains { $0.instanceID == row.instanceID && $0.useProxy }
            guard !useProxy || !lib.proxyURL.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "proxy_url"])
            }
            lib.environments.removeAll { $0.instanceID == row.instanceID }
            lib.environments.append(.with {
                if useProxy { $0.useProxy = true }
                $0.instanceID = row.instanceID; $0.gitConfig = row.gitConfig; $0.sshAgent = row.sshAgent; $0.npmConfig = row.npmConfig
            })
            affected = [row.instanceID]
        case .skillPut, .skillDelete:
            let old = lib.skills.first { $0.id == r.id }
            guard (old != nil || package != nil || github != nil || (op == .skillPut && r.id.isEmpty && !r.importPath.isEmpty && !r.refreshFromSource)),
                  ids.isSuperset(of: r.skill.excludedInstances) else { throw DomainError(VPErrorCode.invalidSkill) }
            if let old, !old.builtinVersion.isEmpty {
                guard op == .skillPut, r.importPath.isEmpty, !r.refreshFromSource || package != nil else {
                    throw DomainError(VPErrorCode.invalidSkill)
                }
            }
            if let package {
                guard op == .skillPut, r.id.isEmpty || (old?.source == package.source && old?.builtinVersion.isEmpty == false)
                else { throw DomainError(VPErrorCode.invalidSkill) }
                let previous = lib.skills.filter { !$0.builtinVersion.isEmpty && $0.source == package.source }
                let settings = Dictionary(uniqueKeysWithValues: previous.map { ($0.name, $0) })
                oldPackages = previous.map(\.id)
                lib.skills.removeAll { !$0.builtinVersion.isEmpty && $0.source == package.source }
                let reserved = Set(lib.skills.map { $0.name.lowercased() })
                for folder in package.folders where !reserved.contains(folder.lastPathComponent.lowercased()) {
                    let id = UUID().uuidString
                    var item = try packages.importPackage(folder.path, id: id)
                    newPackages.append(id)
                    guard item.name == folder.lastPathComponent else { throw DomainError(VPErrorCode.invalidSkill) }
                    let prior = settings[item.name]
                    item.source = package.source
                    item.sourcePath = ""
                    item.builtinVersion = package.version
                    item.enabled = prior?.enabled ?? (package.source == VeilSkillCreator.source)
                    item.excludedInstances = prior?.excludedInstances ?? []
                    item.projectOverrides = prior?.projectOverrides ?? [:]
                    lib.skills.append(item)
                }
                if newPackages.isEmpty { throw DomainError(VPErrorCode.invalidSkill) }
                break
            }
            lib.skills.removeAll { $0.id == r.id }
            if op == .skillDelete {
                if let old { oldPackages.append(old.id) }
            } else if github != nil || r.refreshFromSource || !r.importPath.isEmpty {
                let path: String
                if let github {
                    path = github.directory.path
                } else if r.refreshFromSource {
                    guard r.importPath.isEmpty, let old, !old.sourcePath.isEmpty, validOverrides(old.projectOverrides) else {
                        throw DomainError(VPErrorCode.invalidSkill)
                    }
                    path = old.sourcePath
                } else {
                    path = r.importPath
                }
                let id = UUID().uuidString
                var item = try packages.importPackage(path, id: id)
                if let github {
                    item.sourcePath = ""
                    item.source = github.source.repo
                    item.githubURL = github.source.address
                    item.githubFolder = github.folder
                    item.githubRevision = github.snapshot.revision
                    if !github.snapshot.version.isEmpty { item.declaredVersion = github.snapshot.version }
                }
                newPackages.append(id)
                guard !lib.skills.contains(where: { $0.name.lowercased() == item.name.lowercased() }) else { throw DomainError(VPErrorCode.invalidSkill) }
                if let old {
                    item.enabled = old.enabled
                    item.excludedInstances = old.excludedInstances
                    item.projectOverrides = old.projectOverrides
                    oldPackages.append(old.id)
                }
                lib.skills.append(item)
            } else if var item = old {
                guard validOverrides(r.skill.projectOverrides) else { throw DomainError(VPErrorCode.invalidSkill) }
                item.enabled = r.skill.enabled
                item.excludedInstances = r.skill.excludedInstances
                item.projectOverrides = r.skill.projectOverrides
                lib.skills.append(item)
            }
        case .mcpPut, .mcpDelete:
            let old = lib.servers.first { $0.id == r.id }
            guard (old != nil || (op == .mcpPut && r.id.isEmpty)),
                  ids.isSuperset(of: r.server.excludedInstances),
                  (op == .mcpDelete || validOverrides(r.server.projectOverrides)) else {
                throw DomainError(VPErrorCode.invalidServer)
            }
            lib.servers.removeAll { $0.id == r.id }
            oldKey = next.keys.removeValue(forKey: r.id)
            if op == .mcpPut {
                var item = VPMcpServer()
                item.id = old?.id ?? UUID().uuidString
                item.name = r.server.name; item.command = r.server.command; item.arguments = r.server.arguments
                item.url = r.server.url; item.secretKeys = r.server.secretKeys.sorted(); item.enabled = r.server.enabled
                item.excludedInstances = r.server.excludedInstances
                item.compatID = r.server.compatID; item.compatOptions = r.server.compatOptions
                item.projectOverrides = r.server.projectOverrides
                if r.secrets.isEmpty, let old, item.secretKeys == old.secretKeys,
                   item.command == old.command, item.arguments == old.arguments, item.url == old.url, item.name == old.name,
                   item.compatID == old.compatID, item.compatOptions == old.compatOptions {
                    next.keys[item.id] = oldKey
                    oldKey = nil
                } else {
                    let fields = try validated(item, old: old, values: r.secrets)
                    if !fields.isEmpty {
                        let id = UUID().uuidString
                        try secrets.add(fields, id: id)
                        newKey = id
                        next.keys[item.id] = id
                    }
                }
                lib.servers.append(item)
            }
        case .mcpBuiltinPut:
            let incoming = r.builtinPolicy
            guard VPBuiltinMcpGroup(rawValue: incoming.groupID) != nil,
                  ids.isSuperset(of: incoming.excludedInstances),
                  validOverrides(incoming.projectOverrides) else {
                throw DomainError(VPErrorCode.invalidServer)
            }
            lib.builtinPolicies.removeAll { $0.groupID == incoming.groupID }
            let normalized = VPBuiltinMcpPolicy.with {
                $0.groupID = incoming.groupID
                $0.enabled = incoming.enabled
                $0.excludedInstances = Array(Set(incoming.excludedInstances)).sorted()
                $0.projectOverrides = incoming.projectOverrides
            }
            if !Self.isDefaultBuiltinPolicy(normalized) {
                lib.builtinPolicies.append(normalized)
            }
            lib.builtinPolicies.sort { $0.groupID < $1.groupID }
        default: throw DomainError(VPErrorCode.protocolUnknownOp)
        }
        // A fresh catalog includes bundled defaults at revision zero.
        if package == nil || !r.id.isEmpty || lib.revision != 0 { lib.revision += 1 }
        for id in affected {
            guard let profile = profiles[id] else { continue }
            func applies(_ server: VPMcpServer) -> Bool {
                let transportSupported = !server.compatID.isEmpty ? (profile.stdio || profile.http) : (server.url.isEmpty ? profile.stdio : profile.http)
                return isActiveAnywhere(server) && !server.excludedInstances.contains(id) && transportSupported
            }
            func effective(_ data: VPAgentLibrary) -> ([VPSkill], [VPMcpServer], [VPBuiltinMcpPolicy]) {
                let skills = data.skills.filter { isActiveAnywhere($0) && !$0.excludedInstances.contains(id) }.map {
                    var v = $0; v.excludedInstances = []; return v
                }.sorted { $0.id < $1.id }
                let servers = data.servers.filter(applies).map {
                    var v = $0; v.excludedInstances = []; return v
                }.sorted { $0.id < $1.id }
                let builtins = VPBuiltinMcpGroup.allCases.compactMap { group -> VPBuiltinMcpPolicy? in
                    let policy = builtinPolicy(for: group, in: data)
                    guard isActiveAnywhere(policy), !policy.excludedInstances.contains(id) else { return nil }
                    var v = policy; v.excludedInstances = []; return v
                }
                return (skills, servers, builtins)
            }
            if op == .environmentPut || op == .agentProxyPut || effective(lib) != effective(catalog) ||
                (newKey != nil && lib.servers.contains(where: { $0.id == r.id && applies($0) })) {
                if op == .skillPut || op == .skillDelete {
                    if next.skillRevisions == nil { next.skillRevisions = [:] }
                    next.skillRevisions?[id] = lib.revision
                } else {
                    next.revisions[id] = lib.revision
                }
            }
        }
        lib.skills.sort {
            if $0.builtinVersion.isEmpty != $1.builtinVersion.isEmpty { return $0.builtinVersion.isEmpty }
            return $0.name < $1.name
        }
        lib.servers.sort { $0.name < $1.name }
        next.catalog = try lib.serializedData()
        next.commands = Array((state.commands + [command]).suffix(128))
        try store.setSetting(Self.key, next)
        state = next; catalog = lib
        committed = true
        return list(records)
    }
}

extension AgentLibrary {
    func sharedKey(_ entry: SharedProvider) throws -> String {
        guard entry.provider.usesKey else { return "" }
        guard let key = try entry.savedKey(in: apiKeys), !key.isEmpty else { throw DomainError(VPErrorCode.secretUnavailable) }
        return key
    }

    func sharedPreview(_ id: String, needsKey: Bool) throws -> (ModelProviderBinding?, String?) {
        let entry = state.sharedProviders?[id]
        return (entry?.provider, try needsKey ? entry.map(sharedKey) : nil)
    }

    /// Stage the proposal without modifying either the live environments or the vault.
    func prepareSharedChange(_ request: VPSharedProviderChangeRequest, command: String) async throws -> SharedChange? {
        if state.commands.contains(command) { return nil }
        guard request.revision == catalog.revision else { throw DomainError(VPErrorCode.libraryConflict) }
        let id = request.id, instance = request.instanceID
        let original = state.sharedProviders?[id]
        let invalid = DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
        switch request.action {
        case .create, .edit, .models:
            guard (request.action == .create) == (original == nil), request.hasCustom else { throw invalid }
            let key = request.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let saved = try key.isEmpty || request.action == .models ? original.map(sharedKey) : nil
            let (provider, secret) = try await HostContext.prepareCustomProvider(id, input: request.custom, key: key,
                previous: original?.provider, savedKey: saved, modelsOnly: request.action == .models, driver: nil)
            let instances = original?.instances ?? []
            let entry = SharedProvider(provider: provider, instances: instances, keyName: original?.keyName)
            return SharedChange(entry: entry, affected: instances, secret: secret)
        case .link, .unlink:
            guard var entry = original else { throw invalid }
            if request.action == .link {
                guard state.customProviders?[instance]?.contains(where: { $0.id == id }) != true,
                      entry.instances.insert(instance).inserted else { throw invalid }
            } else {
                guard entry.instances.remove(instance) != nil else { throw invalid }
            }
            return SharedChange(entry: entry, affected: [instance], secret: request.action == .link ? try sharedKey(entry) : "")
        case .promote:
            guard original == nil, let provider = state.customProviders?[instance]?.first(where: { $0.id == id }) else { throw invalid }
            let name = apiKeyEntryName(for: InstanceID(instance), environmentVariable: provider.variable)
            let secret = provider.usesKey ? try apiKeys.get(name) ?? "" : ""
            guard !provider.usesKey || !secret.isEmpty else { throw DomainError(VPErrorCode.secretUnavailable) }
            return SharedChange(entry: SharedProvider(provider: provider, instances: [instance]), affected: [instance],
                                secret: secret, promotedKey: name)
        case .delete:
            guard let original, original.instances.isEmpty else { throw invalid }
            return SharedChange(entry: nil, affected: [])
        default:
            throw invalid
        }
    }

    /// Rotate to a fresh key reference before committing. A failed write can
    /// never pair the old endpoint with a new secret, even across a restart.
    func commitSharedChange(_ change: SharedChange, request: VPSharedProviderChangeRequest, command: String) throws -> UInt64 {
        guard request.revision == catalog.revision else { throw DomainError(VPErrorCode.libraryConflict) }
        var next = state, lib = catalog, entries = state.sharedProviders ?? [:]
        let oldKey = entries[request.id]?.keyName
        var entry = change.entry
        if request.action == .promote {
            next.customProviders?[request.instanceID]?.removeAll { $0.id == request.id }
        }
        lib.revision += 1
        next.catalog = try lib.serializedData()
        next.commands = Array((state.commands + [command]).suffix(128))
        for id in change.affected { next.revisions[id] = lib.revision }
        if entry?.provider.usesKey == true, oldKey == nil || (request.action == .edit && !request.apiKey.isEmpty) {
            let name = "shared/\(UUID())"
            try apiKeys.set(name, value: change.secret)
            entry?.keyName = name
        }
        entries[request.id] = entry
        next.sharedProviders = entries
        do { try store.setSetting(Self.key, next) }
        catch {
            if let name = entry?.keyName, name != oldKey { try? apiKeys.delete(name) }
            throw error
        }
        state = next
        catalog = lib
        if let oldKey, oldKey != entry?.keyName { try? apiKeys.delete(oldKey) }
        if let name = change.promotedKey { try? apiKeys.delete(name) }
        return lib.revision
    }
}
