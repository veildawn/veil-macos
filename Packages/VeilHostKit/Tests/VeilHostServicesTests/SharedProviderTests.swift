import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
@testable import VeilHostServices

/// Only catalog and conversation fixtures should hit the integration test's loopback servers.
let verifiedFixture: UsageHTTPFetch = { request in
    switch request.url?.lastPathComponent {
    case "models":
        if request.url?.host == "generativelanguage.googleapis.com" {
            return (200, Data(#"{"models":[{"name":"models/demo"}]}"#.utf8))
        }
        return (200, Data(#"{"data":[{"id":"demo"}]}"#.utf8))
    case "messages":
        return (200, Data("data: {\"type\":\"message_start\",\"message\":{\"type\":\"message\",\"role\":\"assistant\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n".utf8))
    case "completions":
        return (200, Data(#"{"choices":[{"message":{"role":"assistant"},"finish_reason":"length"}]}"#.utf8))
    case "responses":
        return (200, Data(#"{"object":"response","status":"completed","output":[]}"#.utf8))
    default: throw URLError(.badURL)
    }
}

@Suite struct SharedProviderTests {
    @Test func existingInstanceCatalogSurvivesUpgrade() async throws {
        let config = CustomModelProvider(baseURL: "https://example.org/v1", api: "openai-completions", manualModelIDs: ["m"])
        let binding = try await ModelProviderBinding.prepare(id: "veil-legacy", config: config, key: "fixture", manualOnly: true)
        var state = AgentLibrary.State()
        state.customProviders = ["existing": [binding]]
        let data = try JSONEncoder().encode(state)
        let saved = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(saved["piProviders"] != nil && saved["customProviders"] == nil)
        #expect(!String(decoding: data, as: UTF8.self).contains("fixture"))
        let restored = try JSONDecoder().decode(AgentLibrary.State.self, from: data)
        #expect(restored.customProviders?["existing"] == [binding])
        #expect(restored.customProviders?["existing"]?.first?.variable == "VEIL_PI_VEIL_LEGACY_API_KEY")
    }

    private let target = "veil-example"
    private let variable = "VEIL_PI_VEIL_EXAMPLE_API_KEY"

    private func createRequest() -> VPSharedProviderChangeRequest {
        .with {
            $0.action = .create
            $0.id = target
            $0.custom.api = "openai-completions"
            $0.custom.baseURL = "http://127.0.0.1:12345/v1"
            $0.custom.manualOnly = true
            $0.custom.manualModelIds = ["demo"]
            $0.apiKey = "fixture-token"
        }
    }

    @Test func allEnteredAddressesMustPassBeforeSavingOrReplacingTheKey() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = InMemorySecretVault()
        let calls = OSAllocatedUnfairLock(initialState: Set<String>())
        let reject = OSAllocatedUnfairLock(initialState: "responses")
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: nil,
                                            worktreesRoot: root.appendingPathComponent("worktrees").path,
                                            scratchRoot: root.appendingPathComponent("scratch").path, drivers: [PiDriver()],
                                            resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        config.apiKeyVault = vault
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.providerVerificationFetch = { request in
            let url = try #require(request.url)
            _ = calls.withLock { $0.insert(url.absoluteString) }
            if url.lastPathComponent == reject.withLock({ $0 }) { return (401, Data()) }
            return try await verifiedFixture(request)
        }
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        let library = host.context.library
        var request = createRequest()
        request.custom.api = ""
        request.custom.baseURL = ""
        let addresses = ["openai-completions": "https://chat.example/v1/chat/completions",
                         "openai-responses": "https://codex.example/gateway/v1/responses",
                         "anthropic-messages": "https://claude.example/proxy/v1/messages"]
        request.custom.apiBaseUrls = addresses
        request.revision = await library.list([]).revision
        do {
            _ = try await host.context.changeSharedProvider(request, command: UUID().uuidString)
            Issue.record("Invalid Responses endpoint was accepted")
        } catch let error as DomainError {
            #expect(error.args["api"] == "openai-responses")
        }
        #expect(calls.withLock { $0 } == Set(addresses.values))
        #expect(try vault.listNames().isEmpty)
        #expect(await library.list([]).sharedProviders.isEmpty)

        reject.withLock { $0 = "" }
        let created = try await host.context.changeSharedProvider(request, command: UUID().uuidString)
        let saved = try #require(created.sharedProviders.first?.option.custom)
        #expect(saved.apiBaseUrls == ["openai-completions": "https://chat.example/v1",
                                      "openai-responses": "https://codex.example/gateway/v1",
                                      "anthropic-messages": "https://claude.example/proxy/v1"])
        let savedProvider = try #require(try await library.sharedPreview(target, needsKey: false).0)
        let restored = try JSONDecoder().decode(PiCustomProvider.self, from: JSONEncoder().encode(savedProvider))
        #expect(try restored.forBinding(nil).config.baseURL == "https://chat.example/v1")
        #expect(try restored.forBinding("openai-responses").config.baseURL == "https://codex.example/gateway/v1")
        #expect(try restored.forBinding("anthropic-messages").config.baseURL == "https://claude.example/proxy/v1")
        request.action = .edit
        request.revision = created.revision
        request.apiKey = ""
        request.custom.apiBaseUrls["anthropic-messages"] = "https://changed.example"
        calls.withLock { $0.removeAll() }
        await #expect(throws: DomainError.self) {
            try await host.context.changeSharedProvider(request, command: UUID().uuidString)
        }
        await #expect(throws: DomainError.self) {
            try await host.context.previewCatalog(.with {
                $0.id = target; $0.editing = true; $0.apiBaseUrls = request.custom.apiBaseUrls
            })
        }
        #expect(calls.withLock { $0.isEmpty })
        reject.withLock { $0 = "messages" }
        request.apiKey = "replacement"
        await #expect(throws: DomainError.self) {
            try await host.context.changeSharedProvider(request, command: UUID().uuidString)
        }
        let (unchanged, key) = try await library.sharedPreview(target, needsKey: true)
        #expect(unchanged == savedProvider)
        #expect(key == "fixture-token")
        #expect(await library.list([]).revision == created.revision)
        calls.withLock { $0.removeAll() }
        request.custom.apiBaseUrls = ["openai-responses": "https://codex.example/gateway/v1"]
        let edited = try await host.context.changeSharedProvider(request, command: UUID().uuidString)
        #expect(edited.sharedProviders.first?.option.custom.availableAPIs == ["openai-responses"])
        #expect(calls.withLock { $0 } == ["https://codex.example/gateway/v1/responses"])
    }

    @Test func oneKeyBindsThreeVerifiedRoutesAcrossRestarts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = InMemorySecretVault()
        let drivers: [any ProviderDriver] = [PiDriver(), CodexDriver(), ClaudeDriver()]
        let paths = OSAllocatedUnfairLock(initialState: [String]())
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: nil,
                                            worktreesRoot: root.appendingPathComponent("worktrees").path,
                                            scratchRoot: root.appendingPathComponent("scratch").path, drivers: drivers,
                                            resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        config.apiKeyVault = vault
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.providerVerificationFetch = { request in
            let url = try #require(request.url)
            #expect(url.host == "open.bigmodel.cn")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
            paths.withLock { $0.append(url.path) }
            return try await verifiedFixture(request)
        }
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        let library = host.context.library
        var request = createRequest()
        request.custom.api = ""
        request.custom.baseURL = "https://open.bigmodel.cn/api/coding/paas/v4"
        request.custom.requiredApi = VPCustomModelProvider.responsesAPI
        request.revision = await library.list([]).revision
        let created = try await host.context.changeSharedProvider(request, command: UUID().uuidString)
        let entry = try #require(created.sharedProviders.first)
        #expect(entry.option.custom.availableAPIs == ["openai-completions", "openai-responses", "anthropic-messages"])
        #expect(try vault.listNames().count == 1)
        request.action = .models
        request.revision = created.revision
        request.apiKey = ""
        request.custom.models = [.with { $0.id = "demo"; $0.contextWindow = 4096 }]
        let edited = try await host.context.changeSharedProvider(request, command: UUID().uuidString)
        #expect(edited.sharedProviders.first?.option.custom.supportedApis == entry.option.custom.supportedApis)
        #expect(paths.withLock { $0.sorted() } == ["/api/anthropic/v1/messages", "/api/coding/paas/v4/chat/completions", "/api/v1/responses"])

        // Stage isolated instances directly so this also runs without any vendor CLI installed.
        var revision = edited.revision
        let records = drivers.map { driver in
            var caps = Capabilities()
            caps.supportsCustomModelProviders = true
            caps.exclusiveProviderAPI = driver.descriptor.exclusiveProviderAPI
            return InstanceRecord(id: .make(), driver: driver.kind, authMode: .vendorCLI, state: .notLoggedIn,
                                  capabilities: caps, models: [], version: AgentIsolation.profiles[driver.kind]?.version)
        }
        for record in records {
            #expect(entry.option.custom.canLink(to: VPMap.instance(record).capabilities))
            let link = VPSharedProviderChangeRequest.with {
                $0.id = target; $0.revision = revision; $0.action = .link; $0.instanceID = record.id.rawValue
            }
            let command = UUID().uuidString
            let proposal = try #require(try await library.prepareSharedChange(link, command: command))
            _ = try await library.variables(record, preview: proposal)
            revision = try await library.commitSharedChange(proposal, request: link, command: command)
        }
        let reopened = try AgentLibrary(store: host.context.store, environment: AgentEnvironment(data: root, base: { [:] }),
                                        drivers: DriverRegistry(drivers), apiKeys: vault)
        let expected = ["pi": ("openai-completions", "/api/coding/paas/v4"),
                        "codex": ("openai-responses", "/api/v1"), "claude": ("anthropic-messages", "/api/anthropic/v1")]
        for record in records {
            let env = try await reopened.variables(record)
            #expect(env[variable] == "fixture-token")
            let json = try #require(env[PiCustomProvider.catalogVariable])
            #expect(!json.contains("fixture-token"))
            let provider = try #require(try JSONDecoder().decode([PiCustomProvider].self, from: Data(json.utf8)).first)
            let route = try #require(expected[record.driver])
            #expect(provider.config.api == route.0)
            #expect(provider.config.baseURL == "https://open.bigmodel.cn" + route.1)
            #expect(provider.config.anthropicBearer == (record.driver == "claude"))
            #expect(provider.config.models.first?.contextWindow == 4096)
        }
    }

    @Test func aDifferentInferencePathDoesNotChangeTheSavedKeyDestination() async throws {
        var input = createRequest().custom
        input.api = ""
        input.baseURL = "https://example.org/proxy"
        let (prepared, key) = try await HostContext.prepareCustomProvider(target, input: input, key: "fixture",
            previous: nil, savedKey: nil, modelsOnly: false, driver: nil)
        let saved = try await prepared.detectingAPIs(key: key, shared: true) { request in
            guard request.url?.path == "/proxy/v1/messages" else { return (404, Data()) }
            return try await verifiedFixture(request)
        }
        let restored = try JSONDecoder().decode(PiCustomProvider.self, from: JSONEncoder().encode(saved))
        #expect(restored.config.baseURL == "https://example.org/proxy/v1")
        #expect(VPMap.modelProvider(restored.option, modelIDs: restored.modelIDs).custom.baseURL == input.baseURL)
        let (_, reused) = try await HostContext.prepareCustomProvider(target, input: input, key: "",
            previous: restored, savedKey: key, modelsOnly: false, driver: nil)
        #expect(reused == key)
        input.baseURL = "https://example.org/other"
        await #expect(throws: DomainError.self) {
            try await HostContext.prepareCustomProvider(target, input: input, key: "",
                previous: restored, savedKey: key, modelsOnly: false, driver: nil)
        }
    }

    @Test func keyVerificationPrecedesSavingUnlinkedPresetsAndRotation() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = InMemorySecretVault()
        let paths = OSAllocatedUnfairLock(initialState: [String]())
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: nil,
                                            worktreesRoot: root.appendingPathComponent("worktrees").path,
                                            scratchRoot: root.appendingPathComponent("scratch").path, drivers: [PiDriver()],
                                            resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        config.apiKeyVault = vault
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.providerVerificationFetch = { request in
            paths.withLock { $0.append(request.url?.path ?? "") }
            let token = request.value(forHTTPHeaderField: "Authorization")
            if token == "Bearer rejected" { return (401, Data()) }
            if token == "Bearer timeout" { throw URLError(.timedOut) }
            if token == "Bearer public-list" { return (200, Data(#"{"data":[{"id":"demo"}]}"#.utf8)) }
            #expect(token == "Bearer fixture-token")
            return try await verifiedFixture(request)
        }
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        let (server, app) = InMemoryTransport.pair()
        host.serve(server)
        let client = VPClient(transport: app)
        _ = try await client.handshake(kind: .macApp, appVersion: "test")
        defer { client.close() }
        var library = try await client.call(.environmentList, VPLibraryRequest())
        for (api, base, path) in [(VPCustomModelProvider.messagesAPI, "/api/coding", "/v1/messages"),
                                  ("openai-completions", "/api/coding/v3", "/chat/completions"),
                                  ("openai-responses", "/api/coding/v3", "/responses")] {
            var request = createRequest()
            request.revision = library.revision
            request.id = "veil-" + api
            request.custom.baseURL = "https://ark.cn-beijing.volces.com" + base
            request.custom.api = api
            request.custom.anthropicBearer = true
            let original = try vault.listNames()
            request.apiKey = "rejected"
            await #expect(throws: VPRemoteError.self) { try await client.call(.sharedProviderChange, request) }
            #expect(try vault.listNames() == original)
            #expect(try await client.call(.environmentList, VPLibraryRequest()) == library)
            request.apiKey = "fixture-token"
            library = try await client.call(.sharedProviderChange, request)
            request.action = .edit
            request.revision = library.revision
            let names = try vault.listNames()
            for invalid in ["rejected", "public-list", "timeout"] {
                request.apiKey = invalid
                await #expect(throws: VPRemoteError.self) { try await client.call(.sharedProviderChange, request) }
                #expect(try vault.listNames() == names)
                #expect(try await client.call(.environmentList, VPLibraryRequest()) == library)
                let (_, saved) = try await host.context.library.sharedPreview(request.id, needsKey: true)
                #expect(saved == "fixture-token")
            }
            request.action = .models
            request.apiKey = ""
            library = try await client.call(.sharedProviderChange, request)
            let actual = paths.withLock { values in defer { values.removeAll() }; return values }
            #expect(actual == Array(repeating: base + path, count: 5))
        }
    }

    @Test func sharedQuotaUsesTheSavedKeyWithoutAnInstance() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let vault = InMemorySecretVault()
        let environment = AgentEnvironment(data: root, base: { ["PATH": "/usr/bin:/bin"] })
        let library = try AgentLibrary(store: store, environment: environment, drivers: DriverRegistry([PiDriver()]), apiKeys: vault)
        var request = createRequest()
        request.custom.baseURL = "https://api.deepseek.com/v1"
        for key in ["fixture-token", "replacement"] {
            request.apiKey = key
            let command = UUID().uuidString
            let proposal = try #require(try await library.prepareSharedChange(request, command: command))
            request.revision = try await library.commitSharedChange(proposal, request: request, command: command)
            let (kind, saved) = try await library.sharedQuotaCredentials(target)
            #expect(kind == .deepseekAPI)
            #expect(saved == key)
            request.action = .edit
        }
        await #expect(throws: DomainError.self) { try await library.sharedQuotaCredentials("veil-other") }
        for name in try vault.listNames() { try vault.delete(name) }
        await #expect(throws: DomainError(VPErrorCode.secretUnavailable)) {
            try await library.sharedQuotaCredentials(target)
        }
    }

    @Test func modelProtocolsSurvivePreviewSaveAndParameterEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hits = OSAllocatedUnfairLock(initialState: [String]())
        let endpoint = try LoopbackHTTPServer { request in
            hits.withLock { $0.append(request.path) }
            return .text(200, #"""
                {"data":[{"id":"a","api":{"messages":{}}},{"id":"b","api":{"responses":{}}},
                 {"id":"c","api":{"chat-completions":{},"messages":{}}},{"id":"d","api":{"generate-content":{}}}]}
                """#, type: "application/json")
        }
        defer { endpoint.stop() }
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: nil,
            worktreesRoot: root.appendingPathComponent("worktrees").path, scratchRoot: root.appendingPathComponent("scratch").path,
            drivers: [PiDriver()], resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        config.apiKeyVault = InMemorySecretVault()
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.providerVerificationFetch = { request in
            let url = try #require(request.url)
            let body = try JSONValue.parse(try #require(request.httpBody))
            let model = try #require(body["model"]?.string)
            hits.withLock { $0.append(url.path + " " + model) }
            return try await verifiedFixture(request)
        }
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        let preview = VPProviderCatalogPreviewRequest.with {
            $0.id = target
            $0.baseURL = "http://127.0.0.1:\(endpoint.port)"
            $0.apiKey = "fixture-token"
        }
        let catalog = try await host.context.previewCatalog(preview)
        #expect(catalog.modelApis["d"]?.apis == [])
        var request = createRequest()
        request.revision = await host.context.library.list([]).revision
        request.custom.api = ""
        request.custom.baseURL = preview.baseURL
        request.custom.manualModelIds = ["a", "b", "c"]
        request.custom.modelApis = catalog.modelApis.filter { $0.key != "d" }
        request.custom.modelApiOverrides = ["c": "openai-completions"]
        let saved = try await host.context.changeSharedProvider(request, command: UUID().uuidString)
        request.action = .models
        request.revision = saved.revision
        request.custom = .with { $0.models = [.with { $0.id = "a"; $0.contextWindow = 8192 }] }
        let edited = try await host.context.changeSharedProvider(request, command: UUID().uuidString)
        let entry = try #require(edited.sharedProviders.first)
        #expect(entry.option.custom.modelApiOverrides == ["c": "openai-completions"])
        #expect(entry.option.custom.apis(for: "a") == ["anthropic-messages"])
        #expect(entry.option.custom.apis(for: "b") == ["openai-responses"])
        #expect(entry.option.custom.apis(for: "c") == ["openai-completions"])
        #expect(entry.option.custom.automaticRoutes)
        #expect(hits.withLock { $0.sorted() } == ["/v1/chat/completions c", "/v1/messages a", "/v1/models", "/v1/responses b"])
        let (restored, _) = try await host.context.library.sharedPreview(target, needsKey: false)
        let provider = try #require(restored)
        #expect(try provider.forBinding("openai-responses").modelIDs == ["b"])
        #expect(try provider.forBinding("anthropic-messages").modelIDs == ["a"])
    }

    // The mapped address reaches the same fixture but is outside the provider's
    // keyless localhost list. Exercise HTTP discovery on both validation paths.
    @Test(arguments: ["127.0.0.1", "[::ffff:127.0.0.1]"])
    func previewThenSaveOnlyReviewedModels(address: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hits = OSAllocatedUnfairLock(initialState: 0)
        let endpoint = try LoopbackHTTPServer { request in
            hits.withLock { $0 += 1 }
            guard request.path == "/v1/models", request.headers["authorization"] == "Bearer fixture-token" else {
                return .text(401, "unauthorized")
            }
            return .text(200, #"{"data":[{"id":"gpt-5.5"},{"id":"demo"},{"id":"demo"}]}"#, type: "application/json")
        }
        defer { endpoint.stop() }
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: nil,
                                            worktreesRoot: root.appendingPathComponent("worktrees").path,
                                            scratchRoot: root.appendingPathComponent("scratch").path, drivers: [PiDriver()],
                                            resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        config.apiKeyVault = InMemorySecretVault()
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.providerVerificationFetch = verifiedFixture
        let host = try await VeilHost.start(config)
        do {
            let (server, app) = InMemoryTransport.pair()
            host.serve(server)
            let client = VPClient(transport: app)
            _ = try await client.handshake(kind: .macApp, appVersion: "test")
            defer { client.close() }
            let before: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
            var preview = VPProviderCatalogPreviewRequest.with {
                $0.id = target
                $0.baseURL = "http://\(address):\(endpoint.port)"
                $0.apiKey = "fixture-token"
            }
            let catalog = try await client.call(.providerCatalogPreview, preview)
            #expect(catalog.modelIds == ["gpt-5.5", "demo"])
            #expect(catalog.presets.map(\.settings.id) == ["gpt-5.5"])
            let after: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
            #expect(after.revision == before.revision && after.sharedProviders.isEmpty)
            var save = createRequest()
            save.revision = before.revision
            save.custom.api = ""
            save.custom.baseURL = preview.baseURL
            save.custom.manualModelIds = ["gpt-5.5"]
            save.custom.editedModelIds = ["gpt-5.5"]
            save.custom.models = [.with { $0.id = "gpt-5.5"; $0.contextWindow = 64000 }]
            let saved = try await client.call(.sharedProviderChange, save)
            #expect(saved.sharedProviders.first?.modelIds == ["gpt-5.5"])
            #expect(saved.sharedProviders.first?.option.custom.supportedApis.count == 3)
            #expect(saved.sharedProviders.first?.option.custom.models.first?.contextWindow == 64000)
            save.revision = saved.revision
            save.action = .edit
            save.custom.models = []
            let restored = try await client.call(.sharedProviderChange, save)
            #expect(restored.sharedProviders.first?.option.custom.models.isEmpty == true)
            #expect(hits.withLock { $0 } == 1)
            preview.editing = true
            preview.apiKey = ""
            #expect(try await client.call(.providerCatalogPreview, preview) == catalog)
            preview.baseURL += "/changed"
            await #expect(throws: VPRemoteError.self) { try await client.call(.providerCatalogPreview, preview) }
            preview.manualIds = ["gpt-5.5", "demo"]
            #expect(try await client.call(.providerCatalogPreview, preview) == catalog)
            #expect(hits.withLock { $0 } == 2)

            // The instance route must not reuse a shared credential with the same ID.
            let providers = try await client.call(.providerList)
            preview.instanceID = try #require(providers.providers.first?.id)
            preview.manualIds = []
            preview.baseURL = save.custom.baseURL
            await #expect(throws: VPRemoteError.self) { try await client.call(.providerCatalogPreview, preview) }
            #expect(hits.withLock { $0 } == 2)
            preview.editing = false
            preview.apiKey = "fixture-token"
            #expect(try await client.call(.providerCatalogPreview, preview) == catalog)
            #expect(hits.withLock { $0 } == 3)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test func certificatePreferenceSurvivesStorageAndEditing() async throws {
        var input = createRequest().custom
        input.baseURL = "https://gateway.example.com"
        input.skipCertificateVerification = true
        let (saved, _) = try await HostContext.prepareCustomProvider(target, input: input, key: "fixture",
            previous: nil, savedKey: nil, modelsOnly: false, driver: "pi")
        let restored = try JSONDecoder().decode(PiCustomProvider.self, from: JSONEncoder().encode(saved))
        var edit = VPMap.modelProvider(restored.option, modelIDs: restored.modelIDs).custom
        #expect(edit.skipCertificateVerification)
        edit.skipCertificateVerification = false
        let (verified, _) = try await HostContext.prepareCustomProvider(target, input: edit, key: "",
            previous: restored, savedKey: "fixture", modelsOnly: false, driver: "pi")
        #expect(!verified.config.skipCertificateVerification)
    }

    @Test func updatingOneModelPreservesSiblingAndConnection() async throws {
        var connection = createRequest().custom
        connection.manualModelIds = ["gpt-5.5", "demo"]
        connection.models = [.with { $0.id = "demo"; $0.contextWindow = 8192 }]
        let (provider, _) = try await HostContext.prepareCustomProvider(target, input: connection, key: "fixture",
            previous: nil, savedKey: nil, modelsOnly: false, driver: "pi")
        let option = VPMap.modelProvider(provider.option, modelIDs: provider.modelIDs)
        #expect(option.custom.supportsModelSettingsTarget)
        #expect(option.custom.presets.map(\.source) == ["gpt-5.5"])
        func save(_ request: VPCustomModelProvider, to previous: PiCustomProvider) async throws -> PiCustomProvider {
            let (result, key) = try await HostContext.prepareCustomProvider(target, input: request, key: "",
                previous: previous, savedKey: "fixture", modelsOnly: true, driver: "pi")
            #expect(key == "fixture")
            return result
        }
        var request = VPCustomModelProvider()
        request.modelSettingsTarget = "gpt-5.5"
        request.models = connection.models
        await #expect(throws: DomainError.self) { try await save(request, to: provider) }
        request.models = [.with { $0.id = "gpt-5.5"; $0.contextWindow = 32000 }]
        let updated = try await save(request, to: provider)
        #expect(updated.config.models.map(\.contextWindow) == [8192, 32000])
        connection.models = []
        let (refreshed, _) = try await HostContext.prepareCustomProvider(target, input: connection, key: "",
            previous: updated, savedKey: "fixture", modelsOnly: false, driver: "pi")
        #expect(refreshed.config.models == updated.config.models)
        request.models = []
        #expect(try await save(request, to: refreshed) == provider)
        request.modelSettingsTarget = "unknown"
        await #expect(throws: DomainError.self) { try await save(request, to: provider) }
    }

    @Test func probeDistinguishesKeychainFailureFromUnsafeHome() async throws {
        struct LockedVault: SecretVault {
            func listNames() throws -> [String] { throw DomainError(VPErrorCode.secretUnavailable) }
            func get(_ name: String) throws -> String? { throw DomainError(VPErrorCode.secretUnavailable) }
            func set(_ name: String, value: String) throws { throw DomainError(VPErrorCode.secretUnavailable) }
            func delete(_ name: String) throws { throw DomainError(VPErrorCode.secretUnavailable) }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let environment = AgentEnvironment(data: root, base: { ["PATH": "/usr/bin:/bin"] })
        let driver = PiDriver()
        let library = try AgentLibrary(store: store, environment: environment, drivers: DriverRegistry([driver]), apiKeys: LockedVault())
        let record = InstanceRecord(id: .make(), driver: driver.kind, authMode: .vendorCLI, state: .ready,
                                    capabilities: .init(), models: [])
        let locked = await HostContext.isolatedProbe(driver, record, library)
        #expect(locked.error?.code == VPErrorCode.secretUnavailable)
        let home = environment.home(record.id)
        try FileManager.default.removeItem(at: home)
        try FileManager.default.createSymbolicLink(at: home, withDestinationURL: root)
        let unsafe = await HostContext.isolatedProbe(driver, record, library)
        #expect(unsafe.error?.code == VPErrorCode.isolationFailed)
    }

    @Test func missingSharedKeysCanBeRestoredIndependently() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let vault = InMemorySecretVault()
        let environment = AgentEnvironment(data: root, base: { ["PATH": "/usr/bin:/bin"] })
        let drivers = DriverRegistry([PiDriver(), DSHDriver(), OpenCodeDriver()])
        let library = try AgentLibrary(store: store, environment: environment, drivers: drivers, apiKeys: vault)
        let records = ["pi", "dsh", "opencode"].map {
            InstanceRecord(id: .make(), driver: $0, authMode: .vendorCLI, state: .ready,
                           capabilities: .init(), models: [], version: AgentIsolation.profiles[$0]?.version)
        }
        func change(_ input: VPSharedProviderChangeRequest) async throws {
            var request = input
            request.revision = await library.list(records).revision
            let command = UUID().uuidString
            let proposal = try #require(try await library.prepareSharedChange(request, command: command))
            if request.action == .edit {
                for record in records {
                    let env = try await library.variables(record, preview: proposal)
                    #expect(env[variable] == "replacement")
                    #expect(env["VEIL_PI_CUSTOM_CATALOG"]?.contains("veil-second") == false)
                }
            }
            _ = try await library.commitSharedChange(proposal, request: request, command: command)
        }
        for id in [target, "veil-second"] {
            var request = createRequest()
            request.id = id
            try await change(request)
            for record in records {
                try await change(.with { $0.id = id; $0.action = .link; $0.instanceID = record.id.rawValue })
            }
        }
        for name in try vault.listNames() { try vault.delete(name) }
        let missing = await library.list(records).sharedProviders
        #expect(missing.count == 2)
        #expect(missing.allSatisfy { $0.apiKeyMissing && $0.instanceIds.count == 3 })
        for record in records {
            let env = try await library.variables(record)
            #expect(env[PiCustomProvider.catalogVariable] == nil)
            #expect(env[variable] == nil)
        }
        await #expect(throws: DomainError(VPErrorCode.secretUnavailable)) {
            _ = try await library.sharedPreview(target, needsKey: true)
        }
        var edit = createRequest()
        edit.action = .edit
        edit.apiKey = "replacement"
        try await change(edit)
        let repaired = await library.list(records).sharedProviders
        #expect(repaired.filter(\.apiKeyMissing).map(\.option.id) == ["veil-second"])
        for record in records {
            let (_, providers, env) = try await library.customProviderPreview(record, editing: "veil-local")
            #expect(providers.map(\.id) == [target])
            #expect(env[variable] == "replacement")
            #expect(env["VEIL_PI_VEIL_SECOND_API_KEY"] == nil)
        }
    }

    @Test func persistentLinksKeyRotationIsolationAndPromotion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let vault = InMemorySecretVault()
        let environment = AgentEnvironment(data: root, base: { ["PATH": "/usr/bin:/bin"] })
        let drivers = DriverRegistry([PiDriver(), DSHDriver(), OpenCodeDriver()])
        func open() throws -> AgentLibrary {
            try AgentLibrary(store: store, environment: environment, drivers: drivers, apiKeys: vault)
        }
        let library = try open()
        func instance(_ driver: String) -> InstanceRecord {
            InstanceRecord(id: .make(), driver: driver, authMode: .vendorCLI, state: .ready,
                           capabilities: .init(), models: [], version: AgentIsolation.profiles[driver]?.version)
        }
        let pi = instance("pi"), dsh = instance("dsh"), other = instance("pi")
        let openCode = instance("opencode")
        let records = [pi, dsh, openCode, other]
        func change(_ request: VPSharedProviderChangeRequest) async throws {
            let command = UUID().uuidString
            let proposal = try #require(try await library.prepareSharedChange(request, command: command))
            _ = try await library.commitSharedChange(proposal, request: request, command: command)
        }
        func action(_ action: VPSharedProviderChangeRequest.Action, _ record: InstanceRecord) async -> VPSharedProviderChangeRequest {
            let revision = await library.list(records).revision
            return .with {
                $0.revision = revision
                $0.id = target
                $0.instanceID = record.id.rawValue
                $0.action = action
            }
        }
        try await change(createRequest())
        let stale = await action(.link, dsh)
        let proposal = try #require(try await library.prepareSharedChange(stale, command: "stale"))
        try await change(await action(.link, pi))
        await #expect(throws: DomainError.self) {
            _ = try await library.commitSharedChange(proposal, request: stale, command: "stale")
        }
        await #expect(throws: DomainError.self) { try await change(stale) }
        try await change(await action(.link, dsh))
        try await change(await action(.link, openCode))
        let reload = try open()
        for record in [pi, dsh, openCode] {
            let env = try await reload.variables(record)
            #expect(env[variable] == "fixture-token")
            #expect(env["VEIL_PI_CUSTOM_CATALOG"]?.contains("demo") == true)
            #expect(try await reload.shellVariables(for: record)[variable] == nil)
        }
        #expect(try await reload.variables(other)[variable] == nil)
        #expect(try vault.listNames().count == 1)
        #expect(!String(describing: await library.list(records)).contains("fixture-token"))
        let stored = try #require(try store.setting(AgentLibrary.key, as: AgentLibrary.State.self))
        #expect(try JSONEncoder().encode(stored).range(of: Data("fixture-token".utf8)) == nil)
        await #expect(throws: DomainError.self) { try await change(await action(.delete, pi)) }
        await #expect(throws: DomainError.self) { _ = try await library.customProviderPreview(pi, editing: target) }
        var edit = createRequest()
        edit.action = .edit
        edit.revision = await library.list(records).revision
        edit.custom.baseURL = "https://api.example.com/v1"
        edit.apiKey = ""
        await #expect(throws: DomainError.self) { try await change(edit) }
        edit.apiKey = "fixture-new"
        let replacement = try #require(try await library.prepareSharedChange(edit, command: "preview"))
        #expect(try await library.variables(pi, preview: replacement)[variable] == "fixture-new")
        #expect(try await library.variables(pi)[variable] == "fixture-token")
        try await change(edit)
        #expect(try vault.listNames().count == 1)
        for record in [pi, dsh, openCode] {
            #expect(try await library.variables(record)[variable] == "fixture-new")
        }
        try await change(await action(.unlink, openCode))
        #expect(try await library.variables(openCode)[variable] == nil)
        try await change(await action(.unlink, dsh))
        #expect(try await library.variables(dsh)[variable] == nil)
        #expect(try await library.variables(pi)[variable] == "fixture-new")
        try await library.removeInstance(pi.id)
        #expect(await library.list(records).sharedProviders.first?.instanceIds.isEmpty == true)
        try await change(await action(.delete, dsh))
        #expect(try vault.listNames().isEmpty)

        let local = try await PiCustomProvider.prepare(id: target, config: .init(baseURL: edit.custom.baseURL,
            api: edit.custom.api, manualModelIDs: ["local"]), key: "fixture-local", manualOnly: true)
        _ = try await library.saveCustomProviders([local], for: other.id, expectedRevision: 0, variable: variable, key: "fixture-local")
        try await change(await action(.promote, other))
        #expect(await library.customProviders(for: other.id).isEmpty)
        #expect(try vault.get(other.id.rawValue + "/" + variable) == nil)
        #expect(try await library.variables(other)[variable] == "fixture-local")
        #expect(await library.list(records).sharedProviders.first?.modelIds == ["local"])
    }

    private func loseSharedKeyAndProbe(_ vault: InMemorySecretVault, host: VeilHost, client: VPClient) async throws {
        let key = try #require(try vault.listNames().first)
        try vault.delete(key)
        try await host.probeProviders()
        let library = try await client.call(.environmentList, VPLibraryRequest())
        let entry = try #require(library.sharedProviders.first)
        #expect(entry.apiKeyMissing)
        let list = try await client.call(.providerList)
        for id in entry.instanceIds {
            let record = try #require(list.providers.first { $0.id == id })
            #expect(record.state != .error)
            #expect(!record.version.isEmpty)
            #expect(record.capabilities.supportsCustomModelProviders)
            #expect(!record.models.contains { $0.providerID == target })
        }
    }

    @Test func claudeBindingRejectsOtherProtocolsAndNativeCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let vault = InMemorySecretVault()
        let library = try AgentLibrary(store: store, environment: AgentEnvironment(data: root, base: { ["PATH": "/usr/bin:/bin"] }),
                                       drivers: DriverRegistry([ClaudeDriver()]), apiKeys: vault)
        var caps = ClaudeDriver.capabilities
        caps.supportsCustomModelProviders = true
        let empty = InstanceRecord(id: .make(), driver: "claude", authMode: .vendorCLI,
                                   state: .notLoggedIn, capabilities: caps, models: [])
        let wire = VPMap.instance(empty).capabilities
        #expect(wire.bindingAPI == VPCustomModelProvider.messagesAPI)
        #expect(!wire.exclusiveResponsesProvider)
        var revision: UInt64 = 0
        for api in ["openai-completions", "openai-responses", VPCustomModelProvider.messagesAPI] {
            var request = createRequest()
            request.id = "veil-" + api
            request.custom.api = api
            request.custom.manualModelIds = ["claude-demo"]
            request.revision = revision
            let command = UUID().uuidString
            let create = try #require(try await library.prepareSharedChange(request, command: command))
            revision = try await library.commitSharedChange(create, request: request, command: command)
            let link = VPSharedProviderChangeRequest.with {
                $0.id = request.id; $0.action = .link; $0.instanceID = empty.id.rawValue; $0.revision = revision
            }
            let proposed = try #require(try await library.prepareSharedChange(link, command: "link"))
            if api != VPCustomModelProvider.messagesAPI {
                #expect(!request.custom.canLink(to: wire))
                await #expect(throws: DomainError.self) { try await library.variables(empty, preview: proposed) }
                continue
            }
            #expect(request.custom.canLink(to: wire))
            for mutate: (inout InstanceRecord) -> Void in [
                { $0.nativeLoginObserved = nil }, { $0.nativeLoginObserved = true }, { $0.authMode = .apiKey },
                { $0.state = .ready }, { $0.cloudProvider = "bedrock" }, { $0.account = AccountInfo(kind: "oauth") }
            ] {
                var occupied = empty
                mutate(&occupied)
                #expect(!VPMap.instance(occupied).capabilities.supportsCustomModelProviders)
                await #expect(throws: DomainError.self) { try await library.variables(occupied, preview: proposed) }
            }
            let preview = try await library.variables(empty, preview: proposed)
            for name in ["NO_PROXY", "no_proxy"] {
                #expect(preview[name]?.split(separator: ",").contains("127.0.0.1") == true)
            }
            #expect(preview["ANTHROPIC_API_KEY"] == nil)
            #expect(preview["VEIL_PI_VEIL_ANTHROPIC_MESSAGES_API_KEY"] == "fixture-token")
            #expect(try await library.variables(empty)["VEIL_PI_VEIL_ANTHROPIC_MESSAGES_API_KEY"] == nil)
            revision = try await library.commitSharedChange(proposed, request: link, command: "link")
            var edit = request
            edit.action = .edit; edit.revision = revision; edit.apiKey = ""
            let unchanged = try #require(try await library.prepareSharedChange(edit, command: "edit"))
            #expect(unchanged.secret == "fixture-token")
            edit.custom.anthropicBearer = true
            let changed = try #require(try await library.prepareSharedChange(edit, command: "edit"))
            #expect(changed.entry?.provider.config.anthropicBearer == true)
            var unlink = link
            unlink.action = .unlink; unlink.revision = revision
            let removal = try #require(try await library.prepareSharedChange(unlink, command: "unlink"))
            _ = try await library.commitSharedChange(removal, request: unlink, command: "unlink")
            #expect(try await library.variables(empty)["VEIL_PI_VEIL_ANTHROPIC_MESSAGES_API_KEY"] == nil)
        }
    }

    @Test func codexBindingRequiresConfirmedEmptyInstance() throws {
        var caps = CodexDriver.capabilities
        caps.supportsCustomModelProviders = true
        let empty = InstanceRecord(id: .make(), driver: "codex", authMode: .vendorCLI,
                                   state: .notLoggedIn, capabilities: caps, models: [])
        #expect(VPMap.instance(empty).capabilities.supportsCustomModelProviders)
        for mutate: (inout InstanceRecord) -> Void in [
            { $0.nativeLoginObserved = nil }, { $0.nativeLoginObserved = true },
            { $0.state = .loggingIn }, { $0.state = .ready }, { $0.authMode = .apiKey },
            { $0.cloudProvider = "azure" }, { $0.account = AccountInfo(kind: "chatgpt") },
            { $0.models = [.init(id: "old")] }, { $0.capabilities.supportsCustomModelProviders = false }
        ] {
            var occupied = empty
            mutate(&occupied)
            #expect(!VPMap.instance(occupied).capabilities.supportsCustomModelProviders)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_CODEX"] == "1"), arguments: [false, true])
    func codexBindsOnlyBeforeFirstLoginThroughRPC(legacy: Bool) async throws {
        try await exerciseExclusiveBinding(driver: CodexDriver(), api: "openai-responses", legacy: legacy)
    }

    private struct FixtureClaude: ProviderDriver {
        let executable: String
        let kind = "claude"
        let descriptor = ClaudeDriver.descriptor
        func probe(_ context: ProbeContext) async -> ProbeResult {
            var context = context
            context.executablePath = executable
            return await ClaudeDriver().probe(context)
        }

        func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
            var context = context
            context.executablePath = executable
            return await ClaudeDriver().harvestCatalog(context)
        }

        func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
            try await ClaudeDriver().openSession(request)
        }
    }

    @Test(arguments: [false, true], [false, true]) func claudeBindingThroughRPC(automatic: Bool, legacy: Bool) async throws {
        let executable = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: executable) }
        let script = #"""
        #!/bin/sh
        case "$1" in
          --version) echo '2.1.340 (Claude Code)' ;;
          auth) echo '{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}'; exit 1 ;;
          -p) test "$ANTHROPIC_BASE_URL" = "https://ark.cn-beijing.volces.com/api/coding" || exit 2
              test -n "$ANTHROPIC_AUTH_TOKEN" || exit 3
              read -r request
              id=$(printf '%s' "$request" | sed -E 's/.*"request_id" *: *"([^"]+)".*/\1/')
              echo '{"type":"control_response","response":{"subtype":"success","request_id":"'"$id"'","response":{"models":[{"value":"native"}]}}}'
              ;;
          *) exit 4 ;;
        esac
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try await exerciseExclusiveBinding(driver: FixtureClaude(executable: executable.path),
                                           api: VPCustomModelProvider.messagesAPI, legacy: legacy, automatic: automatic)
    }

    private func seedLegacyInstances(_ config: VeilHost.Configuration, driver: any ProviderDriver) async throws -> InstanceID {
        let store = try EngineStore(path: DataDirectory(config.dataDirectory).path(DataDirectory.database))
        let processor = try CommandProcessor(store: store, config: EngineConfig(worktreesRoot: config.worktreesRoot,
            scratchRoot: config.scratchRoot), bootID: "legacy", effects: nil)
        var first = InstanceRecord(id: .make(), driver: driver.kind, authMode: .vendorCLI, state: .loggingIn,
                                   capabilities: Capabilities(), models: [], isDefault: true)
        first.nativeLoginObserved = nil
        var used = first
        used.id = .make()
        used.isDefault = false
        used.state = .ready
        try await processor.submit(.upsertInstances([first, used]))
        // Both now look signed out. Only the second instance ever completed a login.
        first.state = .notLoggedIn
        first.capabilities.exclusiveProviderAPI = driver.descriptor.exclusiveProviderAPI
        first.capabilities.supportsCustomModelProviders = true
        used.state = .notLoggedIn
        try await processor.submit(.upsertInstances([first, used]))
        return first.id
    }

    private func exerciseExclusiveBinding(driver: any ProviderDriver, api: String, legacy: Bool, automatic: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = InMemorySecretVault()
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: nil,
                                            worktreesRoot: root.appendingPathComponent("worktrees").path,
                                            scratchRoot: root.appendingPathComponent("scratch").path, drivers: [driver],
                                            resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        config.apiKeyVault = vault
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.providerVerificationFetch = { request in
            if request.url?.lastPathComponent == "messages",
               request.value(forHTTPHeaderField: "Authorization") == "Bearer chat-only" ||
               request.value(forHTTPHeaderField: "x-api-key") == "chat-only" {
                return (403, Data())
            }
            return try await verifiedFixture(request)
        }
        let legacyID = legacy ? try await seedLegacyInstances(config, driver: driver) : nil
        let host = try await VeilHost.start(config)
        do {
            if let legacyID {
                let cached = try #require(await host.context.instanceMap()[legacyID])
                #expect(!cached.canBindExclusiveProvider)
            }
            try await host.probeProviders()
            let (server, app) = InMemoryTransport.pair()
            host.serve(server)
            let client = VPClient(transport: app)
            _ = try await client.handshake(kind: .macApp, appVersion: "test")
            defer { client.close() }
            let list = try await client.call(.providerList)
            let instance = try #require(list.providers.first { $0.driver == driver.kind && $0.isDefault })
            let id = InstanceID(instance.id)
            if let legacyID {
                #expect(id == legacyID)
                let other = try #require(list.providers.first { !$0.isDefault })
                #expect(other.state == .notLoggedIn)
                #expect(!other.capabilities.supportsCustomModelProviders)
                let saved = try host.context.store.instances()
                #expect(saved.first { $0.id == id }?.nativeLoginObserved == false)
                #expect(saved.first { $0.id.rawValue == other.id }?.nativeLoginObserved == true)
            }
            try #require(instance.state == .notLoggedIn)
            try #require(instance.capabilities.supportsCustomModelProviders)
            var library = try await client.call(.environmentList, VPLibraryRequest())
            var request = createRequest()
            request.revision = library.revision
            library = try await client.call(.sharedProviderChange, request)
            var link = VPSharedProviderChangeRequest.with {
                $0.action = .link
                $0.id = target
                $0.instanceID = instance.id
                $0.revision = library.revision
            }
            await #expect(throws: VPRemoteError.self) { try await client.call(.sharedProviderChange, link) }
            request.action = .edit
            request.custom.api = automatic ? "" : api
            if api == VPCustomModelProvider.messagesAPI {
                request.custom.baseURL = "https://ark.cn-beijing.volces.com/api/coding" + (automatic ? "/v3" : "")
                request.custom.anthropicBearer = !automatic
            }
            request.custom.manualModelIds = ["demo", "team/reasoner"]
            request.revision = library.revision
            library = try await client.call(.sharedProviderChange, request)
            link.revision = library.revision
            library = try await client.call(.sharedProviderChange, link)
            #expect(library.sharedProviders.first?.instanceIds == [instance.id])
            try await host.probeProviders()
            let record = try #require(await host.context.instanceMap()[id])
            #expect(record.state.isRunnable)
            #expect(record.models.map(\.id) == ["demo", "team/reasoner"])
            #expect(record.models.allSatisfy { $0.providerID == target })
            let env = try await host.context.library.variables(record)
            #expect(env[variable] == "fixture-token")
            let selection = ModelSelection(instance: id, model: "team/reasoner")
            let session = try await driver.openSession(SessionRequest(
                threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: root.path,
                selection: selection, runtimeMode: .supervised, environment: env, executablePath: record.executablePath))
            await session.close()
            let key = VPProviderAPIKeyPutRequest.with { $0.instanceID = instance.id; $0.apiKey = "fixture-token" }
            await #expect(throws: VPRemoteError.self) { try await client.call(.providerAPIKeyPut, key) }
            let cloud = VPProviderCloudConfigPutRequest.with {
                $0.instanceID = instance.id
                $0.cloudProvider = api == "openai-responses" ? "azure" : "bedrock"
                $0.endpoint = "https://example.com"
            }
            await #expect(throws: VPRemoteError.self) { try await client.call(.providerCloudConfigPut, cloud) }
            request.revision = library.revision
            if automatic {
                request.apiKey = "chat-only"
                request.custom.supportedApis = [api]
            } else {
                request.custom.api = "openai-completions"
            }
            await #expect(throws: VPRemoteError.self) { try await client.call(.sharedProviderChange, request) }
            #expect(try await host.context.library.variables(record)[variable] == "fixture-token")
            for name in try vault.listNames() { try vault.delete(name) }
            try await host.probeProviders()
            let disabled = try #require(await host.context.instanceMap()[id])
            #expect(!disabled.state.isRunnable)
            #expect(VPMap.instance(disabled).capabilities.bindingAPI == api)
            #expect(disabled.models.isEmpty)
            request.custom.api = automatic ? "" : api
            request.custom.manualModelIds = ["replacement"]
            request.apiKey = "rotated-fixture-token"
            library = try await client.call(.sharedProviderChange, request)
            let restored = try #require(await host.context.instanceMap()[id])
            #expect(restored.models.map(\.id) == ["replacement"])
            #expect(try await host.context.library.variables(restored)[variable] == "rotated-fixture-token")
            request.id = "veil-other"
            request.action = .create
            request.revision = library.revision
            library = try await client.call(.sharedProviderChange, request)
            link.revision = library.revision
            link.id = request.id
            await #expect(throws: VPRemoteError.self) { try await client.call(.sharedProviderChange, link) }
            link.id = target
            link.action = .unlink
            library = try await client.call(.sharedProviderChange, link)
            let empty = try #require(await host.context.instanceMap()[id])
            #expect(empty.canBindExclusiveProvider)
            #expect(try await host.context.library.variables(empty)[variable] == nil)

            // Simulate a login followed by logout and another successful empty probe.
            var signedIn = empty
            signedIn.state = .ready
            signedIn.account = AccountInfo(kind: "oauth")
            try await host.context.processor.submit(.updateInstances([signedIn]))
            try await host.probeProviders()
            let loggedOut = try #require(await host.context.instanceMap()[id])
            #expect(loggedOut.state == .notLoggedIn)
            #expect(loggedOut.nativeLoginObserved == true)
            let stored = try #require(try host.context.store.instances().first { $0.id == id })
            #expect(stored.nativeLoginObserved == true)
            link.revision = library.revision
            link.action = .link
            await #expect(throws: VPRemoteError.self) { try await client.call(.sharedProviderChange, link) }
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_OPENCODE"] == "1"))
    func openCodeLinksEditsAndUnlinksThroughRPC() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: nil,
                                            worktreesRoot: root.appendingPathComponent("worktrees").path,
                                            scratchRoot: root.appendingPathComponent("scratch").path, drivers: [OpenCodeDriver()],
                                            resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        let vault = InMemorySecretVault()
        config.apiKeyVault = vault
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.providerVerificationFetch = verifiedFixture
        let host = try await VeilHost.start(config)
        do {
            try await host.probeProviders()
            let (server, app) = InMemoryTransport.pair()
            host.serve(server)
            let client = VPClient(transport: app)
            _ = try await client.handshake(kind: .macApp, appVersion: "test")
            defer { client.close() }
            let list = try await client.call(.providerList)
            let instance = try #require(list.providers.first { $0.driver == "opencode" })
            #expect(instance.capabilities.supportsCustomModelProviders)
            var library = try await client.call(.environmentList, VPLibraryRequest())
            var request = createRequest()
            request.revision = library.revision
            library = try await client.call(.sharedProviderChange, request)
            request = .with {
                $0.action = .link
                $0.id = target
                $0.instanceID = instance.id
                $0.revision = library.revision
            }
            library = try await client.call(.sharedProviderChange, request)
            #expect(library.sharedProviders.first?.instanceIds == [instance.id])
            let linked = try await client.call(.providerList)
            #expect(linked.providers.first?.models.contains { $0.id == target + "/demo" } == true)
            try await loseSharedKeyAndProbe(vault, host: host, client: client)
            var edit = createRequest()
            edit.action = .edit
            edit.revision = library.revision
            edit.custom.api = "openai-responses"
            edit.custom.manualModelIds = ["team/reasoner"]
            edit.custom.models = [.with { $0.id = "team/reasoner"; $0.efforts = ["off", "high"] }]
            library = try await client.call(.sharedProviderChange, edit)
            let updated = try await client.call(.providerList)
            let record = try #require(updated.providers.first { $0.id == instance.id })
            let models = record.models.filter { $0.providerID == target }
            #expect(models.map(\.id) == [target + "/team/reasoner"])
            #expect(models.first?.efforts.contains("high") == true)
            #expect(record.capabilities.modelProviders.first { $0.id == target }?.custom.api == "openai-responses")
            request.action = .unlink
            request.revision = library.revision
            library = try await client.call(.sharedProviderChange, request)
            #expect(library.sharedProviders.first?.instanceIds.isEmpty == true)
            let after = try await client.call(.providerList)
            let unlinked = try #require(after.providers.first { $0.id == instance.id })
            #expect(!unlinked.models.contains { $0.providerID == target })
            #expect(!unlinked.capabilities.modelProviders.contains { $0.id == target })
            #expect(unlinked.capabilities.modelProviders.contains { $0.id == "openai" })
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_PI"] == "1"
                   && ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_DSH"] == "1"))
    func realAdaptersShareOneCatalogThroughRPC() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sent = OSAllocatedUnfairLock(initialState: [String]())
        let endpoint = try LoopbackHTTPServer { req in
            guard req.path == "/v1/chat/completions", let body = try? JSONValue.parse(req.body) else {
                return .text(404, "unexpected route")
            }
            sent.withLock { $0.append(body["reasoning_effort"]?.string ?? "") }
            let event = #"{"id":"fixture","object":"chat.completion.chunk","created":1,"model":"updated","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":null}]}"#
            let stop = #"{"id":"fixture","object":"chat.completion.chunk","created":1,"model":"updated","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
            return .text(200, "data: \(event)\n\ndata: \(stop)\n\ndata: [DONE]\n\n", type: "text/event-stream")
        }
        defer { endpoint.stop() }
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: nil,
                                            worktreesRoot: root.appendingPathComponent("worktrees").path,
                                            scratchRoot: root.appendingPathComponent("scratch").path, drivers: [PiDriver(), DSHDriver()],
                                            resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        let vault = InMemorySecretVault()
        config.apiKeyVault = vault
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.providerVerificationFetch = verifiedFixture
        let host = try await VeilHost.start(config)
        do {
            try await host.probeProviders()
            let (server, app) = InMemoryTransport.pair()
            host.serve(server)
            let client = VPClient(transport: app)
            _ = try await client.handshake(kind: .macApp, appVersion: "test")
            defer { client.close() }
            let list: VPProviderListResponse = try await client.call(.providerList)
            let pi = try #require(list.providers.first { $0.driver == "pi" })
            let dsh = try #require(list.providers.first { $0.driver == "dsh" })
            var library: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
            var request = createRequest()
            request.custom.baseURL = "http://127.0.0.1:\(endpoint.port)/v1"
            request.revision = library.revision
            library = try await client.call(.sharedProviderChange, request)
            for instance in [pi, dsh] {
                request = .with {
                    $0.action = .link
                    $0.id = target
                    $0.instanceID = instance.id
                    $0.revision = library.revision
                }
                library = try await client.call(.sharedProviderChange, request)
            }
            #expect(Set(library.sharedProviders.first?.instanceIds ?? []) == [pi.id, dsh.id])
            try await loseSharedKeyAndProbe(vault, host: host, client: client)
            request = createRequest()
            request.custom.baseURL = "http://127.0.0.1:\(endpoint.port)/v1"
            request.revision = library.revision
            request.action = .edit
            request.custom.manualModelIds = ["updated", "alibaba/qwen3.8-flash"]
            library = try await client.call(.sharedProviderChange, request)
            #expect(library.sharedProviders.first?.apiKeyMissing == false)
            request.apiKey = ""
            request.action = .models
            request.custom.modelSettingsTarget = "updated"
            request.revision = library.revision
            request.custom.models = [.with {
                $0.id = "updated"
                $0.imageInput = true
                $0.efforts = ["off", "low", "high"]
                $0.effortNames = ["high": "深度推理"]
                $0.effortValues = ["high": "deep"]
            }]
            library = try await client.call(.sharedProviderChange, request)
            #expect(library.sharedProviders.first?.option.custom.models.first?.effortNames["high"] == "深度推理")
            let updated: VPProviderListResponse = try await client.call(.providerList)
            for provider in updated.providers where [pi.id, dsh.id].contains(provider.id) {
                #expect(provider.models.contains { $0.providerID == target && $0.id.contains("updated") })
                let model = try #require(provider.capabilities.modelProviders.first { $0.id == target }?.custom.models.first)
                #expect(model.imageInput && model.effortNames["high"] == "深度推理" && model.effortValues["high"] == "deep")
                let automatic = try #require(provider.models.first { $0.providerID == target && $0.id.contains("qwen3.8-flash") })
                #expect(automatic.efforts == ["low", "medium", "xhigh"])
                let route = try #require(provider.models.first { $0.providerID == target && $0.id.contains("updated") })
                try #require(route.efforts.contains("high"))
                let id = InstanceID(provider.id)
                let record = try #require(await host.context.instanceMap()[id])
                let driver = try #require(host.context.drivers[record.driver])
                let selection = ModelSelection(instance: id, model: route.id, options: [VPSelectionOption.effort: "high"])
                let env = try await host.context.library.variables(record)
                let session = try await driver.openSession(SessionRequest(
                    threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: root.path,
                    selection: selection, runtimeMode: .supervised, environment: env, executablePath: record.executablePath))
                sent.withLock { $0.removeAll() }
                try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "Hello")],
                                                      selection: selection, runtimeMode: .supervised))
                for await message in session.events {
                    if case .turnCompleted = message.event { break }
                }
                await session.close()
                #expect(sent.withLock { $0 } == ["deep"], "Expected mapped effort for \(provider.driver)")
            }
            request.action = .unlink
            request.revision = library.revision
            request.instanceID = pi.id
            library = try await client.call(.sharedProviderChange, request)
            #expect(library.sharedProviders.first?.instanceIds == [dsh.id])
            let after: VPProviderListResponse = try await client.call(.providerList)
            #expect(after.providers.first { $0.id == pi.id }?.models.isEmpty == true)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test func mappingResolvesCustomDisplayNamesHistoricalSlugsAndOfficialFlags() {
        var customOption = ModelProviderOption(id: "veil-my-gw", displayName: "veil-my-gw")
        customOption.custom = CustomModelProvider(baseURL: "https://example.com/v1", api: "openai-completions", manualModelIDs: ["m1"])
        var namedOption = ModelProviderOption(id: "veil-team", displayName: "veil-team")
        namedOption.custom = CustomModelProvider(baseURL: "https://team.example.com/v1", api: "openai-completions", manualModelIDs: ["m2"], displayName: "Team Router")
        let officialOption = ModelProviderOption(id: "opencode", displayName: "OpenCode Zen", isOfficial: true)
        let builtinOption = ModelProviderOption(id: "deepseek", displayName: "DeepSeek")

        var caps = Capabilities()
        caps.modelProviders = [customOption, namedOption, officialOption, builtinOption]
        let record = InstanceRecord(
            id: InstanceID("pin_test"),
            driver: "opencode",
            authMode: .apiKey,
            state: .ready,
            capabilities: caps,
            models: [
                ModelInfo(id: "veil-my-gw/m1", providerID: "veil-my-gw", providerName: "veil-my-gw"),
                ModelInfo(id: "veil-team/m2", providerID: "veil-team", providerName: "veil-team"),
                ModelInfo(id: "opencode/zen", providerID: "opencode", providerName: "OpenCode"),
                ModelInfo(id: "deepseek/r1", providerID: "deepseek", providerName: "deepseek"),
            ]
        )
        let mapped = VPMap.instance(record)
        #expect(mapped.capabilities.modelProviders.map(\.displayName) == ["My-gw", "Team Router", "OpenCode Zen", "DeepSeek"])
        #expect(mapped.capabilities.modelProviders.map(\.isOfficial) == [false, false, true, false])
        #expect(mapped.models.map(\.providerName) == ["My-gw", "Team Router", "OpenCode", "DeepSeek"])

        let mobile = MobileRemoteGateway.mobileProvider(record)
        #expect(mobile.models.map(\.providerName) == ["My-gw", "Team Router", "OpenCode", "DeepSeek"])
    }
}
