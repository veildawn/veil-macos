import SwiftUI
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilUI

@MainActor @Suite struct ComposerModelLabelTests {
    @Test func wideToolbarDoesNotStretchTheGapsAroundAShortName() throws {
        _ = NSApplication.shared
        let provider = VPProviderInstance.with { $0.driver = "zcode" }
        func width(_ name: String, available: CGFloat) throws -> Int {
            let selection = VPModelSelection.with { $0.model = name; $0.options[VPSelectionOption.effort] = "max" }
            let renderer = ImageRenderer(content: ComposerModelLabel(selection: selection, provider: provider).composerOptionLabel())
            renderer.proposedSize = ProposedViewSize(width: available, height: nil)
            return try #require(renderer.cgImage).width
        }
        let short = try width("GLM-5.4", available: 640)
        #expect(short < 150)
        #expect(try width("GLM-5.4", available: 160) == short)
        let long = String(repeating: "Model ", count: 20)
        #expect(try width(long, available: 640) < 260)
        #expect(try width(long, available: 150) <= 150)
    }

    @Test func planAndAccountAreOnlyInTheDetailsEvenWithTwoSources() {
        let plan = "BigModel Individual Coding Plan"
        let model = VPModelInfo.with {
            $0.providerID = "account:one"
            $0.providerName = plan
            $0.id = "account:one/GLM-5.4"
            $0.displayName = "GLM-5.4 · \(plan)"
            $0.defaultEffort = "max"
            $0.isDefault = true
        }
        let other = VPModelInfo.with {
            $0.id = "account:two/GLM-5.4"
            $0.displayName = "GLM-5.4 · Z.AI"
            $0.providerID = "account:two"
            $0.providerName = "Z.AI"
        }
        let provider = VPProviderInstance.with {
            $0.driver = "zcode"
            $0.displayName = "Studio"
            $0.models = [model, other]
        }
        let label = ComposerModelLabel(selection: .init(), provider: provider)
        #expect(label.name == "GLM-5.4")
        #expect(label.effort == VeilLabels.effort("max"))
        #expect(label.detail == "ZCode · Studio · GLM-5.4 · \(plan) · \(VeilLabels.effort("max"))")
        #expect(VeilLabels.modelWithProvider(model) == model.displayName)
        let selection = ModelCatalog.choose(other, of: provider, from: .init())
        let switched = ComposerModelLabel(selection: selection, provider: provider)
        #expect(switched.name == label.name)
        #expect(switched.detail == "ZCode · Studio · GLM-5.4 · Z.AI")
        #expect(selection.model == other.id)
    }

    @Test(arguments: [
        ("codex", "gpt-5.6-luna", "GPT-5.6-Luna"),
        ("antigravity", "gemini-4-neon", "Gemini 4 Neon"),
        ("grok", "grok-4.7-build-fast", "Grok 4.7 Fast"),
        ("devin", "swe-2-1-medium", "SWE-2.1"),
        ("kiro", "claude-opus-5.5", "Claude Opus 5.5"),
        ("claude", "sonnet", "minimax-cn/MiniMax-M3[1m]"),
        ("kimi", "kimi-code/k3-256k", "K3-256k")
    ])
    func keepsPublishedVariantsAndActiveOptions(driver: String, id: String, name: String) {
        let model = VPModelInfo.with {
            $0.id = id
            $0.displayName = name
            $0.defaultEffort = "medium"
        }
        let provider = VPProviderInstance.with { $0.driver = driver; $0.models = [model] }
        let selection = VPModelSelection.with { $0.model = id; $0.options[VPSelectionOption.effort] = "high" }
        let label = ComposerModelLabel(selection: selection, provider: provider)
        #expect(label.name == name)
        #expect(label.effort == VeilLabels.effort("high"))
        #expect(label.tier == nil)
    }

    @Test func placeholderNamesAndUsageMultiplierStayDistinct() {
        let model = VPModelInfo.with {
            $0.id = "default"
            $0.displayName = "Default (recommended)"
            $0.isDefault = true
            $0.defaultEffort = "default"
            $0.serviceTiers = [.with { $0.id = "fast"; $0.displayName = "Fast" }]
            $0.defaultServiceTier = "fast"
        }
        let provider = VPProviderInstance.with { $0.driver = "claude"; $0.models = [model] }
        let label = ComposerModelLabel(selection: .init(), provider: provider)
        #expect(label.name == VeilLabels.string("model.default"))
        #expect(label.effort == nil)
        #expect(label.tier == VeilLabels.serviceTier(model.serviceTiers[0]))
        #expect(label.detail.contains(model.displayName))
        let auto = VPModelInfo.with { $0.id = "auto"; $0.displayName = "auto" }
        #expect(VeilLabels.compactModelName(auto) == VeilLabels.string("model.auto"))
        let fast = VPModelInfo.with { $0.id = "fast"; $0.displayName = "K3.1 Pro Highspeed 2x Usage Cost" }
        #expect(VeilLabels.compactModelName(fast) == VeilLabels.string("model.highspeed_usage \("K3.1 Pro") \("2")"))
        #expect(VeilLabels.modelWithProvider(fast) == fast.displayName)
    }

    @Test(arguments: ["pi", "dsh", "opencode"])
    func removesOnlyTheKnownSourceAndKeepsNestedModelIDs(_ driver: String) {
        var model = VPModelInfo.with {
            $0.id = driver == "dsh" ? #"["gateway","vendor/model"]"# : "gateway/vendor/model"
            $0.providerID = "gateway"
            $0.providerName = "Studio"
        }
        #expect(VeilLabels.compactModelName(model) == "vendor/model")
        model.displayName = "Model · Preview"
        #expect(VeilLabels.compactModelName(model) == "Model · Preview")
        #expect(VeilLabels.modelWithProvider(model) == "Model · Preview · Studio")
        model.displayName += " · gateway"
        #expect(VeilLabels.compactModelName(model) == "Model · Preview")
        #expect(VeilLabels.modelWithProvider(model) == "Model · Preview · Studio")
    }

    @Test func missingCatalogKeepsAnExplicitSelectionOrIndicatesTheDefault() {
        let provider = VPProviderInstance.with { $0.driver = "codex"; $0.displayName = "Studio" }
        let label = ComposerModelLabel(selection: .init(), provider: provider)
        #expect(label.name == VeilLabels.string("model.default"))
        #expect(label.detail.contains("Studio"))
        #expect(ComposerModelLabel(selection: .init(), provider: nil, placeholder: "None").name == "None")
        let selection = VPModelSelection.with { $0.model = "vendor/custom-v2" }
        #expect(ComposerModelLabel(selection: selection, provider: nil).name == selection.model)
        #expect(ComposerModelLabel(selection: selection, provider: provider).name == selection.model)
    }
}
