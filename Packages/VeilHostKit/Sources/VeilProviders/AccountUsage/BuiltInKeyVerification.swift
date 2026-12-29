import Foundation
import VeilEngine
import VeilProtocol

/// Native CLI catalogs can be generated offline. Verify the candidate against
/// the selected vendor before committing it. Never take a URL from CLI output.
extension ModelProviderBinding {
    package static func verifyBuiltInKey(_ key: String, provider: String, driver: String, models: [ModelInfo],
                                         fetch: UsageHTTPFetch?) async throws {
        guard !key.isEmpty, key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw invalid("api_key")
        }
        if let url = credentialChecks[provider] {
            var request = URLRequest(url: URL(string: url)!, timeoutInterval: 15)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            switch provider {
            case "anthropic":
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            case "google": request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            default: request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            }
            let data = try await verificationData(request, driver: driver, key: key, fetch: fetch)
            guard let json = try? JSONValue.parse(data), json["error"] == nil || json["error"] == .null else {
                throw unavailable("verification_failed", driver: driver)
            }
            let valid: Bool = switch provider {
            case "github-copilot": json["login"]?.string?.isEmpty == false && json["id"]?.int != nil
            case "huggingface": json["name"]?.string?.isEmpty == false && json["id"]?.string?.isEmpty == false
            case "openrouter": json["data"]?["label"]?.string != nil
            case "google": json["models"]?.array?.first?["name"]?.string != nil
            default: json["data"]?.array?.first?["id"]?.string != nil
            }
            guard valid else { throw unavailable("verification_failed", driver: driver) }
            return
        }

        let available = models.filter { $0.providerID == provider }
        guard let model = available.first(where: \.isDefault) ?? available.first,
              let upstream = VPModelInfo.upstreamID(model.id, provider: provider) else {
            throw unavailable("verification_failed", driver: driver)
        }
        let plan: String? = switch provider {
        case "kimi-coding": "kimi-code"
        case "zai-coding-cn": "glm-coding"
        case "zai-coding-plan": "zai-coding"
        case "opencode-go": "opencode-go"
        case "xiaomi-token-plan-cn": "mimo-plan-cn"
        case "xiaomi-token-plan-ams": "mimo-plan-ams"
        case "xiaomi-token-plan-sgp": "mimo-plan-sgp"
        case "qwen-token-plan-cn", "qwen-token-plan-individual-cn": "qwen-token-plan"
        case "qwen-token-plan", "qwen-token-plan-individual": "qwen-token-plan-sgp"
        default: DriverRegistry.builtInDescriptors[driver]?.policy.verificationPlans[provider]
        }
        let api: String
        let baseURL: String
        if let plan, let endpoint = CodingPlanPreset.all.first(where: { $0.slug == plan }) {
            api = "openai-completions"
            baseURL = endpoint.completions
        } else if provider == "ant-ling" {
            api = VPCustomModelProvider.messagesAPI
            baseURL = "https://api.ant-ling.com/anthropic"
        } else {
            guard let base = inferenceEndpoints[provider] else { throw unavailable("verification_failed", driver: driver) }
            api = provider == "meta" ? "openai-responses" : "openai-completions"
            baseURL = base
        }
        let extra = available.compactMap { VPModelInfo.upstreamID($0.id, provider: provider) }.filter {
            validModelID($0) && (api != VPCustomModelProvider.messagesAPI || ($0 != "default" && !$0.hasPrefix("-")))
        }
        let candidateIDs = Array(unique([upstream] + extra).prefix(Self.maxProbeModels))
        let config = CustomModelProvider(baseURL: baseURL, api: api, manualModelIDs: candidateIDs)
        if provider == "opencode" || provider == "opencode-go" {
            var lookup = config
            lookup.manualModelIDs = []
            let catalog = try await prepare(id: "veil-verify", config: lookup, key: key, manualOnly: false, driver: driver, fetch: fetch)
            if !catalog.config.modelAPIs.isEmpty {
                let ids = [upstream] + available.compactMap { VPModelInfo.upstreamID($0.id, provider: provider) }
                try await catalog.verifyNativeCatalog(key: key, models: ids, driver: driver, fetch: fetch)
                return
            }
        }
        let candidate = try await prepare(id: "veil-verify", config: config, key: key, manualOnly: true, driver: driver)
        try await candidate.verifyConnection(key: key, driver: driver, fetch: fetch)
    }

    // Only use read-only endpoints that require authentication. Public model
    // directories must not be used to infer key validity.
    private static let credentialChecks = [
        "github-copilot": "https://api.github.com/user",
        "huggingface": "https://huggingface.co/api/whoami-v2",
        "openrouter": "https://openrouter.ai/api/v1/key",
        "google": "https://generativelanguage.googleapis.com/v1beta/models",
        "anthropic": "https://api.anthropic.com/v1/models",
        "openai": "https://api.openai.com/v1/models",
        "deepseek-official": "https://api.deepseek.com/models",
        "deepseek": "https://api.deepseek.com/models",
    ]

    private static let inferenceEndpoints = [
        "xai": "https://api.x.ai/v1",
        "meta": "https://api.meta.ai/v1",
        "poe": "https://api.poe.com/v1",
        "mistral": "https://api.mistral.ai/v1",
        "groq": "https://api.groq.com/openai/v1",
        "cerebras": "https://api.cerebras.ai/v1",
        "zai": "https://api.z.ai/api/paas/v4",
        "minimax": "https://api.minimax.io/v1",
        "minimax-cn": "https://api.minimaxi.com/v1",
        "moonshotai": "https://api.moonshot.ai/v1",
        "moonshotai-cn": "https://api.moonshot.cn/v1",
        "opencode": "https://opencode.ai/inference/openai/v1",
        "vercel-ai-gateway": "https://ai-gateway.vercel.sh/v1",
        "vercel": "https://ai-gateway.vercel.sh/v1",
        "fireworks": "https://api.fireworks.ai/inference/v1",
        "fireworks-ai": "https://api.fireworks.ai/inference/v1",
        "together": "https://api.together.ai/v1",
        "togetherai": "https://api.together.ai/v1",
        "baseten": "https://inference.baseten.co/v1",
        "nvidia": "https://integrate.api.nvidia.com/v1",
        "xiaomi": "https://api.xiaomimimo.com/v1",
    ]
}
