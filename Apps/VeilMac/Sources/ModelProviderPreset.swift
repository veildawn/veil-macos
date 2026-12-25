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

    static let china: [ModelProviderPreset] = [
        ModelProviderPreset(slug: "kimi", name: "Kimi", baseURL: "https://api.moonshot.cn/v1"),
        ModelProviderPreset(slug: "glm", name: "智谱 GLM", baseURL: "https://open.bigmodel.cn/api/paas/v4"),
        ModelProviderPreset(slug: "minimax", name: "MiniMax", baseURL: "https://api.minimaxi.com/v1"),
        ModelProviderPreset(slug: "deepseek", name: "DeepSeek", baseURL: "https://api.deepseek.com/v1"),
        ModelProviderPreset(slug: "qwen", name: "通义千问 Qwen", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ModelProviderPreset(slug: "doubao", name: "豆包 Doubao", baseURL: "https://ark.cn-beijing.volces.com/api/v3"),
        ModelProviderPreset(slug: "siliconflow", name: "硅基流动 SiliconFlow", baseURL: "https://api.siliconflow.cn/v1"),
        ModelProviderPreset(slug: "hunyuan", name: "腾讯混元 Hunyuan", baseURL: "https://api.hunyuan.cloud.tencent.com/v1"),
    ]

    static let global: [ModelProviderPreset] = [
        ModelProviderPreset(slug: "openai", name: "OpenAI", baseURL: "https://api.openai.com/v1"),
        ModelProviderPreset(slug: "opencode-go", name: "OpenCode Go", baseURL: "https://opencode.ai/inference/go/openai/v1"),
        ModelProviderPreset(slug: "opencode", name: "OpenCode Zen", baseURL: "https://opencode.ai/inference/openai/v1"),
        ModelProviderPreset(slug: "openrouter", name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1"),
        ModelProviderPreset(slug: "moonshot", name: "Moonshot AI", baseURL: "https://api.moonshot.ai/v1"),
        ModelProviderPreset(slug: "xai", name: "Grok (xAI)", baseURL: "https://api.x.ai/v1"),
        ModelProviderPreset(slug: "mistral", name: "Mistral AI", baseURL: "https://api.mistral.ai/v1"),
        ModelProviderPreset(slug: "groq", name: "Groq", baseURL: "https://api.groq.com/openai/v1"),
        ModelProviderPreset(slug: "together", name: "Together AI", baseURL: "https://api.together.ai/v1"),
        ModelProviderPreset(slug: "fireworks", name: "Fireworks AI", baseURL: "https://api.fireworks.ai/inference/v1"),
        ModelProviderPreset(slug: "cerebras", name: "Cerebras", baseURL: "https://api.cerebras.ai/v1"),
        ModelProviderPreset(slug: "vercel", name: "Vercel AI Gateway", baseURL: "https://ai-gateway.vercel.sh/v1"),
        ModelProviderPreset(slug: "huggingface", name: "Hugging Face", baseURL: "https://router.huggingface.co/v1"),
        ModelProviderPreset(slug: "nvidia", name: "NVIDIA NIM", baseURL: "https://integrate.api.nvidia.com/v1"),
        ModelProviderPreset(slug: "baseten", name: "Baseten", baseURL: "https://inference.baseten.co/v1"),
        ModelProviderPreset(slug: "cohere", name: "Cohere", baseURL: "https://api.cohere.ai/compatibility/v1"),
    ]

    static let all: [ModelProviderPreset] = china + global
    static let customTag = "custom"
}
