import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct ProviderDiscoveryTests {
    private let key = "fixture-key"
    private let baseURL = "https://example.org/proxy/v1"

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
                                                                 driver: "pi", shared: true, preferBearer: false, fetch: fetch)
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
            driver: "pi", shared: true, preferBearer: false) { request in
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
