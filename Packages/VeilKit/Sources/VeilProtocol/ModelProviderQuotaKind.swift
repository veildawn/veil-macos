import Foundation

/// Model providers whose Plan quota and/or prepaid API balance can be queried
/// with a configured inference API key. Distinguishes subscription Plan products
/// (Kimi Coding, MiniMax Coding Plan, MiMo Token Plan), API pay-as-you-go balance,
/// and dual vendors such as Zhipu GLM that support both.
public enum ModelProviderQuotaKind: String, CaseIterable, Sendable {
    case deepseekAPI
    case moonshotAPICN
    case moonshotAPIGlobal
    case kimiCodingPlanCN
    case kimiCodingPlanGlobal
    case minimaxPlanCN
    case minimaxPlanGlobal
    case zhipuCN
    case zhipuGlobal
    case siliconflowCN
    case siliconflowGlobal
    case openrouterAPI
    case stepfunAPI
    case mimoAPI
    case mimoTokenPlan
    case openCodeGoPlan

    private static let builtInProviderKinds: [String: ModelProviderQuotaKind] = [
        "deepseek": .deepseekAPI,
        "moonshotai-cn": .moonshotAPICN,
        "moonshotai": .moonshotAPIGlobal,
        "kimi-coding": .kimiCodingPlanCN,
        "minimax-cn": .minimaxPlanCN,
        "minimax": .minimaxPlanGlobal,
        "zai-coding-cn": .zhipuCN,
        "zai": .zhipuGlobal,
        "siliconflow": .siliconflowCN,
        "openrouter": .openrouterAPI,
        "stepfun": .stepfunAPI,
        "xiaomi": .mimoAPI,
        "xiaomi-token-plan-cn": .mimoTokenPlan,
        "xiaomi-token-plan-ams": .mimoTokenPlan,
        "xiaomi-token-plan-sgp": .mimoTokenPlan,
        "opencode-go": .openCodeGoPlan,
    ]

    public init?(builtInProviderID: String) {
        guard let kind = Self.builtInProviderKinds[builtInProviderID.lowercased()] else { return nil }
        self = kind
    }

    public init?(baseURL: String) {
        guard let parts = URLComponents(string: baseURL),
              let host = parts.host?.lowercased() else { return nil }
        let path = parts.percentEncodedPath.lowercased()
        switch host {
        case "api.deepseek.com": self = .deepseekAPI
        case "api.moonshot.cn": self = .moonshotAPICN
        case "api.moonshot.ai": self = .moonshotAPIGlobal
        case "api.kimi.com" where path.hasPrefix("/coding"): self = .kimiCodingPlanCN
        case "api.kimi.ai" where path.hasPrefix("/coding"): self = .kimiCodingPlanGlobal
        case "api.minimaxi.com", "api.minimax.cn": self = .minimaxPlanCN
        case "api.minimax.io": self = .minimaxPlanGlobal
        case "open.bigmodel.cn", "bigmodel.cn": self = .zhipuCN
        case "api.z.ai": self = .zhipuGlobal
        case "api.siliconflow.cn": self = .siliconflowCN
        case "api.siliconflow.com": self = .siliconflowGlobal
        case "openrouter.ai": self = .openrouterAPI
        case "api.stepfun.com", "api.stepfun.ai": self = .stepfunAPI
        case "api.xiaomimimo.com": self = .mimoAPI
        case "token-plan-cn.xiaomimimo.com", "token-plan-ams.xiaomimimo.com", "token-plan-sgp.xiaomimimo.com":
            self = .mimoTokenPlan
        case "opencode.ai" where path.hasPrefix("/inference/go") || path.hasPrefix("/zen/go"):
            self = .openCodeGoPlan
        default:
            if host.hasSuffix(".bigmodel.cn") { self = .zhipuCN } else { return nil }
        }
    }

    /// Candidate environment variable names in priority order for this product.
    public var builtInEnvVars: [String] {
        switch self {
        case .deepseekAPI: return ["DEEPSEEK_API_KEY"]
        case .moonshotAPICN, .moonshotAPIGlobal: return ["MOONSHOT_API_KEY"]
        case .kimiCodingPlanCN, .kimiCodingPlanGlobal: return ["KIMI_API_KEY"]
        case .minimaxPlanCN: return ["MINIMAX_CN_API_KEY", "MINIMAX_API_KEY"]
        case .minimaxPlanGlobal: return ["MINIMAX_API_KEY"]
        case .zhipuCN: return ["ZAI_CODING_CN_API_KEY"]
        case .zhipuGlobal: return ["ZAI_API_KEY"]
        case .siliconflowCN, .siliconflowGlobal: return ["SILICONFLOW_API_KEY"]
        case .openrouterAPI: return ["OPENROUTER_API_KEY"]
        case .stepfunAPI: return ["STEPFUN_API_KEY"]
        case .mimoAPI: return ["XIAOMI_API_KEY"]
        case .mimoTokenPlan:
            return ["XIAOMI_TOKEN_PLAN_CN_API_KEY", "XIAOMI_TOKEN_PLAN_AMS_API_KEY", "XIAOMI_TOKEN_PLAN_SGP_API_KEY"]
        case .openCodeGoPlan:
            return ["OPENCODE_API_KEY"]
        }
    }

    /// Candidate integration IDs in OpenCode's local auth store.
    public var openCodeIntegrationIDs: [String] {
        switch self {
        case .deepseekAPI: return ["deepseek"]
        case .moonshotAPICN: return ["moonshotai-cn", "moonshotai"]
        case .moonshotAPIGlobal: return ["moonshotai"]
        case .kimiCodingPlanCN, .kimiCodingPlanGlobal: return ["kimi-coding"]
        case .minimaxPlanCN: return ["minimax-cn", "minimax"]
        case .minimaxPlanGlobal: return ["minimax"]
        case .zhipuCN: return ["zai-coding-cn", "zai", "zhipu"]
        case .zhipuGlobal: return ["zai"]
        case .siliconflowCN, .siliconflowGlobal: return ["siliconflow"]
        case .openrouterAPI: return ["openrouter"]
        case .stepfunAPI: return ["stepfun"]
        case .mimoAPI: return ["xiaomi"]
        case .mimoTokenPlan: return ["xiaomi-token-plan-cn", "xiaomi-token-plan-ams", "xiaomi-token-plan-sgp"]
        case .openCodeGoPlan: return ["opencode-go", "opencode"]
        }
    }
}
