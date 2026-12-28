import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
@testable import VeilProviders

@Suite struct ClaudeBindingTests {
    private static let start = #"data: {"type":"message_start","message":{"type":"message","role":"assistant"}}"#
    private static let stop = #"data: {"type":"message_stop"}"#

    @Test func anthropicPresetsUseSeparateCatalogAndInferenceRoutes() async throws {
        let presets = AnthropicEndpoint.presets
        #expect(Set(presets.map(\.slug)).count == presets.count)
        #expect(Set(presets.map(\.baseURL)).count == presets.count)
        for plan in CodingPlanPreset.all {
            let endpoint = presets.first { $0.slug == plan.slug }
            #expect(endpoint?.baseURL == plan.messages)
            if let messages = plan.messages {
                #expect(URL(string: messages)?.host == URL(string: plan.completions)?.host)
            }
            for (api, url) in [("openai-completions", plan.completions), ("openai-responses", plan.responses)] {
                guard let url else { continue }
                let config = CustomModelProvider(baseURL: url, api: api, manualModelIDs: ["demo"])
                let result = try PiCustomProvider.validated(id: "veil-" + plan.slug, config: config)
                #expect(result.baseURL == url)
            }
        }
        #expect(!CodingPlanPreset.all.contains { $0.slug == "deepseek" })
        #expect(presets.first { $0.slug == "doubao-coding" }?.baseURL == "https://ark.cn-beijing.volces.com/api/coding")
        #expect(presets.first { $0.slug == "glm-coding" }?.catalogPath == "/api/coding/paas/v4/models")
        for preset in presets {
            let config = CustomModelProvider(baseURL: preset.baseURL, api: VPCustomModelProvider.messagesAPI,
                                             manualModelIDs: [], anthropicBearer: preset.bearer)
            let provider = try await PiCustomProvider.prepare(
                id: "veil-\(preset.slug)-messages", config: config, key: "fixture-secret", manualOnly: false
            ) { request in
                #expect(request.url?.host == URL(string: preset.baseURL)?.host)
                #expect(request.url?.scheme == "https")
                #expect(request.url?.path == (preset.catalogPath ?? (URL(string: preset.baseURL)!.path + "/v1/models")))
                #expect(request.httpMethod == "GET")
                Self.checkAuthentication(request, bearer: preset.bearer)
                return (200, Data(#"{"data":[{"id":"demo"},{"id":"vendor/other"}]}"#.utf8))
            }
            try await provider.verifyConnection(key: "fixture-secret") { request in
                #expect(request.url?.absoluteString == preset.baseURL + "/v1/messages")
                #expect(request.httpMethod == "POST")
                Self.checkAuthentication(request, bearer: preset.bearer)
                let body = try JSONValue.parse(try #require(request.httpBody))
                #expect(body["stream"] == true)
                #expect(body["max_tokens"] == 1)
                #expect(body["model"] == "demo")
                return (200, Data((Self.start + "\r\n\r\n" + Self.stop + "\r\n").utf8))
            }
        }
    }

    private static func checkAuthentication(_ request: URLRequest, bearer: Bool) {
        #expect(request.value(forHTTPHeaderField: "Authorization") == (bearer ? "Bearer fixture-secret" : nil))
        #expect(request.value(forHTTPHeaderField: "x-api-key") == (bearer ? nil : "fixture-secret"))
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
    }

    @Test func keyVerificationCoversEveryNativeModelProvider() async throws {
        let drivers: [any ProviderDriver] = [PiDriver(), OpenCodeDriver(), DSHDriver()]
        for driver in drivers {
            guard case .modelProviders(let variables, _) = driver.descriptor.apiKeySupport else {
                Issue.record("Missing provider key declarations")
                continue
            }
            for id in variables.keys {
                let model = ModelInfo(id: id + "/vendor/model", providerID: id)
                try await PiCustomProvider.verifyBuiltInKey("credential", provider: id, driver: driver.kind, models: [model]) { request in
                    let url = try #require(request.url)
                    #expect(url.scheme == "https")
                    #expect(url.query == nil)
                    #expect(!url.absoluteString.contains("credential"))
                    if id == "google" {
                        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "credential")
                    } else if ["anthropic", "ant-ling"].contains(id) {
                        #expect(request.value(forHTTPHeaderField: "x-api-key") == "credential")
                    } else {
                        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer credential")
                    }
                    if request.httpMethod == "GET" {
                        let json = switch id {
                        case "google": #"{"models":[{"name":"models/test"}]}"#
                        case "github-copilot": #"{"login":"user","id":1}"#
                        case "huggingface": #"{"name":"test","id":"1"}"#
                        case "openrouter": #"{"data":{"label":"test"}}"#
                        default: #"{"data":[{"id":"test"}]}"#
                        }
                        return (200, Data(json.utf8))
                    }
                    let body = try JSONValue.parse(try #require(request.httpBody))
                    #expect(body["model"] == "vendor/model")
                    switch url.lastPathComponent {
                    case "responses": return (200, Data(#"{"object":"response","status":"completed","output":[]}"#.utf8))
                    case "messages": return (200, Data((Self.start + "\n\n" + Self.stop).utf8))
                    default: return (200, Data(#"{"choices":[{"message":{"role":"assistant"},"finish_reason":"stop"}]}"#.utf8))
                    }
                }
                await #expect(throws: DomainError.self) {
                    try await PiCustomProvider.verifyBuiltInKey("invalid", provider: id, driver: driver.kind, models: [model]) {
                        _ in (401, Data())
                    }
                }
            }
        }
    }

    @Test func keyVerificationChecksOpenAIResponseShapeAndTokenLimit() async throws {
        for api in ["openai-completions", "openai-responses"] {
            let chat = api == "openai-completions"
            let config = CustomModelProvider(baseURL: "https://example.org/v1", api: api, manualModelIDs: ["first", "second"])
            let provider = try await PiCustomProvider.prepare(id: "veil-test", config: config, key: "secret", manualOnly: true)
            try await provider.verifyConnection(key: "secret") { request in
                #expect(request.url?.path == (chat ? "/v1/chat/completions" : "/v1/responses"))
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
                let body = try JSONValue.parse(try #require(request.httpBody))
                #expect(body["model"] == "first")
                #expect(body["stream"] == false)
                if chat {
                    #expect(body["max_tokens"] == 1)
                    return (200, Data(#"{"choices":[{"message":{"role":"assistant"},"finish_reason":"stop"}]}"#.utf8))
                }
                #expect(body["max_output_tokens"] == 16)
                #expect(body["store"] == false)
                return (200, Data(#"{"object":"response","output":[],"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}"#.utf8))
            }
            for (status, reply) in [(200, #"{"error":{"message":"denied"}}"#), (200, #"{"data":[]}"#),
                                    (200, #"{"object":"response","output":[],"status":"failed"}"#),
                                    (200, "<html>login</html>"), (403, ""), (429, ""), (500, ""), (302, "")] {
                await #expect(throws: DomainError.self) {
                    try await provider.verifyConnection(key: "secret") { _ in (status, Data(reply.utf8)) }
                }
            }
        }
    }

    @Test func rejectsMislabeledGatewaysAndPartialStreams() async throws {
        var config = CustomModelProvider(baseURL: "https://example.org/gateway/v1/messages/",
                                         api: VPCustomModelProvider.messagesAPI, manualModelIDs: ["claude-demo"])
        let provider = try await PiCustomProvider.prepare(id: "veil-test", config: config, key: "fixture", manualOnly: true)
        #expect(provider.config.baseURL == "https://example.org/gateway/v1")
        for (status, text) in [(401, ""), (302, ""), (200, #"{"data":[{"id":"claude-demo"}]}"#),
                               (200, "data: {\"choices\":[]}\n\ndata: [DONE]"), (200, Self.start), (200, Self.stop),
                               (200, Self.start + "\n\ndata: {\"type\":\"error\"}\n\n" + Self.stop)] {
            await #expect(throws: DomainError.self) {
                try await provider.verifyConnection(key: "fixture") { _ in (status, Data(text.utf8)) }
            }
        }
        config.skipCertificateVerification = true
        #expect(throws: DomainError.self) { try PiCustomProvider.validated(id: "veil-test", config: config) }
    }

    @Test(arguments: [false, true])
    func claudeBindingRequiresEmptyLoginAndIsolatesModelSelection(bearer: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let dir = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let cli = home.appendingPathComponent("claude")
        let script = #"""
        #!/bin/sh
        case "$1" in
          --version) test -z "$ANTHROPIC_API_KEY$ANTHROPIC_AUTH_TOKEN" || exit 2; echo '2.1.340 (Claude Code)' ;;
          auth) echo '{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}'; exit 1 ;;
          -p) test "$ANTHROPIC_BASE_URL" = "https://example.org/proxy" || exit 3
              test "$ANTHROPIC_API_KEY$ANTHROPIC_AUTH_TOKEN" = "fixture" || exit 4
              read -r request
              id=$(printf '%s' "$request" | sed -E 's/.*"request_id" *: *"([^"]+)".*/\1/')
              echo '{"type":"control_response","response":{"subtype":"success","request_id":"'"$id"'","response":{"models":[{"value":"native"}]}}}'
              ;;
          *) exit 5 ;;
        esac
        """#
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let id = InstanceID.make()
        let native = ["HOME": home.path, "CLAUDE_CONFIG_DIR": dir.path, "VEIL_AGENT_INSTANCE": id.rawValue, "PATH": "/usr/bin:/bin"]
        let driver = ClaudeDriver()
        let empty = await driver.probe(.init(instanceID: id, environment: native, executablePath: cli.path))
        #expect(empty.state == .notLoggedIn)
        #expect(empty.capabilities.supportsCustomModelProviders == true)
        var config = CustomModelProvider(baseURL: "https://example.org/proxy", api: VPCustomModelProvider.messagesAPI,
                                         manualModelIDs: ["demo", "vendor/other"], anthropicBearer: bearer)
        let provider = try await PiCustomProvider.prepare(id: "veil-test", config: config, key: "fixture", manualOnly: true)
        var env = native
        env[provider.variable] = "fixture"
        try PiCustomProvider.inject([provider], into: &env, driver: driver.kind)
        let launch = try ClaudeLaunch(env)
        #expect(launch.environment[provider.variable] == nil)
        #expect(launch.environment[PiCustomProvider.catalogVariable] == nil)
        #expect(launch.environment[bearer ? "ANTHROPIC_AUTH_TOKEN" : "ANTHROPIC_API_KEY"] == "fixture")
        #expect(launch.environment[bearer ? "ANTHROPIC_API_KEY" : "ANTHROPIC_AUTH_TOKEN"] == nil)
        #expect(launch.environment["ANTHROPIC_DEFAULT_HAIKU_MODEL"] == "demo")
        #expect(try launch.resolve("default") == "demo")
        #expect(try launch.resolve("vendor/other") == "vendor/other")
        #expect(throws: ProviderFailure.self) { try launch.resolve("native") }
        let ready = await driver.probe(.init(instanceID: id, environment: env, executablePath: cli.path))
        #expect(ready.state == .ready)
        #expect(ready.account == nil)
        #expect(ready.models.map(\.id) == provider.modelIDs)
        let catalog = await driver.harvestCatalog(.init(instanceID: id, environment: env, executablePath: cli.path, workspacePath: home.path))
        #expect(catalog.models == ready.models)
        for field in ["ANTHROPIC_API_KEY", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_OAUTH_TOKEN"] {
            var conflicting = env
            conflicting[field] = "1"
            #expect(throws: ProviderFailure.self) { try ClaudeLaunch(conflicting) }
        }
        for api in ["openai-completions", "openai-responses"] {
            config.api = api
            let other = try await PiCustomProvider.prepare(id: "veil-test", config: config, key: "fixture", manualOnly: true)
            var wrong = env
            try PiCustomProvider.inject([other], into: &wrong)
            #expect(throws: ProviderFailure.self) { try ClaudeLaunch(wrong) }
        }
        try Data("{}".utf8).write(to: dir.appendingPathComponent(".credentials.json"))
        #expect(throws: ProviderFailure.self) { try ClaudeLaunch(env) }
        let occupied = await driver.probe(.init(instanceID: id, environment: native, executablePath: cli.path))
        #expect(occupied.capabilities.supportsCustomModelProviders != true)
    }
}
