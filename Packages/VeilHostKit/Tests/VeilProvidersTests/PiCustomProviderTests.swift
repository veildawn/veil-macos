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

    @Test func presetsMatchTheNearestOlderVariantWithoutChangingTheRoute() throws {
        for (id, source) in [
            ("z-ai/GLM-5.9", "glm-5.4"), ("GLM-4.7-flash", "glm-4.7-flash"),
            ("MiniMaxAI/MiniMax-M2.9-highspeed", "minimax-m2.7-highspeed"),
            ("deepseek/deepseek-v5-pro", "deepseek-v4-pro"), ("deepseek-v4.2-flash", "deepseek-v4.1-flash"),
            ("openai/gpt-5.5-2026-04-24", "gpt-5.5"), ("gpt-5.9-mini", "gpt-5.4-mini"),
            ("x-ai/grok-4.9", "grok-4.7"), ("google/gemini-3.4-pro-preview", "gemini-3.1-pro"),
            ("claude-sonnet-4-6", "claude-sonnet-4.6"), ("claude-3-5-haiku-20241022", "claude-haiku-3.5"),
            ("anthropic/claude-opus-4-9", "claude-opus-4.8"), ("moonshotai/kimi-k2.6:free", "kimi-k2.6"),
        ] {
            let preset = try #require(CustomModelPreset.match(id))
            #expect(preset.source == source)
            #expect(preset.settings.id == id)
            #expect(try PiCustomProvider.validated([preset.settings]) == [preset.settings])
        }
        for unknown in ["example-5", "gpt-3-mini", "gpt-image-1", "gemini-3-pro-image-preview",
                        "deepseek-v3-flash", "deepseek-r1-distill-qwen-32b"] {
            #expect(CustomModelPreset.match(unknown) == nil)
        }
    }

    @Test func manualOverridesCanDisableAndRestoreAPreset() async throws {
        let id = "deepseek-v4.2-flash"
        let provider = try await PiCustomProvider.prepare(id: "veil-demo",
            config: config("https://api.example.com", manual: [id, "deepseek-v4-pro"]), key: "fixture", manualOnly: true)
        let settings = try #require(provider.settings[id])
        #expect(settings.imageInput && provider.settings["deepseek-v4-pro"]?.imageInput == false)
        #expect(PiCustomProvider.piModel(id, settings)["contextWindow"] == .int(1_000_000))
        #expect(PiCustomProvider.dshModel(id, settings)["contextWindow"] as? Int == 1_000_000)
        let disabled = try provider.declaring([.init(id: id)])
        #expect(disabled.settings[id]?.isDefault == true)
        #expect(disabled.settings["deepseek-v4-pro"] == provider.settings["deepseek-v4-pro"])
        #expect(try disabled.declaring([]).settings == provider.settings)
    }

    @Test func endpointsNamesAndModelsAreValidatedBeforeFetching() throws {
        let valid = [
            ("https://example.com", "https://example.com/v1"),
            ("https://example.com/v1/models/", "https://example.com/v1"),
            ("https://example.com/router/v1/", "https://example.com/router/v1"),
            ("http://example.com", "http://example.com/v1"),
            ("http://192.0.2.7:8080/router/models/", "http://192.0.2.7:8080/router"),
            ("http://[2001:db8::1]:8080", "http://[2001:db8::1]:8080/v1"),
            ("http://127.0.0.1:5182/api/", "http://127.0.0.1:5182/api"),
            ("http://localhost:8080", "http://localhost:8080/v1"),
            ("http://[::1]:9191", "http://[::1]:9191/v1"),
        ]
        for (input, expected) in valid {
            #expect(try PiCustomProvider.normalized(input).absoluteString == expected)
        }
        for bad in ["ftp://example.com", "http:///missing", "http://127.0.0.1@evil.example",
                    "https://name:password@example.com", "https://example.com?key=test", "https://example.com#x",
                    "https://example.com/x/../admin", "file:///tmp/models", "https://localhost:99999",
                    "https://example.com/invalid path", "http://example.com?key=test"] {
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

    @Test func remoteHTTPStillRequiresAKeyAndClearsCertificateExceptions() async throws {
        var remote = config("http://localhost.example.com:8080")
        remote.skipCertificateVerification = true
        await #expect(throws: DomainError(VPErrorCode.invalidArgument, ["field": "api_key"])) {
            try await PiCustomProvider.prepare(id: "veil-test", config: remote, key: "", manualOnly: false)
        }
        let provider = try await PiCustomProvider.prepare(id: "veil-test", config: remote, key: "fixture-key",
                                                          manualOnly: false) { request in
            #expect(request.url?.absoluteString == "http://localhost.example.com:8080/v1/models")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
            return (200, Data(#"{"data":[{"id":"demo"}]}"#.utf8))
        }
        #expect(!provider.config.skipCertificateVerification)
        #expect(provider.modelIDs == ["demo"])
    }

    @Test func loopbackWithAndWithoutKeyAndPreservedManualIDs() async throws {
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let server = try LoopbackHTTPServer { req in
            calls.withLock { $0.append(req.method + " " + req.path + " " + (req.headers["authorization"] ?? "-")) }
            return .text(200, #"{"data":[{"id":"acme/model:1"},{"id":""},{"id":null},{"id":"bad\nid"},{"id":"acme/model:1"},{"id":"pinned"},{"id":"image","type":"image"},{"id":"gateway","type":"model"},{"id":"new","headers":{"x":"!command"},"baseUrl":"https://example.com"}]}"#, type: "application/json")
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        let authed = try await PiCustomProvider.prepare(id: "veil-router", config: config(base + "/gateway/v1/", manual: ["pinned", "pinned"]),
                                                       key: "fixture-token", manualOnly: false)
        #expect(authed.modelIDs == ["pinned", "acme/model:1", "gateway", "new"])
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

    @Test func capabilitiesAreDeclaredPerModelAndSurviveOlderSavedSetups() async throws {
        var declared = config("http://localhost", manual: ["plain", "thinker", "vision"])
        declared.models = [
            .init(id: "thinker", efforts: ["max", "off", "high"], effortValues: ["max": "xhigh", "high": "high"]),
            .init(id: "vision", imageInput: true, contextWindow: 200_000, maxOutputTokens: 8_000),
            .init(id: "plain"),
        ]
        let provider = try await PiCustomProvider.prepare(id: "veil-test", config: declared, key: "", manualOnly: true)
        // Levels are stored in order, default spellings and empty entries dropped.
        #expect(provider.config.models == [
            .init(id: "thinker", efforts: ["off", "high", "max"], effortValues: ["max": "xhigh"]),
            .init(id: "vision", imageInput: true, contextWindow: 200_000, maxOutputTokens: 8_000),
        ])
        let models = try #require(provider.entry["models"]?.array)
        #expect(models[0] == ["id": "plain"])
        #expect(models[1] == ["id": "thinker", "reasoning": true,
                              "thinkingLevelMap": ["minimal": .null, "low": .null, "medium": .null, "max": "xhigh"]])
        #expect(models[2] == ["id": "vision", "input": ["text", "image"], "contextWindow": 200_000, "maxTokens": 8_000])
        #expect(PiMapping.thinkingLevels(for: models[1]) == ["off", "high", "max"])
        #expect(PiMapping.thinkingLevels(for: models[0]).isEmpty)

        // Declarations change without touching the endpoint, key or model list.
        let cleared = try provider.declaring([.init(id: "thinker", efforts: ["low", "xhigh"])])
        #expect(cleared.modelIDs == provider.modelIDs && cleared.config.baseURL == provider.config.baseURL)
        #expect(cleared.entry["models"]?.array?[1] == ["id": "thinker", "reasoning": true, "thinkingLevelMap": [
            "off": .null, "minimal": .null, "medium": .null, "high": .null, "xhigh": "xhigh"]])
        #expect(cleared.entry["models"]?.array?[2] == ["id": "vision"])

        let saved = Data(#"{"baseURL":"http://localhost/v1","api":"openai-completions","manualModelIDs":["pinned"]}"#.utf8)
        let older = try JSONDecoder().decode(CustomModelProvider.self, from: saved)
        #expect(!older.skipCertificateVerification)
        #expect(older.models.isEmpty && !older.manualOnly)
        let plain = try await PiCustomProvider.prepare(id: "veil-test", config: older, key: "", manualOnly: true)
        #expect(plain.entry["models"] == [["id": "pinned"]])
    }

    @Test func effortNamesStayLocalWhileBothAdaptersUseWireValues() throws {
        let old = Data(#"{"id":"m","efforts":["high"],"effortValues":{},"imageInput":false}"#.utf8)
        var settings = try JSONDecoder().decode(CustomModelSettings.self, from: old)
        #expect(settings.effortNames == nil)
        settings.efforts = ["off", "high", "xhigh"]
        settings.effortNames = ["high": "深度推理", "xhigh": "Extra detail"]
        settings.effortValues = ["off": "off", "high": "deep", "xhigh": "extra"]
        let saved = try #require(try PiCustomProvider.validated([settings]).first)
        #expect(try JSONDecoder().decode(CustomModelSettings.self, from: JSONEncoder().encode(saved)) == settings)
        let pi = PiCustomProvider.piModel("m", saved)
        #expect(pi["thinkingLevelMap"]?["high"] == "deep")
        #expect(pi["thinkingLevelMap"]?["xhigh"] == "extra")
        #expect(pi["thinkingLevelMap"]?["off"] == "off")
        let dsh = PiCustomProvider.dshModel("m", saved)
        #expect(dsh["reasoningEfforts"] as? [String: String] == settings.effortValues)
    }

    @Test(arguments: [
        [CustomModelSettings(id: "m", efforts: ["high"], effortNames: ["low": "Quick"])],
        [CustomModelSettings(id: "m", efforts: ["high"], effortNames: ["high": "bad\nname"])],
        [CustomModelSettings(id: "m", efforts: ["low", "high"], effortNames: ["low": "Quick", "high": "quick"])],
        [CustomModelSettings(id: "m", efforts: ["off"])],
        [CustomModelSettings(id: "m", efforts: ["ultra"])],
        [CustomModelSettings(id: "m", efforts: ["low", "low"])],
        [CustomModelSettings(id: "m", efforts: ["low"], effortValues: ["high": "high"])],
        [CustomModelSettings(id: "m", efforts: ["low"], effortValues: ["low": "a b"])],
        [CustomModelSettings(id: "m", efforts: ["low"], effortValues: ["low": ""])],
        [CustomModelSettings(id: "m", contextWindow: 0)],
        [CustomModelSettings(id: "m", maxOutputTokens: -1)],
        [CustomModelSettings(id: "m", contextWindow: 1000, maxOutputTokens: 2000)],
        [CustomModelSettings(id: "bad id", imageInput: true)],
        [CustomModelSettings(id: "m", imageInput: true), CustomModelSettings(id: "m", imageInput: true)],
    ])
    func invalidModelSettingsAreRefused(_ models: [CustomModelSettings]) {
        #expect(throws: DomainError(VPErrorCode.invalidArgument, ["field": "model_settings"])) {
            _ = try PiCustomProvider.validated(models)
        }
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

    @Test func customDisplayNameValidatesAndDefaultsToCapitalizedSlug() async throws {
        // Historical configs without displayName decode as nil and derive the name from the slug.
        let legacyJSON = Data(#"{"baseURL":"http://localhost/v1","api":"openai-completions","manualModelIDs":["demo"]}"#.utf8)
        let legacyConfig = try JSONDecoder().decode(CustomModelProvider.self, from: legacyJSON)
        #expect(legacyConfig.displayName == nil)
        let legacy = try await PiCustomProvider.prepare(id: "veil-my-gateway", config: legacyConfig, key: "", manualOnly: true)
        #expect(legacy.displayName == "My-gateway")
        #expect(legacy.option.displayName == "My-gateway")

        // Explicit display name is trimmed, persisted, and used on the option and OpenCode entry.
        var namedConfig = config("http://localhost/v1", manual: ["demo"])
        namedConfig.displayName = "  Team Gateway  "
        let named = try await PiCustomProvider.prepare(id: "veil-team", config: namedConfig, key: "", manualOnly: true)
        #expect(named.config.displayName == "Team Gateway")
        #expect(named.option.displayName == "Team Gateway")
        let opencodeEntry = try OpenCodeProviders.entry(named, relay: nil)
        #expect(opencodeEntry["name"] as? String == "Team Gateway")

        // Names containing OpenCode template braces fall back to the ID in OpenCode config.
        var bracedConfig = config("http://localhost/v1", manual: ["demo"])
        bracedConfig.displayName = "Team {env:SECRET}"
        let braced = try await PiCustomProvider.prepare(id: "veil-team", config: bracedConfig, key: "", manualOnly: true)
        #expect(try OpenCodeProviders.entry(braced, relay: nil)["name"] as? String == "veil-team")

        // Blank display name normalizes to nil; invalid names are refused.
        var blankConfig = config("http://localhost/v1", manual: ["demo"])
        blankConfig.displayName = "   "
        #expect(try PiCustomProvider.validated(id: "veil-team", config: blankConfig).displayName == nil)
        for bad in ["line1\nline2", String(repeating: "a", count: 129), "bad\u{202E}name"] {
            var invalid = config("http://localhost/v1", manual: ["demo"])
            invalid.displayName = bad
            #expect(throws: DomainError(VPErrorCode.invalidArgument, ["field": "display_name"])) {
                try PiCustomProvider.validated(id: "veil-team", config: invalid)
            }
        }

        // Official provider flags match driver declarations.
        #expect(Set(OpenCodeProviders.options.filter(\.isOfficial).map(\.id)) == ["opencode", "opencode-go"])
        var dshEnv = ["VEIL_AGENT_INSTANCE": "ins_fixture", DSHDriver.key: "fixture"]
        let dshRoutes = try DSHDriver.Routes(&dshEnv)
        #expect(dshRoutes.profile.modelProviders.filter(\.isOfficial).map(\.id) == [DSHDriver.official])
    }
}
