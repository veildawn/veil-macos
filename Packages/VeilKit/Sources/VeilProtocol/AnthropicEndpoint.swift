import Foundation

/// The SDK appends /v1/messages to the base. A separate models path, when
/// specified, is relative to the same origin and never changes inference.
public struct AnthropicEndpoint: Sendable {
    public let slug: String
    public let baseURL: String
    public let name: String?
    public let bearer: Bool
    public let catalogPath: String?
    /// The matching OpenAI-compatible base on the same product and origin.
    public let completions: String?

    private init(_ slug: String, _ baseURL: String, _ name: String? = nil, bearer: Bool = true,
                 chatPath: String? = nil, sharedCatalog: Bool = false) {
        self.slug = slug
        self.baseURL = baseURL
        self.name = name
        self.bearer = bearer
        self.catalogPath = sharedCatalog ? chatPath.map { $0 + "/models" } : nil
        self.completions = chatPath.flatMap { URL(string: $0, relativeTo: URL(string: baseURL))?.absoluteString }
    }

    public static let presets: [Self] = CodingPlanPreset.all.compactMap { plan in
        guard let messages = plan.messages else { return nil }
        return Self(plan.slug, messages, plan.name, bearer: plan.bearer,
                    chatPath: URL(string: plan.completions)?.path, sharedCatalog: plan.bearer)
    } + [
        .init("anthropic", "https://api.anthropic.com", "Anthropic", bearer: false),
        .init("ant-ling", "https://api.ant-ling.com/anthropic", "Ant Ling", bearer: false),
        .init("mimo", "https://api.xiaomimimo.com/anthropic", "Xiaomi MiMo", chatPath: "/v1", sharedCatalog: true),
        .init("deepseek", "https://api.deepseek.com/anthropic", chatPath: "/v1", sharedCatalog: true),
        .init("doubao", "https://ark.cn-beijing.volces.com/api/compatible", chatPath: "/api/v3", sharedCatalog: true),
        .init("xai", "https://api.x.ai", chatPath: "/v1"),
        .init("kimi", "https://api.moonshot.cn/anthropic", chatPath: "/v1", sharedCatalog: true),
        .init("minimax", "https://api.minimaxi.com/anthropic", chatPath: "/v1"),
        .init("moonshot", "https://api.moonshot.ai/anthropic", chatPath: "/v1", sharedCatalog: true),
        .init("qwen", "https://dashscope.aliyuncs.com/apps/anthropic", chatPath: "/compatible-mode/v1", sharedCatalog: true),
        .init("baseten", "https://inference.baseten.co", chatPath: "/v1"),
        .init("fireworks", "https://api.fireworks.ai/inference", chatPath: "/inference/v1"),
        .init("huggingface", "https://router.huggingface.co", chatPath: "/v1"),
        .init("opencode", "https://opencode.ai/inference/anthropic", chatPath: "/inference/openai/v1", sharedCatalog: true),
        .init("openrouter", "https://openrouter.ai/api", chatPath: "/api/v1"),
        .init("siliconflow", "https://api.siliconflow.cn", bearer: false, chatPath: "/v1"),
        .init("vercel", "https://ai-gateway.vercel.sh/claude-code", chatPath: "/v1", sharedCatalog: true),
    ]
}

/// Keep subscription keys on their dedicated product and region. A nil
/// responses URL means the plan is not offered as a Codex preset.
public struct CodingPlanPreset: Sendable {
    public let slug: String
    public let name: String
    public let completions: String
    public let messages: String?
    public let responses: String?
    public let bearer: Bool

    private init(_ slug: String, _ name: String, _ host: String, _ chat: String, _ messages: String?,
                 responses: String? = nil, bearer: Bool = true) {
        let origin = "https://" + host
        self.slug = slug
        self.name = name
        self.completions = origin + chat
        self.messages = messages.map { origin + $0 }
        self.responses = responses.map { origin + $0 }
        self.bearer = bearer
    }

