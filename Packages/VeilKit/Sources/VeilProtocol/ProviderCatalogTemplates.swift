/// Match the exact preset connection address, including the product and region.
/// These are ZCode template identities. The model IDs come from the live release.
public enum ProviderCatalogTemplates {
    public static let byBaseURL: [String: [String]] = {
        let bySlug = [
            "glm-coding": ["bigmodel-api"],
            "zai-coding": ["zai-api"],
            "kimi": ["moonshot-kimi"],
            "kimi-code": ["kimi-code-cn"],
            "kimi-code-global": ["kimi-code-intl"],
            "minimax": ["minimax"],
            "minimax-plan": ["minimax-m-plan-cn"],
            "deepseek": ["deepseek"],
            "qwen": ["qwen-alibaba-model-studio-cn"],
            "qwen-coding": ["qwen-coding-plan-cn"],
            "qwen-token-plan": ["qwen-token-plan-team-cn"],
            "mimo": ["xiaomi-mimo"],
            "mimo-plan-cn": ["xiaomi-mimo-token-plan"],
            "doubao": ["volcengine-ark"],
            "doubao-coding": ["volcengine-coding-plan"],
            "step-plan": ["stepfun-step-plan"],
            "anthropic": ["anthropic"],
            "xai": ["xai"],
            "siliconflow": ["siliconflow-cn"],
            "openrouter": ["openrouter"],
            "opencode": ["opencode-zen-chat", "opencode-zen-responses", "opencode-zen-messages"],
            "opencode-go": ["opencode-go-chat", "opencode-go-responses", "opencode-go-messages"],
        ]
        var result = [
            "https://open.bigmodel.cn/api/paas/v4": ["bigmodel-standard-api"],
            "https://api.openai.com/v1": ["openai"],
        ]
        for preset in AnthropicEndpoint.presets {
            if let ids = bySlug[preset.slug] {
                result[preset.completions ?? preset.baseURL] = ids
            }
        }
        return result
    }()
}

extension VPProviderCatalogPreviewRequest {
    public var catalogTemplates: [String]? {
        guard manualIds.isEmpty, api.isEmpty, apiBaseUrls.isEmpty, !skipCertificateVerification else { return nil }
        return ProviderCatalogTemplates.byBaseURL[baseURL]
    }
}
