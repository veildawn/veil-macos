import Foundation
import VeilEngine
import VeilProtocol

/// Upstream model providers supported by OpenCode (`opencode auth login` / env API keys / `opencode auth logout`)
/// in a single isolated instance.
public enum OpenCodeProviders {
    public static let logoutArguments = ["auth", "logout"]

    public static let oauthNames: [String: String] = [
        "openai": "OpenAI (ChatGPT Plus/Pro)",
        "github-copilot": "GitHub Copilot",
        "xai": "xAI (SuperGrok)",
        "poe": "Poe",
        "gitlab": "GitLab",
    ]

    public static let options: [ModelProviderOption] = [
        // OAuth / subscription providers (some also accept API keys)
        ModelProviderOption(id: "openai", displayName: "OpenAI (ChatGPT Plus/Pro)", accountLogin: true, apiKeyEnvVar: "OPENAI_API_KEY"),
        ModelProviderOption(id: "github-copilot", displayName: "GitHub Copilot", accountLogin: true, apiKeyEnvVar: "GITHUB_TOKEN"),
        ModelProviderOption(id: "xai", displayName: "xAI", accountLogin: true, apiKeyEnvVar: "XAI_API_KEY"),
        ModelProviderOption(id: "poe", displayName: "Poe", accountLogin: true, apiKeyEnvVar: "POE_API_KEY"),
        ModelProviderOption(id: "gitlab", displayName: "GitLab", accountLogin: true, apiKeyEnvVar: nil),

        // API-key providers verified against `opencode 1.19.6` `/provider`
        ModelProviderOption(id: "opencode", displayName: "OpenCode Zen", accountLogin: false, apiKeyEnvVar: "OPENCODE_API_KEY", isOfficial: true),
        ModelProviderOption(id: "opencode-go", displayName: "OpenCode Go", accountLogin: false, apiKeyEnvVar: "OPENCODE_API_KEY", isOfficial: true),
        ModelProviderOption(id: "anthropic", displayName: "Anthropic", accountLogin: false, apiKeyEnvVar: "ANTHROPIC_API_KEY"),
        ModelProviderOption(id: "google", displayName: "Google Gemini", accountLogin: false, apiKeyEnvVar: "GEMINI_API_KEY"),
        ModelProviderOption(id: "openrouter", displayName: "OpenRouter", accountLogin: false, apiKeyEnvVar: "OPENROUTER_API_KEY"),
        ModelProviderOption(id: "deepseek", displayName: "DeepSeek", accountLogin: false, apiKeyEnvVar: "DEEPSEEK_API_KEY"),
        ModelProviderOption(id: "mistral", displayName: "Mistral", accountLogin: false, apiKeyEnvVar: "MISTRAL_API_KEY"),
        ModelProviderOption(id: "groq", displayName: "Groq", accountLogin: false, apiKeyEnvVar: "GROQ_API_KEY"),
        ModelProviderOption(id: "cerebras", displayName: "Cerebras", accountLogin: false, apiKeyEnvVar: "CEREBRAS_API_KEY"),
        ModelProviderOption(id: "zai", displayName: "Z.AI", accountLogin: false, apiKeyEnvVar: "ZHIPU_API_KEY"),
        ModelProviderOption(id: "zai-coding-plan", displayName: "Z.AI Coding Plan", accountLogin: false, apiKeyEnvVar: "ZHIPU_API_KEY"),
        ModelProviderOption(id: "minimax", displayName: "MiniMax", accountLogin: false, apiKeyEnvVar: "MINIMAX_API_KEY"),
        ModelProviderOption(id: "moonshotai", displayName: "Moonshot AI", accountLogin: false, apiKeyEnvVar: "MOONSHOT_API_KEY"),
        ModelProviderOption(id: "moonshotai-cn", displayName: "Moonshot AI (China)", accountLogin: false, apiKeyEnvVar: "MOONSHOT_API_KEY"),
        ModelProviderOption(id: "fireworks-ai", displayName: "Fireworks AI", accountLogin: false, apiKeyEnvVar: "FIREWORKS_API_KEY"),
        ModelProviderOption(id: "togetherai", displayName: "Together AI", accountLogin: false, apiKeyEnvVar: "TOGETHER_API_KEY"),
        ModelProviderOption(id: "vercel", displayName: "Vercel AI Gateway", accountLogin: false, apiKeyEnvVar: "AI_GATEWAY_API_KEY"),
        ModelProviderOption(id: "nvidia", displayName: "NVIDIA NIM", accountLogin: false, apiKeyEnvVar: "NVIDIA_API_KEY"),
        ModelProviderOption(id: "huggingface", displayName: "Hugging Face", accountLogin: false, apiKeyEnvVar: "HF_TOKEN"),
    ]

    public static var accountLoginTargets: [String: String] {
        var result: [String: String] = [:]
        for option in options where option.accountLogin {
            result[option.id] = oauthNames[option.id] ?? option.displayName
        }
        return result
    }

    public static var environmentVariables: [String: String] {
        var result: [String: String] = [:]
        for option in options {
            if let env = option.apiKeyEnvVar, !env.isEmpty {
                result[option.id] = env
            }
        }
        return result
    }
}

extension OpenCodeProviders {
    /// OpenCode 2 reads the key from the named variable. Keep credentials out
    /// of the inline config, including when using a session-local relay.
    static func entry(_ provider: ModelProviderBinding, relay: ProviderRelay?) throws -> [String: Any] {
        let responses = provider.config.api == VPCustomModelProvider.responsesAPI
        let messages = provider.config.api == VPCustomModelProvider.messagesAPI
        let settings = provider.settings
        var models: [String: Any] = [:]
        for id in provider.modelIDs {
            let model = settings[id]
            // OpenCode expands {env:...} and {file:...} before parsing JSON,
            // including in keys supplied by an untrusted model catalog.
            guard !id.contains("{"), model?.effortValues.values.contains(where: { $0.contains("{") }) != true else {
                throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "opencode", "reason": "catalog"])
            }
            var row: [String: Any] = ["name": id]
            if let model {
                var limit: [String: Int] = [:]
                limit["context"] = model.contextWindow
                limit["output"] = model.maxOutputTokens
                if !limit.isEmpty { row["limit"] = limit }
                row["capabilities"] = [
                    "input": model.imageInput ? ["text", "image"] : ["text"],
                    "reasoning": ["supported": !model.efforts.isEmpty],
                ] as [String: Any]
                if !model.efforts.isEmpty {
                    row["variants"] = model.efforts.map { level -> [String: Any] in
                        var variant: [String: Any] = ["id": level]
                        if let value = model.effortValues[level] ?? (level == "off" ? nil : level) {
                            if responses { variant["body"] = ["reasoning": ["effort": value]] }
                            else if messages { variant["body"] = ["output_config": ["effort": value]] }
                            else { variant["body"] = ["reasoning_effort": value] }
                        }
                        return variant
                    }
                }
            }
            models[id] = row
        }
        // OpenCode expands `{env:...}` and `{file:...}` before parsing JSON.
        let safeName = provider.displayName.contains("{") ? provider.id : provider.displayName
        return [
            "name": safeName, "env": [provider.variable],
            "package": messages ? "@opencode/ai/providers/anthropic" :
                (responses ? "@opencode/ai/providers/openai" : "@opencode/ai/providers/openai-compatible"),
            "settings": ["baseURL": relay?.baseURL ?? provider.config.baseURL], "models": models,
        ]
    }
}
