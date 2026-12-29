import Foundation

/// Browser actions are user-initiated. Reject credentials and OAuth return
/// destinations even if a vendor prints one as a clickable URL.
public enum LoginDestination {
    public enum Interaction: Sendable {
        case browser, pasteCode, optionalPaste, synchronizedMenu, grokMenu, deviceFragment

        public var requiresConfirmedChoice: Bool { self == .synchronizedMenu || self == .grokMenu }
    }

    public static let grokMethods = ["Sign in with Grok Build", "Sign in with Grok"]

    /// A CLI may advertise documentation and fallback URLs on a wider
    /// set of domains. Only explicit authorization endpoints can auto-open.
    private struct Policy: Sendable {
        let interaction: Interaction
        let domains: [String]
        let automatic: [String: Set<String>]
        let redirectedLogin: (host: String, path: String, destination: String)?

        init(_ interaction: Interaction = .browser, domains: [String], automatic: [String: Set<String>] = [:],
             redirectedLogin: (host: String, path: String, destination: String)? = nil) {
            self.interaction = interaction
            self.domains = domains
            self.automatic = automatic
            self.redirectedLogin = redirectedLogin
        }

        func permits(host: String, components: URLComponents) -> Bool {
            if domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
            // The unified Grok CLI prints a Cursor login link with a nested,
            // relative sign-in destination. Allow only that route on this host.
            guard let route = redirectedLogin, host == route.host, components.percentEncodedPath == route.path,
                  let redirects = components.queryItems?.filter({ $0.name.lowercased() == "redirect_uri" }),
                  redirects.count == 1, let value = redirects.first?.value,
                  let target = URLComponents(string: value), target.scheme == nil, target.host == nil,
                  target.percentEncodedPath == route.destination, target.fragment == nil else { return false }
            return !LoginDestination.containsCredentials(target)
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
        "grok": Policy(.grokMenu, domains: ["x.ai", "grok.com"],
            automatic: ["accounts.x.ai": ["/oauth2/authorize", "/oauth/authorize"], "cursor.com": ["/api/auth/login"]],
            redirectedLogin: ("cursor.com", "/api/auth/login", "/loginDeepControl")),
        "kimi": Policy(domains: ["kimi.com", "kimi.ai", "moonshot.cn"],
            automatic: ["www.kimi.com": ["/code/authorize", "/code/login"], "www.kimi.ai": ["/code/authorize", "/code/login"]]),
        "minimax": Policy(domains: ["minimax.cn", "minimax.io", "minimaxi.com"],
            automatic: ["account.minimax.cn": ["/oauth-authorize"], "account.minimax.io": ["/oauth-authorize"]]),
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

    private static func containsCredentials(_ components: URLComponents) -> Bool {
        (components.queryItems ?? []).contains {
            let name = $0.name.lowercased()
            return name.hasSuffix("token") || ["code", "api_key", "authorization", "password", "secret"].contains(name)
        }
    }

    public static func url(_ value: String, driver: String) -> URL? {
        guard value.utf8.count <= 8192,
              let url = URL(string: value, encodingInvalidCharacters: false),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host()?.lowercased(),
              !url.path.lowercased().contains("callback"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              policies[driver]?.permits(host: host, components: components) == true,
              !containsCredentials(components) else { return nil }
        if let fragment = url.fragment, fragment.contains("=") {
            guard interaction(for: driver) == .deviceFragment, fragment.hasPrefix("/device?user_code="),
                  !fragment.contains("&") else { return nil }
        }
        return url
    }
}
