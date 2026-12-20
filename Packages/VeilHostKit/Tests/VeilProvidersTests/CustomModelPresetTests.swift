import Testing
import VeilEngine
@testable import VeilProviders

@Suite struct CustomModelPresetTests {
    @Test func everyRegisteredRouteKeepsItsOwnFactsAndWireID() {
        var entries = 0
        var mismatches: [String] = []
        CustomModelPreset.registry { provider, names, context, output, image, levels in
            for name in names {
                entries += 1
                let route = provider + "/" + name
                guard let model = CustomModelPreset.match(route)?.settings,
                      model.id == route, model.imageInput == image, model.contextWindow == context,
                      model.maxOutputTokens == output, (try? PiCustomProvider.validated([model])) == [model]
                else {
                    mismatches.append(route)
                    continue
                }
                let wire = model.efforts.map { model.effortValues[$0] ?? $0 }
                if wire != (levels == ["none"] ? [] : levels) { mismatches.append(route) }
            }
        }
        #expect(entries > 0)
        #expect(mismatches.isEmpty)
    }

    @Test func qualifiedChannelAndExactPinTakePrecedence() throws {
        let plain = try #require(CustomModelPreset.match("gpt-5.5"))
        let codex = try #require(CustomModelPreset.match("codex/gpt-5.5"))
        let vercel = try #require(CustomModelPreset.match("vercel/openai/gpt-5.5"))
        #expect(plain.settings.contextWindow == codex.settings.contextWindow)
        #expect(plain.settings.effortValues["off"] == "none")
        #expect(vercel.settings.contextWindow == 1_000_000)
        #expect(vercel.settings.efforts != plain.settings.efforts)
        #expect(vercel.source == "vercel/gpt-5.5")
        #expect(CustomModelPreset.match("step-3.5-flash-2603")?.settings.efforts == ["low", "high"])
        #expect(CustomModelPreset.match("step-3.5-flash")?.settings.efforts == ["low", "medium", "high"])
        #expect(CustomModelPreset.match("grok-4.20-0309-non-reasoning")?.settings.efforts == [])
        #expect(CustomModelPreset.match("inception/mercury-3")?.settings.effortValues["minimal"] == "instant")
    }

    @Test func aliasesAndNewVersionsKeepTheSameVariant() throws {
        for (raw, source) in [
            ("alibaba/Qwen-3-9-Flash", "qwen3.8-flash"),
            ("qwen4.2-max", "qwen4-max"),
            ("qwen3.9-omni-flash", "qwen3.8-omni-flash"),
            ("qwen3.9-27b", "qwen3.8-27b"),
            ("meta/llama-3.4-70b", "llama-3.3-70b"),
            ("qwen4-vl-32b-instruct", "qwen3-vl-32b-instruct"),
            ("xiaomi/mimo-v2.7-pro", "mimo-v2.6-pro"),
            ("mimo-v2.7-flash", "mimo-v2.6-flash"),
            ("doubao-seed-2.3-lite", "doubao-seed-2.1-lite"),
            ("step-3.9-flash", "step-3.7-flash"),
            ("tencent/hy5-flash", "hy4-flash"),
            ("sensenova-6.9-flash-lite", "sensenova-6.8-flash-lite"),
            ("us.anthropic.claude-haiku-4-5-20251001-v1:0", "claude-haiku-4.5"),
            ("global.anthropic.claude-opus-4-6-v1", "claude-opus-4.6"),
            ("person-glm-5-3-flash-261111", "glm-5.3-flash"),
            ("person-deepseek-v4-pro-ga-260813", "deepseek-v4-pro"),
            ("google/gemini-2.5-flash-lite-preview-09-2025", "gemini-2.5-flash-lite"),
            ("moonshotai/kimi-k-3-1-pro:free", "kimi-k3.1-pro"),
            ("MiniMax-M-3-1-Flash", "minimax-m3.1-flash"),
            ("gpt-6.4-astra", "gpt-6.3-astra"),
            ("gpt-6.4-sol", "gpt-6.2-sol"),
            ("gpt-6.4-terra", "gpt-6.1-terra"),
        ] {
            let match = try #require(CustomModelPreset.match(raw), "No preset for \(raw)")
            #expect(match.source == source, "Unexpected source for \(raw)")
            #expect(match.settings.id == raw)
        }
    }

    @Test func excludesOtherSurfacesAndUnknownVariants() {
        for name in ["auto", "gemini-3.1-flash-image", "gemini-2.5-pro-preview-tts",
                     "qwen3-embedding-8b", "gpt-oss-safeguard-20b", "gpt-oss-70b",
                     "deepseek-v3.1-flash", "mimo-v1.8-pro", "qwen3.8-not-a-variant",
                     "qwen3-vl-99b-instruct", "llama-3.4-90b", "vendor/unknown", "glm-5/", ""] {
            #expect(CustomModelPreset.match(name) == nil, "Unexpected preset for \(name)")
        }
    }
}