    public static let all: [Self] = [
        .init("kimi-code", "Kimi Code", "api.kimi.com", "/coding/v1", "/coding", responses: "/coding/v1", bearer: false),
        .init("kimi-code-global", "Kimi Code Global", "api.kimi.ai", "/coding/v1", "/coding", responses: "/coding/v1", bearer: false),
        .init("glm-coding", "GLM Coding Plan", "open.bigmodel.cn", "/api/coding/paas/v4", "/api/anthropic", responses: "/api/v1"),
        .init("zai-coding", "Z.AI Coding Plan", "api.z.ai", "/api/coding/paas/v4", "/api/anthropic", responses: "/api/v1"),
        .init("minimax-plan", "MiniMax M Plan", "api.minimax.cn", "/v1", "/anthropic", responses: "/v1"),
        .init("minimax-plan-global", "MiniMax M Plan Global", "api.minimax.io", "/v1", "/anthropic", responses: "/v1"),
        .init("qwen-token-plan", "Qwen Token Plan", "token-plan.cn-beijing.maas.aliyuncs.com",
              "/compatible-mode/v1", "/apps/anthropic", responses: "/compatible-mode/v1"),
        .init("qwen-token-plan-sgp", "Qwen Token Plan SGP", "token-plan.ap-southeast-1.maas.aliyuncs.com",
              "/compatible-mode/v1", "/apps/anthropic"),
        .init("qwen-coding", "Qwen Coding Plan", "coding.dashscope.aliyuncs.com", "/v1", "/apps/anthropic"),
        .init("qwen-coding-global", "Qwen Coding Plan Global", "coding-intl.dashscope.aliyuncs.com", "/v1", "/apps/anthropic"),
        .init("doubao-coding", "Volcengine Ark Coding Plan", "ark.cn-beijing.volces.com",
              "/api/coding/v3", "/api/coding", responses: "/api/coding/v3"),
        .init("tencent-token-plan", "Tencent Token Plan", "tokenhub.tencentmaas.com",
              "/plan/v3", "/plan/anthropic", responses: "/plan/v3"),
        .init("tencent-token-plan-intl", "Tencent Token Plan Global", "tokenhub-intl.tencentmaas.com",
              "/plan/v3", "/plan/anthropic", responses: "/plan/v3"),
        .init("tencent-coding", "Tencent Coding Plan", "api.lkeap.cloud.tencent.com", "/coding/v3", "/coding/anthropic"),
        .init("qianfan-plan", "Baidu Qianfan Token Plan", "qianfan.baidubce.com",
              "/v2/tokenplan/personal", "/anthropic/tokenplan/personal", responses: "/v2/tokenplan/personal"),
        .init("qianfan-plan-team", "Baidu Qianfan Token Plan Enterprise", "qianfan.baidubce.com",
              "/v2/tokenplan/team", "/anthropic/tokenplan/team"),
        .init("qianfan-coding", "Baidu Qianfan Coding Plan", "qianfan.baidubce.com", "/v2/coding", "/anthropic/coding"),
        .init("huawei-plan", "Huawei Cloud MaaS Token Plan", "api.modelarts-maas.com", "/plan/v2", "/plan/anthropic"),
        .init("mimo-plan-cn", "Xiaomi MiMo Token Plan CN", "token-plan-cn.xiaomimimo.com", "/v1", "/anthropic", responses: "/v1"),
        .init("mimo-plan-ams", "Xiaomi MiMo Token Plan AMS", "token-plan-ams.xiaomimimo.com", "/v1", "/anthropic", responses: "/v1"),
        .init("mimo-plan-sgp", "Xiaomi MiMo Token Plan SGP", "token-plan-sgp.xiaomimimo.com", "/v1", "/anthropic", responses: "/v1"),
        .init("step-plan", "StepFun Step Plan", "api.stepfun.com", "/step_plan/v1", "/step_plan"),
        .init("spark-coding", "iFLYTEK Spark Coding Plan", "maas-coding-api.cn-huabei-1.xf-yun.com",
              "/v2", "/anthropic", responses: "/v1"),
        .init("sensenova-plan", "SenseNova Token Plan", "token.sensenova.cn", "/v1", "/anthropic"),
        .init("jdcloud-coding", "JD Cloud Coding Plan", "modelservice.jdcloud.com", "/coding/openai/v1", "/coding/anthropic"),
        .init("jdcloud-token-plan", "JD Cloud Token Plan", "modelservice.jdcloud.com", "/tokenPlan/openai/v1", nil),
        .init("ctyun-plan", "China Telecom Token Plan", "ai.ctaigw.cn", "/coding/v1", "/coding"),
        .init("cucloud-gzgy2", "Unicom Cloud Coding Plan GZGY2", "aigw-gzgy2.cucloud.cn:8443", "/v1", ""),
        .init("cucloud-jnzs5", "Unicom Cloud Coding Plan JNZS5", "aigw-jnzs5.cucloud.cn:8443", "/v1", ""),
        .init("scnet-plan", "SCNet Token Plan", "api.scnet.cn", "/api/llm/v1", "/api/llm/anthropic"),
        .init("mthreads-coding", "Moore Threads Coding Plan", "coding-plan-endpoint.kuaecloud.net", "/v1", ""),
        .init("ucloud-coding", "UCloud Coding Plan", "api.modelverse.cn", "/v1", ""),
        .init("infini-plan", "Infinigence Token Plan", "cloud.infini-ai.com", "/maas/coding/v1", "/maas/coding"),
        .init("qiniu-plan", "Qiniu Token Plan", "api.qnaigc.com", "/v1", ""),
        .init("opencode-go", "OpenCode Go", "opencode.ai", "/inference/go/openai/v1", "/inference/go/anthropic",
              responses: "/inference/go/openai/v1"),
    ]
}
