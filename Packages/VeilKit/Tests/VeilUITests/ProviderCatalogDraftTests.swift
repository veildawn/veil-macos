import Testing
import VeilProtocol
import VeilUI

@Suite struct ProviderCatalogDraftTests {
    @Test func presetURLsShowEachSupportedInferenceEndpoint() {
        let kimi = ProviderEndpointDraft.presetURLs(slug: "kimi-code", baseURL: "https://api.kimi.com/coding/v1")
        #expect(kimi == [
            "openai-completions": "https://api.kimi.com/coding/v1/chat/completions",
            "openai-responses": "https://api.kimi.com/coding/v1/responses",
            "anthropic-messages": "https://api.kimi.com/coding/v1/messages",
        ])
        let glm = ProviderEndpointDraft.presetURLs(slug: "glm-coding", baseURL: "https://open.bigmodel.cn/api/coding/paas/v4")
        #expect(glm["openai-responses"] == "https://open.bigmodel.cn/api/v1/responses")
        #expect(glm["anthropic-messages"] == "https://open.bigmodel.cn/api/anthropic/v1/messages")
        let anthropic = ProviderEndpointDraft.presetURLs(slug: "anthropic", baseURL: "https://api.anthropic.com")
        #expect(anthropic == ["anthropic-messages": "https://api.anthropic.com/v1/messages"])
        let openAI = ProviderEndpointDraft.presetURLs(slug: "openai", baseURL: "https://api.openai.com/v1")
        #expect(openAI == [
            "openai-completions": "https://api.openai.com/v1/chat/completions",
            "openai-responses": "https://api.openai.com/v1/responses",
        ])
    }

    @Test func codingPlansNeverAdvertiseMissingProtocolsOrOtherRegions() {
        for plan in CodingPlanPreset.all {
            let urls = ProviderEndpointDraft.presetURLs(slug: plan.slug, baseURL: plan.completions)
            #expect(urls["openai-completions"] == plan.completions + "/chat/completions")
            #expect(urls["openai-responses"] == plan.responses.map { $0 + "/responses" })
            #expect(urls["anthropic-messages"] == plan.messages.map { $0 + "/v1/messages" })
        }
    }

    @Test func addressFieldsIgnoreWhitespaceAndRestoreSavedProtocols() {
        var draft = ProviderEndpointDraft(custom: .init())
        #expect(draft.addresses.isEmpty)
        draft.values = ["openai-responses": " https://proxy.example/v1/responses ", "anthropic-messages": "  "]
        #expect(draft.addresses == ["openai-responses": "https://proxy.example/v1/responses"])
        #expect(draft.invalidAPI == nil)
        draft.values["anthropic-messages"] = "missing-scheme.example"
        #expect(draft.invalidAPI == "anthropic-messages")
        draft.values["anthropic-messages"] = "http://localhost:8080"
        #expect(draft.usesHTTP)
        let restored = ProviderEndpointDraft(custom: .with {
            $0.baseURL = "https://legacy.example"
            $0.apiBaseUrls = draft.addresses
        })
        #expect(restored.addresses == draft.addresses)
        let legacy = ProviderEndpointDraft(custom: .with {
            $0.baseURL = "https://legacy.example"
            $0.api = "anthropic-messages"
        })
        #expect(legacy.addresses == ["anthropic-messages": "https://legacy.example"])
    }

    @Test func refreshingASavedPlanReplacesTheOldCatalogAndKeepsManualAdditions() {
        let saved = VPCustomModelProvider.with {
            $0.baseURL = "https://open.bigmodel.cn/api/coding/paas/v4"
            $0.manualOnly = true
            $0.manualModelIds = ["glm-5.3-flashx", "glm-5.3-flashx-legal", "glm-5.3-flash"]
        }
        var draft = ProviderCatalogDraft(custom: saved, savedIDs: saved.manualModelIds)
        draft.apply(.with { $0.modelIds = ["manual"] }, adding: true)
        draft.apply(.with { $0.modelIds = ["GLM-Next", "GLM-5.3-Flash"] }, adding: false)
        #expect(draft.ids == ["GLM-Next", "GLM-5.3-Flash", "manual"])
        #expect(draft.configuration(baseURL: saved.baseURL).manualModelIds == draft.ids)
    }

    @Test func reviewAndRefreshPreserveDecisions() throws {
        var draft = ProviderCatalogDraft(custom: .init(), savedIDs: [])
        var result = VPProviderCatalogPreviewResponse.with {
            $0.modelIds = ["known", "other"]
            $0.presets = [.with { $0.settings.id = "known"; $0.settings.contextWindow = 64000 }]
        }
        draft.apply(result, adding: false)
        #expect(draft.selected == ["known", "other"])
        #expect(draft.capabilities(for: "known").effective?.contextWindow == 64000)
        #expect(!draft.capabilities(for: "known").isCustomized)
        draft.select(["other"], enabled: false)
        var edit = ModelSettingsDraft(draft.capabilities(for: "known"))
        edit.image = true
        draft.apply(try #require(edit.review.change))
        draft.apply(.with { $0.modelIds = ["manual", "known"] }, adding: true)
        result.modelIds.append("new")
        draft.apply(result, adding: false)
        let config = draft.configuration(baseURL: "https://example.com")
        #expect(config.api.isEmpty && config.supportedApis.isEmpty)
        #expect(config.manualOnly)
        #expect(config.manualModelIds == ["known", "new", "manual"])
        #expect(config.editedModelIds == ["known"])
        #expect(config.models.first?.imageInput == true)
        #expect(config.models.first?.contextWindow == 64000)

        var reopened = ModelSettingsDraft(draft.capabilities(for: "known"))
        #expect(reopened.image)
        reopened.restore()
        draft.apply(try #require(reopened.review.change))
        let reverted = draft.configuration(baseURL: "https://example.com", api: "openai-responses")
        #expect(reverted.editedModelIds.isEmpty)
        #expect(reverted.models.isEmpty)
        draft.select(draft.ids, enabled: false)
        #expect(draft.selected.isEmpty)
    }

    @Test func routeOverridesSurviveRefreshAndOnlyReviewedModelsAreSent() throws {
        let responses = VPCustomModelProvider.responsesAPI
        let messages = VPCustomModelProvider.messagesAPI
        var draft = ProviderCatalogDraft(custom: .init(), savedIDs: [])
        var catalog = VPProviderCatalogPreviewResponse.with {
            $0.modelIds = ["unknown", "a", "both", "native"]
            $0.modelApis = ["a": .with { $0.apis = [messages] },
                            "both": .with { $0.apis = [responses, messages] }, "native": .init()]
        }
        draft.apply(try .init(serializedBytes: catalog.serializedData()), adding: false)
        #expect(draft.selected == ["unknown", "a", "both"])
        draft.select(draft.ids, enabled: true)
        #expect(!draft.isSelected("native"))
        draft.availableAPIs = [responses]
        #expect(draft.selected == ["unknown", "both"])
        draft.setAPI(responses, for: "a")
        #expect(draft.isSelected("a"))
        draft.apply(.with { $0.modelIds = ["manual", "a"] }, adding: true)
        #expect(draft.modelAPIs["a"]?.apis == [messages])
        draft.select(["both"], enabled: false)
        catalog.modelApis["unknown"] = .with { $0.apis = [messages] }
        draft.apply(catalog, adding: false)
        let config = draft.configuration(baseURL: "https://example.org")
        #expect(config.manualModelIds == ["a", "manual"])
        #expect(config.modelApis.keys.sorted() == ["a"])
        #expect(config.modelApiOverrides == ["a": responses])
        #expect(config.models.isEmpty && config.editedModelIds.isEmpty)
        var reopened = ProviderCatalogDraft(custom: config, savedIDs: [])
        #expect(reopened.apis(for: "a") == [responses])
        reopened.setAPI(nil, for: "a")
        #expect(reopened.apis(for: "a") == [messages])
        #expect(reopened.apis(for: "manual") == nil)
    }

    @Test func restorationOnlyTouchesSelectedOverrides() throws {
        let custom = VPCustomModelProvider.with {
            $0.models = ["a", "b", "c"].map { id in .with { $0.id = id; $0.contextWindow = 8192 } }
        }
        var draft = ProviderCatalogDraft(custom: custom, savedIDs: ["a", "b", "c"])
        for id in ["a", "b"] {
            var edit = ModelSettingsDraft(draft.capabilities(for: id))
            edit.context = ""
            draft.apply(try #require(edit.review.change))
        }
        draft.select(["b"], enabled: false)
        let config = draft.configuration(baseURL: "https://example.com", api: "openai-completions")
        #expect(config.editedModelIds == ["a"])
        #expect(config.models.isEmpty)
    }
}
