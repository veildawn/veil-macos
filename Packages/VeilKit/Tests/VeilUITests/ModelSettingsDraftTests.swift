import Testing
import VeilProtocol
import VeilUI

@Suite struct ModelSettingsDraftTests {
    private let provider = VPCustomModelProvider.with {
        $0.supportsModelSettingsTarget = true
        $0.models = [.with { $0.id = "other"; $0.maxOutputTokens = 500 }]
        $0.presets = [.with {
            $0.settings.id = "known"
            $0.settings.contextWindow = 128_000
            $0.settings.imageInput = true
        }]
    }

    @Test func disablingAndRestoringAPresetProduceDifferentEdits() throws {
        var draft = ModelSettingsDraft(ModelCapabilities(id: "known", custom: provider))
        #expect(!draft.review.canRestore)
        #expect(draft.review.change == nil)
        draft.context = "128k"
        #expect(draft.review.change == nil)
        draft.context = ""
        draft.image = false
        let disable = try #require(draft.review.change).configuration(for: provider)
        #expect(disable.modelSettingsTarget == "known")
        #expect(disable.models == [.with { $0.id = "known" }])

        var saved = provider
        saved.models += disable.models
        var next = ModelSettingsDraft(ModelCapabilities(id: "known", custom: saved))
        #expect(!next.image && next.context.isEmpty)
        #expect(next.review.change == nil)
        #expect(next.review.canRestore)
        next.context = "invalid"
        #expect(next.review.canRestore)
        next.restore()
        #expect(next.image && next.context == "128000")
        let restore = try #require(next.review.change)
        #expect(restore.configuration(for: saved).modelSettingsTarget == "known")
        #expect(restore.configuration(for: saved).models.isEmpty)
        saved.supportsModelSettingsTarget = false
        let legacy = restore.configuration(for: saved)
        #expect(legacy.modelSettingsTarget.isEmpty)
        #expect(legacy.models == provider.models)
    }

    @Test func tokenLimitsAndLegacyReplacement() throws {
        var legacy = provider
        legacy.supportsModelSettingsTarget = false
        legacy.models.append(.with { $0.id = "custom"; $0.contextWindow = 1_000 })
        var draft = ModelSettingsDraft(ModelCapabilities(id: "custom", custom: legacy))
        draft.context = " 1,000 "
        #expect(draft.review.change == nil)
        draft.context = " 100M "
        draft.maxOutput = "64k"
        let config = try #require(draft.review.change).configuration(for: legacy)
        #expect(config.models == provider.models + [.with {
            $0.id = "custom"
            $0.contextWindow = 100_000_000
            $0.maxOutputTokens = 64_000
        }])
        for invalid in ["0", "-1", "1.5k", "k", "101m", "9223372036854775807k", "63k"] {
            draft.context = invalid
            #expect(draft.review.issue == .invalidSettings)
            #expect(draft.review.change == nil)
        }
        draft.context = ""
        #expect(draft.review.change != nil)
        draft.maxOutput = "  "
        let clear = try #require(draft.review.change)
        #expect(clear.configuration(for: legacy).models == provider.models)
    }

    @Test func effortLabelsAndWireValues() throws {
        var draft = ModelSettingsDraft(ModelCapabilities(id: "custom", custom: provider))
        draft.thinking = true
        draft.levels.removeAll { $0.id != "off" }
        #expect(draft.review.issue == .invalidSettings)
        draft.addLevel("high")
        draft.addLevel("low")
        draft.addLevel("low")
        #expect(draft.levels.map(\.id) == ["off", "low", "high"])
        draft.levels[1].name = VeilLabels.effort("high").uppercased()
        #expect(draft.review.issue == .invalidLevels)
        draft.levels[1].name = " Fast "
        draft.levels[2].name = "fast"
        #expect(draft.review.issue == .invalidLevels)
        draft.levels[2].name = ""
        draft.levels[1].value = "not valid"
        #expect(draft.review.change == nil)
        draft.levels[0].value = "off"
        draft.levels[1].value = " instant "
        draft.levels[2].value = "high"
        let config = try #require(draft.review.change).configuration(for: provider)
        #expect(config.models.first?.effortNames == ["low": "Fast"])
        #expect(config.models.first?.effortValues == ["off": "off", "low": "instant"])
        draft.thinking = false
        #expect(draft.review.change == nil)
    }
}
