import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct ZCodeProviderCatalogTests {
    private let base = "https://open.bigmodel.cn/api/coding/paas/v4"
    private let download = "https://cdn-zcode.z.ai/zcode/assets/zcode-builtin-production-r123-test.json"

    private func release(_ entries: [JSONValue], rules: [JSONValue] = []) -> JSONValue {
        ["schemaVersion": 1, "revision": 123, "config": [
            "providerConfigRules": ["templateRules": .array(entries)],
            "modelConfigRules": ["templateModelRules": .array(rules)],
        ]]
    }

    private func template(_ id: String, _ models: [String], api: String = "anthropic-messages") -> JSONValue {
        ["templateId": .string(id), "config": [
            "api": ["type": .string(api), "baseUrl": "https://untrusted.example"],
            "builtinModelIds": .array(models.map(JSONValue.string)),
        ]]
    }

    @Test func previewMatchesProductAndRegionOnlyForAutomaticPresets() {
        func templates(_ base: String) -> [String]? {
            VPProviderCatalogPreviewRequest.with { $0.baseURL = base }.catalogTemplates
        }
        #expect(templates(base) == ["bigmodel-api"])
        #expect(templates("https://open.bigmodel.cn/api/paas/v4") == ["bigmodel-standard-api"])
        #expect(templates("https://api.z.ai/api/coding/paas/v4") == ["zai-api"])
        #expect(templates("https://api.kimi.com/coding/v1") == ["kimi-code-cn"])
        #expect(templates("https://api.kimi.ai/coding/v1") == ["kimi-code-intl"])
        #expect(templates("https://tokenhub.tencentmaas.com/plan/v3") == nil)
        #expect(templates("https://gateway.invalid/api/coding/paas/v4") == nil)
        var request = VPProviderCatalogPreviewRequest.with { $0.baseURL = base }
        request.apiBaseUrls = ["openai-completions": base]
        #expect(request.catalogTemplates == nil)
        request.apiBaseUrls = [:]
        request.manualIds = ["manual"]
        #expect(request.catalogTemplates == nil)
        request.manualIds = []
        request.api = "openai-completions"
        #expect(request.catalogTemplates == nil)
    }

    @Test func codingPlanUsesTheCurrentTemplateWithoutAccountOrStandardModels() throws {
        let entries = [
            template("bigmodel-standard-api", ["glm-5.3-flashx", "glm-5.3-flashx-legal"]),
            template("bigmodel-api", ["GLM-Next", "GLM-5.3-Flash", "GLM-Next", "disabled"]),
            template("zai-api", ["global"]),
        ]
        let catalog = try ProviderTemplateCatalog.parse(release(entries, rules: [
            ["templateId": "bigmodel-api", "modelId": "disabled", "config": ["enabled": false]],
            ["templateId": "bigmodel-api", "modelId": "stale", "config": ["enabled": true]],
            ["templateId": "zai-api", "modelId": "GLM-Next", "config": ["enabled": false]],
        ]), templates: ["bigmodel-api"])
        #expect(catalog.modelIDs == ["GLM-Next", "GLM-5.3-Flash"])
        #expect(catalog.modelAPIs.isEmpty)
    }

    @Test func splitTemplatesMergeSupportedAPIsInVeilOrder() throws {
        let ids = try #require(ProviderCatalogTemplates.byBaseURL["https://opencode.ai/inference/go/openai/v1"])
        let catalog = try ProviderTemplateCatalog.parse(release([
            template("opencode-go-messages", ["both", "messages"]),
            template("opencode-go-responses", ["responses"], api: "openai-responses"),
            template("opencode-go-chat", ["chat", "both"], api: "openai-chat-completions"),
            template("opencode-zen-chat", ["another-product"], api: "openai-chat-completions"),
        ]), templates: ids)
        #expect(catalog.modelIDs == ["chat", "both", "responses", "messages"])
        #expect(catalog.modelAPIs["both"] == ["openai-completions", "anthropic-messages"])
        #expect(catalog.modelAPIs["messages"] == ["anthropic-messages"])
        #expect(catalog.modelAPIs["responses"] == ["openai-responses"])
    }

    @Test func missingOrMalformedCatalogNeverSuppliesFallbackIDs() throws {
        let row = template("bigmodel-api", ["one"])
        for data in [JSONValue.null, release([]), release([row, row]), release([template("bigmodel-api", [])]),
                     release([template("bigmodel-api", ["bad id"])]), release([template("bigmodel-standard-api", ["other"])])] {
            #expect(throws: DomainError.self) {
                try ProviderTemplateCatalog.parse(data, templates: ["bigmodel-api"])
            }
        }
    }

    @Test func invalidDownloadAddressesNeverReceiveARequest() async {
        for url in ["http://cdn-zcode.z.ai/zcode/assets/zcode-builtin-production-test.json",
                    "https://cdn-zcode.z.ai.example/zcode/assets/zcode-builtin-production-test.json",
                    "https://cdn-zcode.z.ai@evil.example/zcode/assets/zcode-builtin-production-test.json",
                    "https://cdn-zcode.z.ai/zcode/assets/zcode-builtin-test-r8.json", download + "?redirect=1", ""] {
            await #expect(throws: DomainError.self) {
                try await ProviderTemplateCatalog.load(templates: ["bigmodel-api"]) { request in
                    #expect(request.url == ProviderTemplateCatalog.configURL)
                    let config: JSONValue = ["code": 0, "data": ["configs": ["builtin_provider_config_json": .string(url)]]]
                    return (200, try config.serialized())
                }
            }
        }
    }

    /// One opt-in public download for all matched presets. No local installation or API key.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_ZCODE_PUBLIC_CATALOG_LIVE"] == "1"))
    func liveTemplatesResolveFromOnePublicRelease() async throws {
        let data = OSAllocatedUnfairLock(initialState: Data())
        let templates = try #require(ProviderCatalogTemplates.byBaseURL[base])
        let glm = try await ProviderTemplateCatalog.load(templates: templates) { request in
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let response = try await ProviderCatalogHTTP.fetch(request, skipVerification: false)
            if request.url?.host == "cdn-zcode.z.ai" { data.withLock { $0 = response.1 } }
            return response
        }
        let document = try JSONValue.parse(data.withLock { $0 })
        #expect(!glm.modelIDs.isEmpty)
        for (url, ids) in ProviderCatalogTemplates.byBaseURL {
            let catalog = try ProviderTemplateCatalog.parse(document, templates: ids)
            #expect(!catalog.modelIDs.isEmpty, "Empty catalog for \(url)")
        }
    }
}
