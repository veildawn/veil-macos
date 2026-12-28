import Foundation
import VeilProtocol

/// One choice per product and region. The host checks its available routes.
struct ModelProviderPreset: Identifiable {
    let slug: String
    let name: String
    let baseURL: String

    var id: String { slug }
    var providerID: String { VPCustomModelProvider.idPrefix + slug }

    static let defaultPreset = ModelProviderPreset(slug: "kimi", name: String(localized: "providers.custom.preset.kimi"), baseURL: "https://api.moonshot.cn/v1")

    private static func planTitle(_ plan: CodingPlanPreset) -> String {
        switch plan.slug {
        case "glm-coding": String(localized: "providers.custom.plan.glm-coding")
        case "doubao-coding": String(localized: "providers.custom.plan.doubao-coding")
        case "qwen-token-plan": String(localized: "providers.custom.plan.qwen-token-plan")
        case "qwen-token-plan-sgp": String(localized: "providers.custom.plan.qwen-token-plan-sgp")
        case "qwen-coding": String(localized: "providers.custom.plan.qwen-coding")
        case "qwen-coding-global": String(localized: "providers.custom.plan.qwen-coding-global")
        case "tencent-token-plan": String(localized: "providers.custom.plan.tencent-token-plan")
        case "tencent-token-plan-intl": String(localized: "providers.custom.plan.tencent-token-plan-intl")
        case "tencent-coding": String(localized: "providers.custom.plan.tencent-coding")
        case "qianfan-plan": String(localized: "providers.custom.plan.qianfan-plan")
        case "qianfan-plan-team": String(localized: "providers.custom.plan.qianfan-plan-team")
        case "qianfan-coding": String(localized: "providers.custom.plan.qianfan-coding")
        case "huawei-plan": String(localized: "providers.custom.plan.huawei-plan")
        case "step-plan": String(localized: "providers.custom.plan.step-plan")
        case "spark-coding": String(localized: "providers.custom.plan.spark-coding")
        case "sensenova-plan": String(localized: "providers.custom.plan.sensenova-plan")
        case "mimo-plan-cn": String(localized: "providers.custom.plan.mimo-plan-cn")
        case "mimo-plan-ams": String(localized: "providers.custom.plan.mimo-plan-ams")
        case "mimo-plan-sgp": String(localized: "providers.custom.plan.mimo-plan-sgp")
        case "jdcloud-coding": String(localized: "providers.custom.plan.jdcloud-coding")
        case "jdcloud-token-plan": String(localized: "providers.custom.plan.jdcloud-token-plan")
        case "ctyun-plan": String(localized: "providers.custom.plan.ctyun-plan")
        case "cucloud-gzgy2": String(localized: "providers.custom.plan.cucloud-gzgy2")
        case "cucloud-jnzs5": String(localized: "providers.custom.plan.cucloud-jnzs5")
        case "scnet-plan": String(localized: "providers.custom.plan.scnet-plan")
        case "mthreads-coding": String(localized: "providers.custom.plan.mthreads-coding")
        case "ucloud-coding": String(localized: "providers.custom.plan.ucloud-coding")
        case "infini-plan": String(localized: "providers.custom.plan.infini-plan")
        case "qiniu-plan": String(localized: "providers.custom.plan.qiniu-plan")
        default: plan.name
        }
    }

    static let codingPlans = CodingPlanPreset.all.map {
        ModelProviderPreset(slug: $0.slug, name: planTitle($0), baseURL: $0.completions)
    }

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

    static let additionalAPIs: [ModelProviderPreset] = {
        let listed = Set((codingPlans + modelAPIs + platforms).map(\.slug))
        return AnthropicEndpoint.presets.filter { !listed.contains($0.slug) }.map {
            ModelProviderPreset(slug: $0.slug, name: $0.name ?? $0.slug, baseURL: $0.completions ?? $0.baseURL)
        }
    }()

    var isCodingPlan: Bool { Self.codingPlans.contains { $0.slug == slug } }

    func supports(_ required: String?) -> Bool {
        guard let required else { return true }
        let messages = AnthropicEndpoint.presets.first { $0.slug == slug }
        if required == VPCustomModelProvider.messagesAPI { return messages != nil }
        if required == VPCustomModelProvider.responsesAPI, let plan = CodingPlanPreset.all.first(where: { $0.slug == slug }) {
            return plan.responses != nil
        }
        return messages == nil || messages?.completions != nil
    }

    static let all = codingPlans + modelAPIs + additionalAPIs + platforms
    static let customTag = "custom"
}
