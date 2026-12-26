import Foundation
import VeilProtocol

/// Built-in OpenAI-compatible provider presets. Selecting one fixes the
/// endpoint, name and protocol so the user only supplies an API key.
struct ModelProviderPreset: Identifiable {
    let slug: String
    let name: String
    let baseURL: String

    var id: String { slug }
    var api: String { "openai-completions" }
    var providerID: String { VPCustomModelProvider.idPrefix + slug }

    static let defaultPreset = ModelProviderPreset(slug: "kimi", name: String(localized: "providers.custom.preset.kimi"), baseURL: "https://api.moonshot.cn/v1")

    static let codingPlans: [ModelProviderPreset] = [
        ModelProviderPreset(slug: "kimi-code", name: "Kimi Code", baseURL: "https://api.kimi.com/coding/v1"),
        ModelProviderPreset(slug: "opencode-go", name: "OpenCode Go", baseURL: "https://opencode.ai/inference/go/openai/v1"),
    ]

    static let modelAPIs: [ModelProviderPreset] = [
        ModelProviderPreset(slug: "cohere", name: "Cohere", baseURL: "https://api.cohere.ai/compatibility/v1"),
        ModelProviderPreset(slug: "deepseek", name: "DeepSeek", baseURL: "https://api.deepseek.com/v1"),
        ModelProviderPreset(slug: "doubao", name: String(localized: "providers.custom.preset.doubao"), baseURL: "https://ark.cn-beijing.volces.com/api/v3"),
        ModelProviderPreset(slug: "glm", name: String(localized: "providers.custom.preset.glm"), baseURL: "https://open.bigmodel.cn/api/paas/v4"),
        ModelProviderPreset(slug: "xai", name: "Grok (xAI)", baseURL: "https://api.x.ai/v1"),
        ModelProviderPreset(slug: "hunyuan", name: String(localized: "providers.custom.preset.hunyuan"), baseURL: "https://api.hunyuan.cloud.tencent.com/v1"),
        defaultPreset,
        ModelProviderPreset(slug: "minimax", name: "MiniMax", baseURL: "https://api.minimaxi.com/v1"),
        ModelProviderPreset(slug: "mistral", name: "Mistral AI", baseURL: "https://api.mistral.ai/v1"),
        ModelProviderPreset(slug: "moonshot", name: "Moonshot AI", baseURL: "https://api.moonshot.ai/v1"),
        ModelProviderPreset(slug: "openai", name: "OpenAI", baseURL: "https://api.openai.com/v1"),
        ModelProviderPreset(slug: "qwen", name: String(localized: "providers.custom.preset.qwen"), baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1"),
    ]

    static let platforms: [ModelProviderPreset] = [
        ModelProviderPreset(slug: "baseten", name: "Baseten", baseURL: "https://inference.baseten.co/v1"),
        ModelProviderPreset(slug: "cerebras", name: "Cerebras", baseURL: "https://api.cerebras.ai/v1"),
        ModelProviderPreset(slug: "fireworks", name: "Fireworks AI", baseURL: "https://api.fireworks.ai/inference/v1"),
        ModelProviderPreset(slug: "groq", name: "Groq", baseURL: "https://api.groq.com/openai/v1"),
        ModelProviderPreset(slug: "huggingface", name: "Hugging Face", baseURL: "https://router.huggingface.co/v1"),
        ModelProviderPreset(slug: "nvidia", name: "NVIDIA NIM", baseURL: "https://integrate.api.nvidia.com/v1"),
        ModelProviderPreset(slug: "opencode", name: "OpenCode Zen", baseURL: "https://opencode.ai/inference/openai/v1"),
        ModelProviderPreset(slug: "openrouter", name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1"),
        ModelProviderPreset(slug: "siliconflow", name: String(localized: "providers.custom.preset.siliconflow"), baseURL: "https://api.siliconflow.cn/v1"),
        ModelProviderPreset(slug: "together", name: "Together AI", baseURL: "https://api.together.ai/v1"),
        ModelProviderPreset(slug: "vercel", name: "Vercel AI Gateway", baseURL: "https://ai-gateway.vercel.sh/v1"),
    ]

    static let all = codingPlans + modelAPIs + platforms
    static let customTag = "custom"
}
