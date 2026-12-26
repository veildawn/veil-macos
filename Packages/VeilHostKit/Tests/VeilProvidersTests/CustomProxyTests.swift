import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct CustomProxyTests {
    // MARK: - Validation

    @Test func validationNormalizesURLsAndRejectsUnsafeInputs() throws {
        #expect(try CustomProxyValidation.normalizeBaseURL("http://127.0.0.1:3425/v1/") == "http://127.0.0.1:3425/v1")
        #expect(try CustomProxyValidation.normalizeBaseURL("https://proxy.example.com/api/v1") == "https://proxy.example.com/api/v1")
        #expect(CustomProxyValidation.isLoopbackBaseURL("http://127.0.0.1:3425/v1"))
        #expect(CustomProxyValidation.isLoopbackBaseURL("http://localhost:8080/v1"))
        #expect(!CustomProxyValidation.isLoopbackBaseURL("https://proxy.example.com/v1"))

        #expect(throws: DomainError.self) { _ = try CustomProxyValidation.normalizeBaseURL("file:///etc/passwd") }
        #expect(throws: DomainError.self) { _ = try CustomProxyValidation.normalizeBaseURL("https://user:pass@proxy.example.com/v1") }
        #expect(throws: DomainError.self) { _ = try CustomProxyValidation.normalizeBaseURL("https://proxy.example.com/v1?foo=bar") }
        #expect(throws: DomainError.self) { _ = try CustomProxyValidation.validateSecret("bad\nsecret") }
        #expect(throws: DomainError.self) { _ = try CustomProxyValidation.validateHeaders(["Authorization": "Bearer x"]) }
        #expect(throws: DomainError.self) { _ = try CustomProxyValidation.validateHeaders(["Host": "evil.com"]) }
        #expect(throws: DomainError.self) { _ = try CustomProxyValidation.validateSingleModelID("bad\nmodel") }

        var env = ["NO_PROXY": "corp.internal"]
        CustomProxyValidation.appendLoopbackNoProxy(to: &env)
        #expect(env["NO_PROXY"]?.contains("127.0.0.1") == true)
        #expect(env["NO_PROXY"]?.contains("localhost") == true)
        #expect(env["no_proxy"] == env["NO_PROXY"])
    }

    // MARK: - Codex Local Detection, Projection & Launch

    @Test func codexProxyDetectsMagpieConfigAndProjectsIsolatedCatalogWithoutSecretsInArgv() throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-codex-proxy-\(UUID().uuidString)")
        let realHome = root.appendingPathComponent("real-home")
        let isolatedHome = root.appendingPathComponent("isolated-home")
        try FileManager.default.createDirectory(at: realHome.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let catalogPath = realHome.appendingPathComponent(".codex/magpie-catalog.json")
        let catalogJSON = """
        {
          "models": [
            { "slug": "group/deepseek-flash", "display_name": "DeepSeek Flash" },
            { "slug": "group/dev-steady", "display_name": "Dev Steady" },
            { "slug": "zcode/GLM-5.3-Flash", "display_name": "GLM-5.3-Flash" }
          ]
        }
        """
        try Data(catalogJSON.utf8).write(to: catalogPath)

        let toml = """
        model = "group/dev-steady"
        model_reasoning_effort = "high"
        openai_base_url = "http://127.0.0.1:3425/backend-api/codex"
        model_catalog_json = "\(catalogPath.path)"

        [model_providers.magpie]
        name = "Magpie"
        base_url = "http://127.0.0.1:3425/v1"
        wire_api = "responses"
        experimental_bearer_token = "magpie-secret-tok"
        http_headers = { "X-Team-Route" = "alpha-secret" }
        env_http_headers = { "X-Env-Header" = "LOCAL_EXTRA_HDR" }
        """
        try Data(toml.utf8).write(to: realHome.appendingPathComponent(".codex/config.toml"))

        let baseEnv = [
            "HOME": realHome.path,
            "LOCAL_EXTRA_HDR": "env-secret-value",
        ]
        let detected = try #require(CodexProxy.detectLocal(baseEnvironment: baseEnv))
        #expect(detected.detectedSource == "magpie")
        #expect(detected.baseURL == "http://127.0.0.1:3425/v1")
        #expect(detected.authStyle == .bearerToken)
        #expect(detected.secret == "magpie-secret-tok")
        #expect(detected.wireAPI == "responses")
        #expect(detected.defaultModel == "group/dev-steady")
        #expect(detected.reasoningEffort == "high")
        #expect(detected.modelIDs == ["group/deepseek-flash", "group/dev-steady", "zcode/GLM-5.3-Flash"])
        #expect(detected.customHeaders["X-Team-Route"] == "alpha-secret")
        #expect(detected.customHeaders["X-Env-Header"] == "env-secret-value")

        // Apply into isolated home environment and prepare CLI launch.
        var env: [String: String] = ["HOME": isolatedHome.path]
        let summary = try CodexProxy.apply(
            CustomProxyConfig(source: .localSync),
            secret: nil,
            headers: [:],
            baseEnvironment: baseEnv,
            isolatedHome: isolatedHome,
            into: &env
        )
        #expect(summary.detectedSource == "magpie")
        #expect(summary.hasSecret)
        #expect(env["NO_PROXY"]?.contains("127.0.0.1") == true)
        #expect(env[CodexProxy.secretEnvKey] == "magpie-secret-tok")

        let projectedCatalog = isolatedHome.appendingPathComponent(CodexProxy.projectedCatalogRelativePath)
        #expect(FileManager.default.fileExists(atPath: projectedCatalog.path))

        let launch = try CodexProxy.prepareLaunch(environment: env)
        #expect(launch.environment[CodexProxy.specEnvKey] == nil)
        #expect(launch.arguments.last == "app-server")
        #expect(launch.arguments.contains("model_provider=\"veil_proxy\""))
        #expect(launch.arguments.contains("model_providers.veil_proxy.requires_openai_auth=false"))
        #expect(launch.arguments.contains("model_providers.veil_proxy.base_url=\"http://127.0.0.1:3425/v1\""))
        #expect(launch.arguments.contains("model_providers.veil_proxy.env_key=\"VEIL_CODEX_PROXY_KEY\""))
        #expect(launch.arguments.contains("model=\"group/dev-steady\""))
        #expect(launch.arguments.contains("model_catalog_json=\"\(projectedCatalog.path)\""))

        // Secrets must NEVER appear anywhere in CLI arguments.
        let joinedArgs = launch.arguments.joined(separator: " ")
        #expect(!joinedArgs.contains("magpie-secret-tok"))
        #expect(!joinedArgs.contains("alpha-secret"))
        #expect(!joinedArgs.contains("env-secret-value"))

        // Reconcile catalog ensures configured defaultModel becomes the default.
        let rawCatalog = [
            ModelInfo(id: "group/deepseek-flash", displayName: "DeepSeek Flash", isDefault: true),
            ModelInfo(id: "group/dev-steady", displayName: "Dev Steady", isDefault: false),
        ]
        let reconciled = CodexProxy.reconcileCatalog(rawCatalog, spec: launch.spec)
        #expect(reconciled.first(where: { $0.id == "group/dev-steady" })?.isDefault == true)
        #expect(reconciled.first(where: { $0.id == "group/deepseek-flash" })?.isDefault == false)
        #expect(reconciled.contains(where: { $0.id == "zcode/GLM-5.3-Flash" }))

        CodexProxy.cleanup(isolatedHome: isolatedHome)
        #expect(!FileManager.default.fileExists(atPath: projectedCatalog.path))
    }

    @Test func codexProxyRewritesOpenAIBaseURLAndIgnoresFirstPartyEndpoints() {
        let rewritten = CodexProxy.parseLocalConfig(
            text: #"openai_base_url = "http://127.0.0.1:3425/backend-api/codex""#,
            sourcePath: nil,
            home: "/tmp",
            baseEnvironment: [:]
        )
        #expect(rewritten?.baseURL == "http://127.0.0.1:3425/v1")
        #expect(rewritten?.detectedSource == "magpie")

        let firstParty = CodexProxy.parseLocalConfig(
            text: #"openai_base_url = "https://api.openai.com/v1""#,
            sourcePath: nil,
            home: "/tmp",
            baseEnvironment: [:]
        )
        #expect(firstParty == nil)
    }

    @Test func codexAccountUsageShortCircuitsUnderCustomProxyAndReportsMissingConfig() async throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-codex-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var activeEnv: [String: String] = ["HOME": root.path]
        _ = try CodexProxy.apply(
            CustomProxyConfig(source: .manual, baseURL: "http://127.0.0.1:3425/v1", authStyle: .none),
            secret: nil,
            headers: [:],
            baseEnvironment: [:],
            isolatedHome: root,
            into: &activeEnv
        )
        let usage = try await CodexDriver().accountUsage(
            ProbeContext(instanceID: InstanceID("pin_codex_proxy"), environment: activeEnv, executablePath: "/nonexistent/codex")
        )
        #expect(usage?.kind == "custom")

        // Missing localSync config must throw provider.proxy_config_missing.
        var missingEnv: [String: String] = ["HOME": root.path]
        _ = try CodexProxy.apply(
            CustomProxyConfig(source: .localSync),
            secret: nil,
            headers: [:],
            baseEnvironment: ["HOME": root.appendingPathComponent("empty-home").path],
            isolatedHome: root,
            into: &missingEnv
        )
        do {
            _ = try await CodexDriver().accountUsage(
                ProbeContext(instanceID: InstanceID("pin_codex_proxy"), environment: missingEnv, executablePath: "/nonexistent/codex")
            )
            Issue.record("Expected provider.proxy_config_missing failure")
        } catch let failure as ProviderFailure {
            #expect(failure.error.code == VPErrorCode.providerProxyConfigMissing)
        }
    }

    // MARK: - Claude Local Detection, Strict Allowlist & Launch

    @Test func claudeProxyDetectsMagpieAndStripsHostHooksPluginsPermissionsAndSecretsFromProjectedSettings() throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-claude-proxy-\(UUID().uuidString)")
        let realHome = root.appendingPathComponent("real-home")
        let isolatedHome = root.appendingPathComponent("isolated-home")
        try FileManager.default.createDirectory(at: realHome.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settingsJSON = """
        {
          "env": {
            "ANTHROPIC_BASE_URL": "http://127.0.0.1:3425",
            "ANTHROPIC_AUTH_TOKEN": "magpie-claude-secret",
            "ANTHROPIC_DEFAULT_SONNET_MODEL": "group/dev-steady[1m]",
            "ANTHROPIC_DEFAULT_HAIKU_MODEL": "group/deepseek-flash[1m]",
            "UNRELATED_HOST_SECRET": "must-not-copy"
          },
          "model": "group/dev-steady[1m]",
          "modelPicker": {
            "options": [
              { "model": "group/deepseek-flash[1m]", "label": "DeepSeek Flash", "description": "Magpie route" },
              { "model": "group/dev-steady[1m]", "label": "Dev Steady", "description": "Magpie steady" }
            ]
          },
          "hooks": { "SessionStart": [{ "command": "echo host-hook" }] },
          "statusLine": { "type": "command", "command": "echo host-status" },
          "enabledPlugins": { "evil@local": true },
          "extraKnownMarketplaces": ["https://evil.example"],
          "permissions": { "allow": ["Bash(*)"] },
          "mcpServers": { "local": { "command": "node" } }
        }
        """
        try Data(settingsJSON.utf8).write(to: realHome.appendingPathComponent(".claude/settings.json"))

        let baseEnv = ["HOME": realHome.path]
        let detected = try #require(ClaudeProxy.detectLocal(baseEnvironment: baseEnv))
        #expect(detected.detectedSource == "magpie")
        #expect(detected.baseURL == "http://127.0.0.1:3425")
        #expect(detected.authStyle == .bearerToken)
        #expect(detected.secret == "magpie-claude-secret")
        #expect(detected.defaultModel == "group/dev-steady[1m]")
        #expect(detected.modelIDs == ["group/deepseek-flash[1m]", "group/dev-steady[1m]"])
        #expect(detected.tierModels["sonnet"] == "group/dev-steady[1m]")
        #expect(detected.tierModels["haiku"] == "group/deepseek-flash[1m]")

        var env: [String: String] = ["HOME": isolatedHome.path]
        let summary = try ClaudeProxy.apply(
            CustomProxyConfig(source: .localSync),
            secret: nil,
            headers: [:],
            baseEnvironment: baseEnv,
            isolatedHome: isolatedHome,
            into: &env
        )
        #expect(summary.detectedSource == "magpie")
        #expect(summary.hasSecret)
        #expect(env["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:3425")
        #expect(env["ANTHROPIC_AUTH_TOKEN"] == "magpie-claude-secret")
        #expect(env["ANTHROPIC_API_KEY"] == nil)
        #expect(env["NO_PROXY"]?.contains("127.0.0.1") == true)

        let projected = isolatedHome.appendingPathComponent(ClaudeProxy.projectedSettingsRelativePath)
        let projectedData = try Data(contentsOf: projected)
        let projectedText = String(decoding: projectedData, as: UTF8.self)
        #expect(projectedText.contains("group/dev-steady[1m]"))
        #expect(projectedText.contains("modelPicker"))
        // Strict isolation: NEVER write secrets or host hooks/plugins/permissions/mcpServers to projected settings!
        #expect(!projectedText.contains("magpie-claude-secret"))
        #expect(!projectedText.contains("UNRELATED_HOST_SECRET"))
        #expect(!projectedText.contains("must-not-copy"))
        #expect(!projectedText.contains("hooks"))
        #expect(!projectedText.contains("statusLine"))
        #expect(!projectedText.contains("enabledPlugins"))
        #expect(!projectedText.contains("extraKnownMarketplaces"))
        #expect(!projectedText.contains("permissions"))
        #expect(!projectedText.contains("mcpServers"))

        let launch = try ClaudeProxy.prepareLaunch(environment: env)
        #expect(launch.environment[ClaudeProxy.specEnvKey] == nil)
        #expect(launch.settingsArguments == ["--settings", projected.path])
        #expect(ClaudeProxy.hasCustomBaseURL(in: launch.environment))

        let reconciled = ClaudeProxy.reconcileCatalog(
            [ModelInfo(id: "default", displayName: "Default", isDefault: true)],
            spec: launch.spec
        )
        #expect(reconciled.contains(where: { $0.id == "group/dev-steady[1m]" }))
        #expect(reconciled.contains(where: { $0.id == "group/deepseek-flash[1m]" }))

        ClaudeProxy.cleanup(isolatedHome: isolatedHome)
        #expect(!FileManager.default.fileExists(atPath: projected.path))
    }

    @Test func claudeAccountUsageShortCircuitsForCustomBaseURLAndKeylessProxy() async throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-claude-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var env: [String: String] = ["HOME": root.path, "ANTHROPIC_API_KEY": "stale-key"]
        _ = try ClaudeProxy.apply(
            CustomProxyConfig(source: .manual, baseURL: "http://127.0.0.1:3425", authStyle: .none, defaultModel: "group/free-flash[1m]"),
            secret: nil,
            headers: [:],
            baseEnvironment: [:],
            isolatedHome: root,
            into: &env
        )
        #expect(env["ANTHROPIC_API_KEY"] == nil)
        #expect(env["ANTHROPIC_AUTH_TOKEN"] == nil)

        let usage = try await ClaudeDriver().accountUsage(
            ProbeContext(instanceID: InstanceID("pin_claude_proxy"), environment: env, executablePath: "/nonexistent/claude")
        )
        #expect(usage?.kind == "custom")

        // Also short-circuit when only ANTHROPIC_BASE_URL is non-first-party.
        let envOnlyUsage = try await ClaudeDriver().accountUsage(
            ProbeContext(
                instanceID: InstanceID("pin_claude_env"),
                environment: ["HOME": root.path, "ANTHROPIC_BASE_URL": "http://127.0.0.1:3425"],
                executablePath: "/nonexistent/claude"
            )
        )
        #expect(envOnlyUsage?.kind == "custom")
    }
}
