import Testing
import VeilProtocol
import VeilUI

@Suite struct ProviderCatalogDraftTests {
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
