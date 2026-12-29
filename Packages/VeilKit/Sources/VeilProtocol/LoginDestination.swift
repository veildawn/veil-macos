import Foundation

/// Browser actions are user-initiated. Reject credentials and OAuth return
/// destinations even if a vendor prints one as a clickable URL.
public enum LoginDestination {
    public enum Interaction: Sendable {
        case browser, pasteCode, optionalPaste, synchronizedMenu, deviceFragment
    }

    /// A CLI may advertise documentation and fallback URLs on a wider
    /// set of domains. Only explicit authorization endpoints can auto-open.
    private struct Policy: Sendable {
        let interaction: Interaction
        let domains: [String]
        let automatic: [String: Set<String>]

        init(_ interaction: Interaction = .browser, domains: [String], automatic: [String: Set<String>] = [:]) {
            self.interaction = interaction
            self.domains = domains
            self.automatic = automatic
        }
    }

    private static let policies: [String: Policy] = [
        "antigravity": Policy(.pasteCode, domains: ["accounts.google.com", "antigravity.google"],
            automatic: ["accounts.google.com": ["/o/oauth2/v2/auth", "/o/oauth2/auth"]]),
        "claude": Policy(.optionalPaste, domains: ["claude.ai", "anthropic.com", "claude.com"],
            automatic: ["claude.ai": ["/oauth/authorize"], "console.anthropic.com": ["/oauth/authorize"]]),
        "codex": Policy(domains: ["auth.openai.com", "chatgpt.com"],
            automatic: ["auth.openai.com": ["/oauth/authorize", "/codex/device"]]),
        "trae": Policy(domains: ["trae.cn"]),
        "devin": Policy(.synchronizedMenu, domains: ["devin.ai", "cognition.ai", "devinenterprise.com", "windsurf.com"],
            automatic: ["app.devin.ai": ["/cli/auth", "/oauth/authorize"]]),
        "grok": Policy(domains: ["x.ai", "grok.com"],
            automatic: ["accounts.x.ai": ["/oauth2/authorize", "/oauth/authorize"]]),
        "kimi": Policy(domains: ["kimi.com", "kimi.ai", "moonshot.cn"],
            automatic: ["www.kimi.com": ["/code/authorize", "/code/login"], "www.kimi.ai": ["/code/authorize", "/code/login"]]),
        "kiro": Policy(.deviceFragment, domains: ["kiro.dev", "awsapps.com", "amazonaws.com", "signin.aws", "aws.amazon.com"],
            automatic: ["view.awsapps.com": ["/start/"], "device.sso.us-east-1.amazonaws.com": ["/"]]),
        "zcode": Policy(domains: ["bigmodel.cn", "z.ai", "zhipuai.cn"],
            automatic: ["bigmodel.cn": ["/oauth/authorize"], "z.ai": ["/oauth/authorize"]]),
        "pi": Policy(domains: ["auth.openai.com", "chatgpt.com", "claude.ai", "anthropic.com", "github.com",
               "kimi.com", "kimi.ai", "x.ai", "openrouter.ai", "meta.com"]),
        "opencode": Policy(domains: ["auth.openai.com", "chatgpt.com", "github.com", "x.ai", "poe.com", "gitlab.com"]),
    ]

    public static func interaction(for driver: String) -> Interaction {
        policies[driver]?.interaction ?? .browser
    }

    package static func automaticURL(_ value: String, driver: String) -> URL? {
        guard let url = url(value, driver: driver), let host = url.host(),
              policies[driver]?.automatic[host]?.contains(url.path(percentEncoded: true)) == true else { return nil }
        return url
    }

    public static func url(_ value: String, driver: String) -> URL? {
        guard value.utf8.count <= 8192,
              let url = URL(string: value, encodingInvalidCharacters: false),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host()?.lowercased(),
              policies[driver]?.domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) == true,
              !url.path.lowercased().contains("callback"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              !(components.queryItems ?? []).contains(where: {
                  let name = $0.name.lowercased()
                  return name.hasSuffix("token") || ["code", "api_key", "authorization", "password", "secret"].contains(name)
              }) else { return nil }
        if let fragment = url.fragment, fragment.contains("=") {
            guard interaction(for: driver) == .deviceFragment, fragment.hasPrefix("/device?user_code="),
                  !fragment.contains("&") else { return nil }
        }
        return url
    }
}
