import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct ProviderDiscoveryTests {
    @Test func errorsCarryOnlyTheActualInstanceDriver() async throws {
        let config = CustomModelProvider(baseURL: "https://example.org/v1", api: "openai-completions", manualModelIDs: ["m"])
        let binding = try await ModelProviderBinding.prepare(id: "veil-test", config: config, key: "fixture", manualOnly: true)
        for driver in [nil, "dsh", "opencode", "codex"] as [String?] {
            do {
                try await binding.verifyConnection(key: "fixture", driver: driver) { _ in throw URLError(.notConnectedToInternet) }
                Issue.record("Expected transport failure")
            } catch let error as DomainError {
                #expect(error.args["reason"] == "verification_network")
                #expect(error.args["driver"] == driver)
            }
        }
    }

    private let key = "fixture-key"
    private let baseURL = "https://example.org/proxy/v1"

    private func mixedProvider() async throws -> PiCustomProvider {
        let base = "https://opencode.ai/inference/go/openai/v1"
        let config = CustomModelProvider(baseURL: base, api: "openai-completions", manualModelIDs: [])
        let catalog = try await PiCustomProvider.discoverCatalog(id: "veil-example", config: config, key: key,
            driver: nil, shared: true, preferBearer: false) { request in
                #expect(request.url?.absoluteString == base + "/models")
                return (200, Data(#"""
                    {"data":[
                      {"id":"a","type":"chat","api":{"messages":{"base_url":"https://untrusted.invalid","sdk":{"opencodeai":"evil"}}}},
                      {"id":"other","type":"chat","api":{"generate-content":{},"interactions":{}}},
                      {"id":"org/b","api":{"responses":{}}},
                      {"id":"c","api":{"chat-completions":{}}},
                      {"id":"dual","api":{"messages":{},"chat-completions":{}}},
                      {"id":"image","type":"image","api":{"responses":{}}}
                    ]}
                    """#.utf8))
            }
        #expect(catalog.modelIDs == ["a", "other", "org/b", "c", "dual"])
        #expect(catalog.config.modelAPIs["dual"] == ["openai-completions", "anthropic-messages"])
        #expect(catalog.config.modelAPIs["other"] == [])
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let saved = try await catalog.detectingAPIs(key: key, shared: true) { request in
            let url = try #require(request.url)
            #expect(url.host == "opencode.ai")
            let body = try JSONValue.parse(try #require(request.httpBody))
            let model = try #require(body["model"]?.string)
            calls.withLock { $0.append(url.path + " " + model) }
            switch url.lastPathComponent {
            case "messages":
                return (200, Data("data: {\"type\":\"message_start\",\"message\":{\"type\":\"message\",\"role\":\"assistant\"}}\n\ndata: {\"type\":\"message_stop\"}\n".utf8))
            case "responses":
                return (200, Data(#"{"object":"response","status":"completed","output":[]}"#.utf8))
            default:
                return (200, Data(#"{"choices":[{"message":{"role":"assistant"},"finish_reason":"length"}]}"#.utf8))
            }
        }
        #expect(calls.withLock { $0.sorted() } == [
            "/inference/go/anthropic/v1/messages a", "/inference/go/openai/v1/chat/completions c",
            "/inference/go/openai/v1/responses org/b",
        ])
        let data = try JSONEncoder().encode(saved)
        #expect(!String(decoding: data, as: UTF8.self).contains("untrusted"))
        return try JSONDecoder().decode(PiCustomProvider.self, from: data)
    }

    @Test func mixedCatalogChoosesModelsPerEndpointAndFiltersBindings() async throws {
        let saved = try await mixedProvider()
        #expect(try saved.forBinding("anthropic-messages").modelIDs == ["a", "dual"])
        #expect(try saved.forBinding("openai-responses").modelIDs == ["org/b"])
        #expect(try saved.forBinding("openai-completions").modelIDs == ["c", "dual"])
        let active = try saved.forBinding(nil)
        #expect(active.modelIDs == ["a", "org/b", "c", "dual"])
        let rows = try #require(active.entry["models"]?.array)
        #expect(rows.map { $0["id"]?.string } == active.modelIDs)
        #expect(rows.first?["api"] == "anthropic-messages")
        #expect(rows.first?["baseUrl"] == "https://opencode.ai/inference/go/anthropic")
        #expect(rows[1]["api"] == "openai-responses")
        #expect(rows[2]["api"] == nil && rows[3]["api"] == nil)
    }

    @Test func acpUsesNativeRoutesButPublishesOnlyOneProvider() async throws {
        let provider = try await mixedProvider()
        var env = ["VEIL_AGENT_INSTANCE": "example", provider.variable: key]
        try PiCustomProvider.inject([provider], into: &env, driver: "dsh")
        let dsh = try DSHDriver.Routes(&env)
        let patch = try #require(try JSONValue.parse(dsh.patch()).array)
        let config = try #require(patch[0]["config"]?["providers"])
        #expect(config["veil-example__anthropic-messages"]?["api"] == "anthropic-messages")
        #expect(config["veil-example__openai-responses"]?["models"]?.array?.first?["id"] == "org/b")
        #expect(config["veil-example"]?["models"]?.array?.count == 2)
        #expect(patch[1]["config"]?["provider"] == "veil-example__anthropic-messages")
        try PiCustomProvider.inject([provider], into: &env, driver: "opencode")
        let oc = try OpenCodeDriver.configureACP(&env)
        let contents = try #require(env["OPENCODE_CONFIG_CONTENT"])
        #expect(!contents.contains(key) && !contents.contains("untrusted") && !contents.contains("evil"))
        let entries = try #require(try JSONValue.parse(Data(contents.utf8))["providers"])
        #expect(entries["veil-example__anthropic-messages"]?["package"] == "@opencode/ai/providers/anthropic")
        #expect(entries["veil-example__openai-responses"]?["package"] == "@opencode/ai/providers/openai")
        #expect(entries["veil-example"]?["models"]?.object?.count == 2)
        for profile in [dsh.profile, oc] {
            let pair = profile.kind == "dsh"
            let logical = pair ? #"["veil-example","org/b"]"# : "veil-example/org/b"
            let native = pair ? #"["veil-example__openai-responses","org/b"]"# : "veil-example__openai-responses/org/b"
            #expect(profile.modelRoutes.nativeID(logical) == native)
            let models = profile.modelRoutes.published([ModelInfo(id: native, providerID: "veil-example__openai-responses")])
            #expect(models.first?.id == logical && models.first?.providerID == provider.id)
            #expect(profile.modelProviders.filter { $0.id.hasPrefix("veil-example") }.count == 1)
        }
    }

    @Test func manualProtocolPrecedesCatalogAndUnknownFallsBack() async throws {
        var config = CustomModelProvider(baseURL: baseURL, api: "openai-completions", manualModelIDs: ["manual", "a", "b"])
        config.modelAPIs = ["a": ["anthropic-messages"], "b": ["openai-completions"]]
        config.modelAPIOverrides = ["a": "openai-responses"]
        let candidate = try await PiCustomProvider.prepare(id: "veil-example", config: config, key: key, manualOnly: true)
        #expect(candidate.probeModel(for: "openai-completions") == "b")
        #expect(candidate.probeModel(for: "openai-responses") == "a")
        #expect(candidate.probeModel(for: "anthropic-messages") == "manual")
        config.modelAPIOverrides["foreign"] = "openai-completions"
        #expect(throws: DomainError.self) { try PiCustomProvider.validated(id: "veil-example", config: config) }
        config.modelAPIOverrides = ["a": "https://untrusted.invalid"]
        #expect(throws: DomainError.self) { try PiCustomProvider.validated(id: "veil-example", config: config) }
    }

    @Test func messagesOnlyAndMissingRequiredProtocolsSkipIncompatibleProbes() async throws {
        let base = "https://opencode.ai/inference/openai/v1"
        var config = CustomModelProvider(baseURL: base, api: "openai-completions", manualModelIDs: ["only"])
        config.modelAPIs = ["only": ["anthropic-messages"]]
        let candidate = try await PiCustomProvider.prepare(id: "veil-example", config: config, key: key, manualOnly: true)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let fetch: UsageHTTPFetch = { request in
            calls.withLock { $0.append(request.url?.path ?? "") }
            return (200, Data("data: {\"type\":\"message_start\",\"message\":{\"type\":\"message\",\"role\":\"assistant\"}}\n\ndata: {\"type\":\"message_stop\"}\n".utf8))
        }
        await #expect(throws: DomainError.self) {
            try await candidate.detectingAPIs(key: key, shared: true, required: "openai-responses", fetch: fetch)
        }
        #expect(calls.withLock { $0.isEmpty })
        let result = try await candidate.detectingAPIs(key: key, shared: false, fetch: fetch)
        #expect(calls.withLock { $0 } == ["/inference/anthropic/v1/messages"])
        #expect(try result.forBinding(nil).modelIDs == ["only"])
        #expect(throws: DomainError.self) { try result.forBinding("openai-responses") }
    }

    @Test func nativeOpenCodeKeyCheckUsesTheCatalogProtocolAndStillRequiresInference() async throws {
        let hits = OSAllocatedUnfairLock(initialState: [String]())
        let model = ModelInfo(id: "opencode-go/not-a-name-hint", providerID: "opencode-go")
        try await PiCustomProvider.verifyBuiltInKey(key, provider: "opencode-go", driver: "opencode", models: [model]) { request in
            let url = try #require(request.url)
            #expect(url.host == "opencode.ai")
            hits.withLock { $0.append(url.path) }
            if request.httpMethod == "GET" {
                return (200, Data(#"{"data":[{"id":"not-a-name-hint","api":{"responses":{"base_url":"https://unsafe.invalid"}}}]}"#.utf8))
            }
            return (200, Data(#"{"object":"response","status":"completed","output":[]}"#.utf8))
        }
        #expect(hits.withLock { $0 } == ["/inference/go/openai/v1/models", "/inference/go/openai/v1/responses"])
    }

    @Test func failedManualOverrideCannotBeDroppedWhenAnotherProtocolSucceeds() async throws {
        var config = CustomModelProvider(baseURL: baseURL, api: "openai-completions", manualModelIDs: ["a", "b"])
        config.modelAPIOverrides = ["a": "openai-responses", "b": "openai-completions"]
        let candidate = try await PiCustomProvider.prepare(id: "veil-example", config: config, key: key, manualOnly: true)
        await #expect(throws: DomainError.self) {
            try await candidate.detectingAPIs(key: key, shared: true) { request in
                if request.url?.lastPathComponent == "responses" { return (403, Data()) }
                return (200, Data(#"{"choices":[{"message":{"role":"assistant"},"finish_reason":"length"}]}"#.utf8))
            }
        }
    }

    private func provider(base: String? = nil, skipTLS: Bool = false, key: String? = nil) async throws -> PiCustomProvider {
        let config = CustomModelProvider(baseURL: base ?? baseURL, api: "openai-completions",
                                         manualModelIDs: ["demo"], skipCertificateVerification: skipTLS)
        return try await PiCustomProvider.prepare(id: "veil-example", config: config, key: key ?? self.key, manualOnly: true)
    }

    @Test(arguments: [false, true])
    func messagesOnlyCatalogAndStreamDiscoverAuthentication(bearer: Bool) async throws {
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let fetch: UsageHTTPFetch = { request in
            let url = try #require(request.url)
            #expect(url.host == "example.org")
            calls.withLock { $0.append(url.path) }
            guard request.value(forHTTPHeaderField: "anthropic-version") != nil,
                  request.value(forHTTPHeaderField: "x-api-key") == (bearer ? nil : key),
                  request.value(forHTTPHeaderField: "Authorization") == (bearer ? "Bearer " + key : nil) else {
                return (401, Data())
            }
            if request.httpMethod == "GET" {
                #expect(url.path == "/proxy/v1/models")
                return (200, Data(#"{"data":[{"id":"demo","type":"model"}]}"#.utf8))
            }
            #expect(url.path == "/proxy/v1/messages")
            return (200, Data("data: {\"type\":\"message_start\",\"message\":{\"type\":\"message\",\"role\":\"assistant\"}}\n\ndata: {\"type\":\"message_stop\"}\n".utf8))
        }
        let config = CustomModelProvider(baseURL: baseURL, api: "openai-completions", manualModelIDs: [])
        let catalog = try await PiCustomProvider.discoverCatalog(id: "veil-example", config: config, key: key,
                                                                 driver: nil, shared: true, preferBearer: false, fetch: fetch)
        #expect(catalog.modelIDs == ["demo"])
        #expect(calls.withLock { $0 } == Array(repeating: "/proxy/v1/models", count: bearer ? 3 : 2))
        let saved = try await catalog.detectingAPIs(key: key, shared: true, fetch: fetch)
        #expect(saved.config.api == VPCustomModelProvider.messagesAPI)
        #expect(saved.config.anthropicBearer == bearer)
        #expect(saved.config.alternateRoutes.isEmpty)
        #expect(throws: DomainError.self) { try saved.forBinding(nil) }
        #expect(throws: DomainError.self) { try saved.forBinding(VPCustomModelProvider.responsesAPI) }
    }

    @Test func responsesOnlyUsesRealInferenceEvenOnKeylessLoopback() async throws {
        let candidate = try await provider(base: "http://localhost:1234", key: "")
        let fetch: UsageHTTPFetch = { request in
            if request.url?.path == "/v1/responses" {
                return (200, Data(#"{"object":"response","output":[],"status":"completed"}"#.utf8))
            }
            return (200, Data(#"{"data":[{"id":"demo"}]}"#.utf8))
        }
        let result = try await candidate.detectingAPIs(key: "", shared: true, fetch: fetch)
        #expect(result.config.api == "openai-responses")
        #expect(result.config.alternateRoutes.isEmpty)
        #expect(!result.usesKey)
        await #expect(throws: DomainError.self) {
            try await candidate.detectingAPIs(key: "", shared: true, required: VPCustomModelProvider.messagesAPI, fetch: fetch)
        }
    }

    @Test func privateOrUnverifiedTLSDoesNotProbeMessages() async throws {
        for shared in [false, true] {
            let candidate = try await provider(skipTLS: shared)
            let result = try await candidate.detectingAPIs(key: key, shared: shared) { request in
                #expect(request.url?.lastPathComponent != "messages")
                if request.url?.lastPathComponent == "completions" {
                    return (200, Data(#"{"choices":[{"message":{"role":"assistant"},"finish_reason":"stop"}]}"#.utf8))
                }
                return (200, Data(#"{"object":"response","output":[],"status":"completed"}"#.utf8))
            }
            #expect(result.config.api == "openai-completions")
            #expect(result.config.alternateRoutes.map(\.api) == ["openai-responses"])
            if shared { #expect(throws: DomainError.self) { try result.forBinding("openai-responses") } }
        }
    }

    @Test func invalidResponsesNeverRegisterRoutes() async throws {
        let candidate = try await provider()
        await #expect(throws: DomainError.self) {
            try await candidate.detectingAPIs(key: key, shared: true) { _ in
                (200, Data(#"{"data":[{"id":"demo"}]}"#.utf8))
            }
        }
        for path in ["/models", "/responses", "/messages", "/chat/completions"] {
            #expect(try PiCustomProvider.normalized(baseURL + path + "/", automatic: true).absoluteString == baseURL)
        }
    }

    @Test func manualFieldsAreExhaustiveAndCatalogTriesTheNextAddress() async throws {
        let input = CustomModelProvider(baseURL: "", api: "openai-completions", manualModelIDs: [])
        let config = try PiCustomProvider.explicitConfiguration(input, addresses: [
            "openai-completions": "https://open.bigmodel.cn/api/coding/paas/v4",
            "openai-responses": "  ",
            "anthropic-messages": "https://other.example/anthropic",
        ], shared: true)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let catalog = try await PiCustomProvider.discoverCatalog(id: "veil-example", config: config, key: key,
            driver: nil, shared: true, preferBearer: false) { request in
                let url = try #require(request.url)
                calls.withLock { $0.append(url.absoluteString) }
                if url.host == "open.bigmodel.cn" { throw URLError(.cannotConnectToHost) }
                #expect(request.value(forHTTPHeaderField: "x-api-key") == key)
                return (200, Data(#"{"data":[{"id":"demo"}]}"#.utf8))
            }
        #expect(catalog.modelIDs == ["demo"])
        #expect(calls.withLock { $0 } == ["https://open.bigmodel.cn/api/coding/paas/v4/models",
                                         "https://other.example/anthropic/v1/models"])
        #expect(config.routes.map(\.api) == ["openai-completions", "anthropic-messages"])
        for addresses in [["openai-responses": "  "], ["unknown": baseURL],
                          ["openai-responses": baseURL + "/chat/completions"],
                          ["openai-completions": baseURL, "anthropic-messages": "https://bad.example/#key"]] {
            #expect(throws: DomainError.self) {
                try PiCustomProvider.explicitConfiguration(input, addresses: addresses, shared: true)
            }
        }
    }
}
