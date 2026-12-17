import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
@testable import VeilProviders

@Suite struct PiCustomProviderTests {
    private func config(_ url: String, manual: [String] = []) -> CustomModelProvider {
        CustomModelProvider(baseURL: url, api: "openai-completions", manualModelIDs: manual)
    }

    @Test func endpointsNamesAndModelsAreValidatedBeforeFetching() throws {
        let valid = [
            ("https://example.com", "https://example.com/v1"),
            ("https://example.com/v1/models/", "https://example.com/v1"),
            ("https://example.com/router/v1/", "https://example.com/router/v1"),
            ("http://127.0.0.1:5182/api/", "http://127.0.0.1:5182/api"),
            ("http://localhost:8080", "http://localhost:8080/v1"),
            ("http://[::1]:9191", "http://[::1]:9191/v1"),
        ]
        for (input, expected) in valid {
            #expect(try PiCustomProvider.normalized(input).absoluteString == expected)
        }
        for bad in ["http://example.com", "http://localhost.example.com", "http://127.0.0.1@evil.example",
                    "https://name:password@example.com", "https://example.com?key=test", "https://example.com#x",
                    "https://example.com/x/../admin", "file:///tmp/models", "https://localhost:99999",
                    "https://example.com/invalid path", "http://[::2]"] {
            #expect(throws: DomainError.self) { try PiCustomProvider.normalized(bad) }
        }
        for bad in ["openai", "veil-", "veil-!command", "veil-$KEY", "veil-A", "veil-with_space", "veil-a/b"] {
            #expect(throws: DomainError.self) {
                try PiCustomProvider.validated(id: bad, config: config("https://example.com"))
            }
        }
        #expect(throws: DomainError.self) {
            try PiCustomProvider.validated(id: "veil-foo", config: config("https://example.com", manual: ["bad\nmodel"]))
        }
    }

    @Test func loopbackWithAndWithoutKeyAndPreservedManualIDs() async throws {
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let server = try LoopbackHTTPServer { req in
            calls.withLock { $0.append(req.method + " " + req.path + " " + (req.headers["authorization"] ?? "-")) }
            return .text(200, #"{"data":[{"id":"acme/model:1"},{"id":""},{"id":null},{"id":"bad\nid"},{"id":"acme/model:1"},{"id":"pinned"},{"id":"image","type":"image"},{"id":"new","headers":{"x":"!command"},"baseUrl":"https://example.com"}]}"#, type: "application/json")
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        let authed = try await PiCustomProvider.prepare(id: "veil-router", config: config(base + "/gateway/v1/", manual: ["pinned", "pinned"]),
                                                       key: "fixture-token", manualOnly: false)
        #expect(authed.modelIDs == ["pinned", "acme/model:1", "new"])
        #expect(authed.config.manualModelIDs == ["pinned"])
        #expect(authed.entry["models"]?.array?.last == ["id": "new"])
        #expect(authed.entry["apiKey"]?.string == "$VEIL_PI_VEIL_ROUTER_API_KEY")
        #expect(try !String(decoding: authed.entry.serialized(), as: UTF8.self).contains("fixture-token"))
        let local = try await PiCustomProvider.prepare(id: "veil-local", config: config(base), key: "", manualOnly: false)
        #expect(!local.usesKey)
        #expect(calls.withLock { $0 } == ["GET /gateway/v1/models Bearer fixture-token", "GET /v1/models -"])
    }

    @Test func redirectsNeverReceiveCredentials() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let sink = try LoopbackHTTPServer { _ in
            count.withLock { $0 += 1 }
            return .text(200, #"{"data":[{"id":"wrong"}]}"#)
        }
        defer { sink.stop() }
        let server = try LoopbackHTTPServer { _ in
            LoopbackHTTPServer.Response(status: 302, headers: ["Location": "http://127.0.0.1:\(sink.port)/v1/models"])
        }
        defer { server.stop() }
        await #expect(throws: DomainError.self) {
            try await PiCustomProvider.prepare(id: "veil-test", config: config("http://127.0.0.1:\(server.port)"),
                                               key: "fixture-token", manualOnly: false)
        }
        #expect(count.withLock { $0 } == 0)
    }

    @Test func emptyMalformedAndUnauthorizedCatalogsFailClosed() async throws {
        for (status, body) in [(200, "{}"), (200, #"{"data":[]}"#), (200, #"{"data":[{"id":" "} ]}"#),
                               (401, "fixture-token"), (403, "denied"), (502, "bad gateway"), (200, String(repeating: "x", count: 2_097_153))] {
            do {
                _ = try await PiCustomProvider.prepare(id: "veil-test", config: config("https://example.com"), key: "fixture-token",
                                                       manualOnly: false, fetch: { _ in (status, Data(body.utf8)) })
                Issue.record("Accepted a broken catalog")
            } catch let error as DomainError {
                #expect(error.code == VPErrorCode.providerModelUnavailable)
                #expect(!error.description.contains("fixture-token"))
            }
        }
        let provider = try await PiCustomProvider.prepare(id: "veil-test", config: config("https://example.com", manual: ["pinned"]),
                                                          key: "fixture-token", manualOnly: true, fetch: { _ in
            Issue.record("Manual-only must not fetch")
            return (500, Data())
        })
        #expect(provider.modelIDs == ["pinned"])
    }

    @Test func overlayPreservesNativeModelsOverridesPermissionsAndRefusesCollisions() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("pi-overlay-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let agent = home.appendingPathComponent(".pi/agent")
        try fm.createDirectory(at: agent, withIntermediateDirectories: true)
        let native = agent.appendingPathComponent("models.json")
        let original = Data(#"{"providers":{"manual":{"models":[{"id":"a","reasoning":true}],"modelOverrides":{"a":{"maxTokens":512}}}}}"#.utf8)
        try original.write(to: native)
        let env = ["HOME": home.path, "PI_CODING_AGENT_DIR": agent.path, "TMPDIR": root.path, "VEIL_AGENT_INSTANCE": "ins_fixture"]
        let provider = try await PiCustomProvider.prepare(id: "veil-test", config: config("http://localhost", manual: ["pinned"]),
                                                          key: "", manualOnly: true)
        let overlay = try PiOverlay(environment: env, servers: [], providers: [provider])
        let file = overlay.directory.appendingPathComponent("models.json")
        let merged = try JSONValue.parse(Data(contentsOf: file))
        #expect(merged["providers"]?["manual"] == (try JSONValue.parse(original))["providers"]?["manual"])
        #expect(merged["providers"]?["veil-test"] == provider.entry)
        let permissions = try fm.attributesOfItem(atPath: file.path)
        #expect(permissions[.posixPermissions] as? Int == 0o600)
        overlay.cleanup()
        #expect(try Data(contentsOf: native) == original)
        for bad in ["not valid JSON", #"{"providers":{"veil-test":{}}}"#] {
            try Data(bad.utf8).write(to: native)
            #expect(throws: ProviderFailure.self) { try PiOverlay(environment: env, servers: [], providers: [provider]) }
            #expect(try Data(contentsOf: native) == Data(bad.utf8))
        }
        try fm.removeItem(at: native)
        try fm.createSymbolicLink(at: native, withDestinationURL: root.appendingPathComponent("missing"))
        #expect(throws: ProviderFailure.self) { try PiOverlay(environment: env, servers: [], providers: [provider]) }
    }
}
