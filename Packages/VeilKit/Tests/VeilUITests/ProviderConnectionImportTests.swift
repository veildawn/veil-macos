import Foundation
import Testing
import VeilProtocol
import VeilUI

@Suite struct ProviderConnectionImportTests {
    @Test func selectsOnlyTheActiveResponsesProvider() throws {
        let source = """
        model = 'demo'
        model_provider = "local" # selected
        [model_providers.other]
        base_url = "https://example.org/unused"
        [model_providers.local]
        base_url = 'http://127.0.0.1:8080/v1'
        wire_api = "responses"
        env_key = "IGNORED"
        [model_providers.local.http_headers]
        X-Test = "ignored"
        """
        let draft = try #require(ProviderConnectionImport(data: Data(source.utf8)))
        #expect(draft.api == "openai-responses")
        #expect(draft.baseURL == "http://127.0.0.1:8080/v1")
        #expect(draft.models == ["demo"])
        #expect(ProviderConnectionImport(data: Data(source.utf8), requiredAPI: VPCustomModelProvider.messagesAPI) == nil)
        #expect(ProviderConnectionImport(data: Data(source.replacingOccurrences(of: "responses", with: "chat").utf8)) == nil)
        #expect(ProviderConnectionImport(data: Data(source.replacingOccurrences(of: "local\"", with: "unknown\"").utf8)) == nil)
    }

    @Test func claudeImportsModelsWithoutCredentialsOrHooks() throws {
        let source = """
        {"model":"main","env":{"ANTHROPIC_BASE_URL":"https://example.org/gateway",
         "ANTHROPIC_AUTH_TOKEN":"ignored-token","ANTHROPIC_DEFAULT_SONNET_MODEL":"main",
         "ANTHROPIC_DEFAULT_OPUS_MODEL":"extra","ANTHROPIC_DEFAULT_HAIKU_MODEL":"$SECRET"},
         "hooks":{"run":"ignored-command"}}
        """
        let draft = try #require(ProviderConnectionImport(data: Data(source.utf8)))
        #expect(draft.api == VPCustomModelProvider.messagesAPI)
        #expect(draft.bearer)
        #expect(draft.baseURL == "https://example.org/gateway")
        #expect(draft.models == ["main", "extra"])
        #expect(!String(reflecting: draft).contains("ignored"))
        #expect(ProviderConnectionImport(data: Data(source.utf8), requiredAPI: "openai-responses") == nil)
    }

    @Test func rejectsUnsafeOrAmbiguousEndpoints() {
        for value in ["http://example.org", "https://example.org/?key=value", "https://u:p@example.org",
                      "http://localhost.example.org", "file:///tmp/a", "https://example.org/#token"] {
            #expect(ProviderConnectionImport(data: Data("openai_base_url = '\(value)'".utf8)) == nil)
        }
        let config = "openai_base_url = 'https://example.org'\n"
        #expect(ProviderConnectionImport(data: Data(config.utf8))?.baseURL == "https://example.org")
        #expect(ProviderConnectionImport(data: Data((config + config).utf8)) == nil)
        #expect(ProviderConnectionImport(data: Data(count: ProviderConnectionImport.byteLimit + 1)) == nil)
    }
}
