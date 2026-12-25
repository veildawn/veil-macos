import Foundation
import Testing
import VeilEngine
import VeilSystem
import VeilToolchain
@testable import VeilProviders

@Suite struct OpenCodeProvidersTests {
    @Test func standaloneAuthenticationUsesTheInstalledCLISyntax() throws {
        let entry = try #require(ProviderManifest.entry(for: "opencode"))
        for target in OpenCodeProviders.accountLoginTargets.keys {
            let v1 = SetupPlanner.login(entry, target: target, installedVersion: "1.19.6")
            let v2 = SetupPlanner.login(entry, target: target, installedVersion: "2.6.4")
            #expect(v1?.steps.first?.arguments == ["auth", "login", "-p", target])
            #expect(v2?.steps.first?.arguments == ["auth", "login", target, "--standalone"])
        }
        #expect(SetupPlanner.login(entry, target: "unknown", installedVersion: "2.6.4") == nil)
    }

    @Test func standaloneLogoutRequiresAnUnambiguousCredential() throws {
        let account: JSONValue = ["id": "openai", "connections": [
            ["type": "credential", "id": "cred_example"], ["type": "env"],
        ]]
        #expect(try OpenCodeDriver.logoutArguments(provider: "google", accounts: [account]) == nil)
        #expect(try OpenCodeDriver.logoutArguments(provider: "openai", accounts: [account])
            == ["auth", "logout", "openai", "cred_example", "--standalone"])
        #expect(throws: DomainError.self) {
            try OpenCodeDriver.logoutArguments(provider: "openai", accounts: [account, account])
        }
    }

    @Test func definitionsAreConsistentWithManifestAndCapabilities() throws {
        let options = OpenCodeProviders.options
        let ids = options.map(\.id)
        #expect(!ids.isEmpty)
        #expect(Set(ids).count == ids.count)

        let entry = try #require(ProviderManifest.entry(for: "opencode"))
        #expect(entry.executable == "opencode")
        #expect(entry.loginCommand == nil)
        #expect(entry.npmPackage == "opencode-ai")
        #expect(entry.homebrewUpdateCommand == "brew upgrade opencode")
        let variants = try #require(entry.loginVariants)

        let subscriptionIDs = Set(options.filter(\.accountLogin).map(\.id))
        #expect(subscriptionIDs == Set(variants.keys))
        for id in subscriptionIDs {
            #expect(variants[id] == "opencode auth login \(id) --standalone")
        }

        let envRegex = /^[A-Z][A-Z0-9_]*$/
        for option in options {
            if let envVar = option.apiKeyEnvVar {
                #expect(envVar.wholeMatch(of: envRegex) != nil)
            }
        }

        let caps = OpenCodeDriver.httpCapabilities
        #expect(caps.loginTargetKind == .modelProvider)
        #expect(caps.modelProviders == options)
        #expect(caps.accountLoginTargets == OpenCodeProviders.accountLoginTargets)
        #expect(caps.steer)
        #expect(caps.resume)
        #expect(caps.rollback)
        #expect(caps.compaction)
        #expect(caps.nativeSubagents)
        #expect(caps.declineFeedbackInApproval)
        #expect(caps.accountUsage)
        #expect(caps.accountUsageRequiresQuota == true)
        #expect(caps.mcp == .http)

        let descriptor = OpenCodeDriver.descriptor
        #expect(!descriptor.supportsPassiveLoginCheck)
        #expect(descriptor.additiveLogin)
        #expect(descriptor.supportsCustomModelProviders)
        #expect(OpenCodeDriver.capabilities.supportsCustomModelProviders == true)
        #expect(OpenCodeDriver.capabilities.nativeSubagents)
        #expect(descriptor.receivesBuiltinMCP)
        #expect(descriptor.supportsCatalogHarvest)
        #expect(descriptor.harvestsSlashCommands)
        #expect(descriptor.apiKeySupport == .modelProviders(
            environmentVariables: OpenCodeProviders.environmentVariables,
            logoutArguments: OpenCodeProviders.logoutArguments
        ))
    }

    @Test func customRoutesPreserveExistingConfigAndUseOnlyKeyReferences() async throws {
        let config = CustomModelProvider(baseURL: "https://gateway.example.com", api: "openai-responses",
            manualModelIDs: ["team/demo"], models: [
                .init(id: "team/demo", efforts: ["off", "high"], effortValues: ["high": "deep"],
                      imageInput: true, contextWindow: 32000, maxOutputTokens: 8192),
            ])
        let remote = try await PiCustomProvider.prepare(id: "veil-gateway", config: config, key: "fixture-key", manualOnly: true)
        let local = try await PiCustomProvider.prepare(id: "veil-local", config: .init(
            baseURL: "http://127.0.0.1:12345", api: "openai-completions", manualModelIDs: ["demo"]),
            key: "", manualOnly: true)
        var env = [
            "VEIL_AGENT_INSTANCE": "ins_fixture", remote.variable: "fixture-key",
            "OPENCODE_CONFIG_CONTENT": #"{"providers":{"existing":{"name":"Existing"}},"permissions":[{"action":"shell","resource":"*","effect":"deny"}]}"#,
        ]
        try PiCustomProvider.inject([remote, local], into: &env, driver: "opencode")
        let profile = try OpenCodeDriver.configureACP(&env)
        #expect(profile.modelProviders == OpenCodeProviders.options + [remote.option, local.option])
        #expect(env[PiCustomProvider.catalogVariable] == nil)
        #expect(env[local.variable] == "local")
        let content = try #require(env["OPENCODE_CONFIG_CONTENT"])
        #expect(!content.contains("fixture-key"))
        let json = try JSONValue.parse(Data(content.utf8))
        #expect(json["permissions"]?.array?.last?["effect"] == "deny")
        let providers = try #require(json["providers"])
        #expect(providers["existing"]?["name"] == "Existing")
        #expect(providers[local.id]?["package"] == "@opencode/ai/providers/openai-compatible")
        let entry = try #require(providers[remote.id])
        #expect(entry["env"]?.array?.first?.string == remote.variable)
        #expect(entry["package"] == "@opencode/ai/providers/openai")
        #expect(entry["settings"]?["baseURL"] == "https://gateway.example.com/v1")
        let model = try #require(entry["models"]?["team/demo"])
        #expect(model["limit"] == ["context": 32000, "output": 8192])
        #expect(model["capabilities"]?["input"] == ["text", "image"])
        #expect(model["variants"] == [["id": "off"], ["id": "high", "body": ["reasoning": ["effort": "deep"]]]])
    }

    @Test func catalogIDsCannotExpandOpenCodeVariables() async throws {
        let provider = try await PiCustomProvider.prepare(id: "veil-gateway", config: .init(
            baseURL: "https://gateway.example.com", api: "openai-completions", manualModelIDs: ["{env:EXAMPLE_KEY}"]),
            key: "fixture", manualOnly: true)
        var env = ["VEIL_AGENT_INSTANCE": "ins_fixture", provider.variable: "fixture"]
        try PiCustomProvider.inject([provider], into: &env, driver: "opencode")
        #expect(throws: ProviderFailure.self) { try OpenCodeDriver.configureACP(&env) }
    }
}
