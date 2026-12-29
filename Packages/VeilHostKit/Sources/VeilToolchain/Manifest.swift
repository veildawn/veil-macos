import Foundation
import VeilSystem
import VeilProtocol

/// What Veil knows about installing, updating and logging in to each agent
/// CLI (§7.8). Commands come only from this manifest and are always shown to
/// the user in full before anything runs (requirements §7.3 C8). The built-in
/// copy ships with the app; a signed online refresh comes later (PRV-12).
public struct ManifestEntry: Codable, Sendable, Equatable {
    public var driver: String
    public var executable: String
    public var defaultDirectories: [String]
    public var minimumVersion: String
    /// Newest version Veil knows is worth having (ONB-05, ONB-07): below it the
    /// agent is offered an update. Refreshed with the manifest, not by the app
    /// watching release feeds.
    public var recommendedVersion: String?
    public var knownBadVersions: [String]
    /// Official installer, exactly as the vendor documents it.
    public var installCommand: String
    public var installDomains: [String]
    /// The CLI's own updater, for installs Veil can prove are standalone.
    public var updateCommand: String
    /// Where the self-updater's downloads come from, shown before anything runs.
    public var updateDomains: [String]
    /// The full upgrade command for a Homebrew-owned install, when the vendor
    /// is published there; nil means Veil does not update those itself.
    public var homebrewUpdateCommand: String?
    /// The npm package, when the vendor is published on npm. An npm-owned
    /// install updates through the npm next to it: `npm install -g <package>@latest`.
    public var npmPackage: String?
    /// Extra flags appended to `npm install -g <package>@latest` for packages
    /// that ship native lifecycle scripts (e.g. better-sqlite3).
    public var npmUpdateArguments: [String]?
    public var loginCommand: String?
    public var loginVariants: [String: String]?
    /// Exact commands for older major releases, keyed by an allowed login target.
    public var versionedLogins: [Int: [String: String]]?
    public var documentID: String
    /// Prints the version and nothing else happens (PRV-06), e.g. no background self-update.
    public var versionArguments: [String]
    /// Additional arguments passed when launching the CLI in `.configure` mode.
    public var configureArguments: [String]
    /// Whether the vendor's login command accepts interactive terminal input.
    public var loginAcceptsTerminalInput: Bool

    public init(driver: String, executable: String, defaultDirectories: [String], minimumVersion: String, recommendedVersion: String?,
                knownBadVersions: [String], installCommand: String, installDomains: [String], updateCommand: String,
                updateDomains: [String] = [], homebrewUpdateCommand: String? = nil, npmPackage: String? = nil, loginCommand: String?,
                documentID: String, versionArguments: [String] = ["--version"], loginVariants: [String: String]? = nil,
                versionedLogins: [Int: [String: String]]? = nil, npmUpdateArguments: [String]? = nil,
                configureArguments: [String] = [], loginAcceptsTerminalInput: Bool = true) {
        self.loginVariants = loginVariants
        self.versionedLogins = versionedLogins
        self.driver = driver
        self.executable = executable
        self.defaultDirectories = defaultDirectories
        self.minimumVersion = minimumVersion
        self.recommendedVersion = recommendedVersion
        self.knownBadVersions = knownBadVersions
        self.installCommand = installCommand
        self.installDomains = installDomains
        self.updateCommand = updateCommand
        self.updateDomains = updateDomains
        self.homebrewUpdateCommand = homebrewUpdateCommand
        self.npmPackage = npmPackage
        self.npmUpdateArguments = npmUpdateArguments
        self.loginCommand = loginCommand
        self.documentID = documentID
        self.versionArguments = versionArguments
        self.configureArguments = configureArguments
        self.loginAcceptsTerminalInput = loginAcceptsTerminalInput
    }

    func loginCommand(for target: String, installedVersion: String?) -> String? {
        guard let literal = loginVariants?[target] else { return nil }
        if let major = installedVersion.flatMap(SemanticVersion.init)?.components.first,
           let command = versionedLogins?[major]?[target] { return command }
        return literal
    }

    /// Grok Build 1.x has a separate installer and update feed from the unified CLI.
    func usesRetiredChannel(_ version: String?) -> Bool {
        driver == "grok" && version.flatMap(SemanticVersion.init)?.components.first == 1
    }
}

public enum ProviderManifest {
    private static func openCodeLogins(_ command: (String) -> String) -> [String: String] {
        let targets = ["openai", "github-copilot", "xai", "poe", "gitlab"]
        return Dictionary(uniqueKeysWithValues: targets.map { ($0, command($0)) })
    }

    package static let traeArguments = ["-c", "cli_auth_credentials_store=file"]
    private static let traePersonalLogin = (["traecli", "login", "--personal"] + traeArguments).joined(separator: " ")
    private static let traeEnterpriseLogin = (["traecli", "login", "--enterprise"] + traeArguments).joined(separator: " ")

    package static let workBuddyArguments = ["--acp", "--strict-mcp-config", "--setting-sources", "user"]
    private static let workBuddyLogin = (["codebuddy"] + workBuddyArguments).joined(separator: " ")

    /// Official commands as checked against each vendor's documentation on
    /// 2026-12-08; recommended versions and package-manager channels verified
    /// against the vendors' release endpoints on 2026-12-09.
    public static let builtIn: [ManifestEntry] = [
        ManifestEntry(driver: "claude", executable: "claude", defaultDirectories: ["~/.local/bin", "~/.claude/local", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "2.1.0", recommendedVersion: "2.1.340", knownBadVersions: [],
                      installCommand: "curl -fsSL https://claude.ai/install.sh | bash",
                      installDomains: ["claude.ai", "downloads.claude.ai"], updateCommand: "claude update",
                      updateDomains: ["downloads.claude.ai"], homebrewUpdateCommand: "brew upgrade --cask claude-code",
                      npmPackage: "@anthropic-ai/claude-code", loginCommand: "claude auth login", documentID: "agents.claude"),
        ManifestEntry(driver: "codex", executable: "codex", defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin", "~/.bun/bin"],
                      minimumVersion: "0.147.0", recommendedVersion: "0.175.0", knownBadVersions: [],
                      installCommand: "curl -fsSL https://chatgpt.com/codex/install.sh | sh", installDomains: ["chatgpt.com", "github.com"],
                      updateCommand: "codex update", updateDomains: ["github.com"], homebrewUpdateCommand: "brew upgrade --cask codex",
                      npmPackage: "@openai/codex", loginCommand: "codex login", documentID: "agents.codex"),
        ManifestEntry(driver: "trae", executable: "traecli", defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "0.226.0", recommendedVersion: "0.226.0", knownBadVersions: [],
                      installCommand: "curl -fsSL https://trae.cn/trae-cli/install.sh | sh",
                      installDomains: ["trae.cn", "lf-cdn.trae.com.cn"], updateCommand: "traecli update",
                      updateDomains: ["trae.cn", "lf-cdn.trae.com.cn"],
                      loginCommand: traePersonalLogin, documentID: "agents.trae",
                      loginVariants: ["personal": traePersonalLogin, "enterprise": traeEnterpriseLogin],
                      configureArguments: ["--no-daemon"] + traeArguments),
        ManifestEntry(driver: "antigravity", executable: "agy", defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "1.5.31", recommendedVersion: "1.6.1",
                      knownBadVersions: [], installCommand: "curl -fsSL https://antigravity.google/cli/install.sh | bash",
                      installDomains: ["antigravity.google"], updateCommand: AgentSetupRecipe.versionUpdate.rawValue, updateDomains: ["antigravity.google"],
                      homebrewUpdateCommand: "brew upgrade --cask antigravity-cli", loginCommand: "agy acp --login", documentID: "agents.antigravity"),
        ManifestEntry(driver: "kiro", executable: "kiro-cli", defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "3.13.0", recommendedVersion: "3.13.0",
                      knownBadVersions: [], installCommand: "curl -fsSL https://cli.kiro.dev/install | bash", installDomains: ["cli.kiro.dev"],
                      updateCommand: AgentSetupRecipe.percentUpdate.rawValue, updateDomains: ["prod.download.cli.kiro.dev"],
                      homebrewUpdateCommand: "brew upgrade --cask kiro-cli", loginCommand: "kiro-cli login", documentID: "agents.kiro"),
        ManifestEntry(driver: "grok", executable: "grok", defaultDirectories: ["~/.grok/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "2.0.0", recommendedVersion: "2.0.31", knownBadVersions: [],
                      installCommand: "curl -fsSL https://x.ai/cli/unified/install.sh | bash", installDomains: ["x.ai", "storage.googleapis.com"],
                      updateCommand: "grok update --channel unified", updateDomains: ["x.ai", "storage.googleapis.com"],
                      homebrewUpdateCommand: "brew upgrade --cask grok-build", loginCommand: "grok --no-auto-update login",
                      documentID: "agents.grok", versionArguments: ["--no-auto-update", "--version"], configureArguments: ["--no-auto-update"]),
        /// ZCode ships its CLI inside the desktop app bundle; there is no bare
        /// `zcode` on PATH (the driver resolves ZCode.app itself). The Homebrew
        /// cask is the vendor's own distribution (`cdn-zcode.z.ai`); installs
        /// through it auto-update themselves, and Veil cannot prove ownership of
        /// an .app in /Applications, so updates stay manual either way.
        /// The login variants run only in the selected Veil instance.
        ManifestEntry(driver: "zcode", executable: "zcode", defaultDirectories: [], minimumVersion: "0.18.4",
                      recommendedVersion: nil, knownBadVersions: [],
                      installCommand: "brew install --cask zcode",
                      installDomains: ["cdn-zcode.z.ai", "github.com", "ghcr.io"],
                      updateCommand: "brew upgrade --cask zcode", updateDomains: ["cdn-zcode.z.ai", "github.com", "ghcr.io"],
                      homebrewUpdateCommand: "brew upgrade --cask zcode", loginCommand: "zcode login bigmodel", documentID: "agents.zcode",
                      loginVariants: ["bigmodel": "zcode login bigmodel", "zai": "zcode login zai"]),
        /// kimi-code is a Homebrew formula (not a cask). The install script and
        /// the self-updater download from the same domain, whose global mirror
        /// is code.kimi.ai; `kimi upgrade` picks the right command per install
        /// source itself (checked against the vendor's documentation 2026-12-09).
        ManifestEntry(driver: "kimi", executable: "kimi", defaultDirectories: ["~/.kimi-code/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "2.10.1", recommendedVersion: "2.10.1", knownBadVersions: [],
                      installCommand: "curl -fsSL https://code.kimi.com/kimi-code/install.sh | bash",
                      installDomains: ["code.kimi.com", "code.kimi.ai"], updateCommand: AgentSetupRecipe.nativeUpgrade.rawValue,
                      updateDomains: ["code.kimi.com", "code.kimi.ai"], homebrewUpdateCommand: "brew upgrade kimi-code",
                      npmPackage: "@moonshot-ai/kimi-code", loginCommand: "kimi login", documentID: "agents.kimi",
                      loginVariants: ["mainland-cn": "kimi login --region mainland-cn", "global": "kimi login --region global"],
                      loginAcceptsTerminalInput: false),
        ManifestEntry(driver: "pi", executable: "pi", defaultDirectories: ["~/.local/bin", "~/.pi/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "1.7.0", recommendedVersion: "1.7.0", knownBadVersions: [],
                      installCommand: AgentSetupRecipe.singleKeyInstall.rawValue,
                      installDomains: ["pi.dev", "github.com", "registry.npmjs.org"], updateCommand: "pi update",
                      updateDomains: ["pi.dev", "github.com"], homebrewUpdateCommand: "brew upgrade pi-coding-agent", npmPackage: "@earendil-works/pi-coding-agent",
                      loginCommand: nil, documentID: "agents.pi",
                      loginVariants: [
                          "openai-codex": "pi auth login openai-codex",
                          "openai": "pi auth login openai",
                          "anthropic": "pi auth login anthropic",
                          "github-copilot": "pi auth login github-copilot",
                          "kimi-coding": "pi auth login kimi-coding",
                          "xai": "pi auth login xai",
                          "openrouter": "pi auth login openrouter",
                          "meta": "pi auth login meta",
                      ]),
        ManifestEntry(driver: "opencode", executable: "opencode",
                      defaultDirectories: ["~/.opencode/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin", "~/.bun/bin"],
                      minimumVersion: "2.6.6", recommendedVersion: "2.6.6", knownBadVersions: [],
                      installCommand: AgentSetupRecipe.installerBar.rawValue,
                      installDomains: ["opencode.ai", "github.com"], updateCommand: "opencode upgrade --method curl",
                      updateDomains: ["opencode.ai", "github.com"], homebrewUpdateCommand: "brew upgrade opencode",
                      npmPackage: "opencode-ai", loginCommand: nil, documentID: "agents.opencode",
                      loginVariants: openCodeLogins { "opencode auth login \($0) --standalone" },
                      versionedLogins: [1: openCodeLogins { "opencode auth login -p \($0)" }]),
        ManifestEntry(driver: "dsh", executable: "dsh",
                      defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin",
                                           "/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin",
                                           "~/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin"],
                      minimumVersion: "0.3.0-rc.4", recommendedVersion: "0.3.0-rc.4", knownBadVersions: [],
                      installCommand: "npm install -g @deepseek-ai/dsh@latest", installDomains: ["registry.npmjs.org"],
                      updateCommand: "npm install -g @deepseek-ai/dsh@latest", updateDomains: ["registry.npmjs.org"],
                      npmPackage: "@deepseek-ai/dsh", loginCommand: nil, documentID: "agents.dsh"),
        // The standalone CLI speaks ACP v1 directly. The desktop launcher and
        // its private harness have different authentication and version rules.
        ManifestEntry(driver: "workbuddy", executable: "codebuddy",
                      defaultDirectories: ["~/.local/bin", "~/.cbc/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin", "~/.bun/bin"],
                      minimumVersion: "2.192.0", recommendedVersion: "2.192.0", knownBadVersions: [],
                      installCommand: "npm install -g @tencent-ai/codebuddy-code@latest", installDomains: ["registry.npmjs.org"],
                      updateCommand: "codebuddy update", updateDomains: ["registry.npmjs.org", "www.codebuddy.ai"],
                      npmPackage: "@tencent-ai/codebuddy-code",
                      loginCommand: workBuddyLogin, documentID: "agents.workbuddy",
                      loginVariants: ["mainland-cn": workBuddyLogin, "global": workBuddyLogin],
                      loginAcceptsTerminalInput: false),
        ManifestEntry(driver: "devin", executable: "devin",
                      defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/Applications/Devin.app/Contents/Resources/app/extensions/windsurf/devin/bin"],
                      minimumVersion: "3000.17.20", recommendedVersion: "3000.17.20", knownBadVersions: [],
                      installCommand: "curl -fsSL https://cli.devin.ai/install.sh | bash",
                      installDomains: ["cli.devin.ai", "static.devin.ai"],
                      updateCommand: AgentSetupRecipe.transferUpdate.rawValue, updateDomains: ["static.devin.ai"],
                      homebrewUpdateCommand: "brew upgrade --cask devin-cli",
                      loginCommand: "devin --process-model in-process auth login",
                      documentID: "agents.devin",
                      configureArguments: ["--process-model", "in-process"]),
        ManifestEntry(driver: "minimax", executable: "mcode",
                      defaultDirectories: ["~/.minimax-code/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin", "~/.bun/bin"],
                      minimumVersion: "0.9.3", recommendedVersion: "0.9.3", knownBadVersions: [],
                      installCommand: "curl -fsSL https://filecdn.minimax.chat/public/install.sh | bash",
                      installDomains: ["filecdn.minimax.chat", "registry.npmjs.org", "nodejs.org", "registry.npmmirror.com", "npmmirror.com"],
                      updateCommand: "mcode update",
                      updateDomains: ["registry.npmjs.org", "registry.npmmirror.com"],
                      npmPackage: "@minimax-ai/code",
                      loginCommand: "mcode login --no-browser", documentID: "agents.minimax",
                      loginVariants: ["mainland-cn": "mcode login --region cn --no-browser",
                                      "global": "mcode login --region global --no-browser"],
                      npmUpdateArguments: ["--ignore-scripts=false", "--include=optional",
                                           "--allow-scripts=@minimax-ai/code,better-sqlite3"],
                      loginAcceptsTerminalInput: false),
    ]

    /// Only built-in, exact commands can opt into menu-specific responses.
    public enum PromptPolicy: Sendable {
        case standard
        case singleKeyInstall(choices: String, launchPrompt: String)
        case nativeUpgrade(installCommand: String)
    }

    public static func promptPolicy(driver: String, command: String) -> PromptPolicy {
        guard let entry = entry(for: driver) else { return .standard }
        switch AgentSetupRecipe(rawValue: command) {
        case .singleKeyInstall where command == entry.installCommand:
            return .singleKeyInstall(choices: "y Install Pi (default)\nn Do nothing", launchPrompt: "Start pi now? [Y/n]")
        case .nativeUpgrade where command == entry.updateCommand: return .nativeUpgrade(installCommand: entry.installCommand)
        default: return .standard
        }
    }

    public static func entry(for driver: String) -> ManifestEntry? { builtIn.first { $0.driver == driver } }
}

/// How an installed CLI is owned, which decides how (and whether) Veil may
/// update it (§7.8). Only an owner that provably manages the install updates it.
public enum InstallOwnership: Equatable, Sendable {
    case standalone
    case homebrew(prefix: String)
    case packageManager(root: String)
    /// A version manager (mise, asdf, …) pins the exact version; updating
    /// behind its back would fight it, so Veil only points at the manual way.
    case versionManager
    case unknown

    /// Path fragments of version managers that pin exact tool versions.
    private static let versionManagerMarkers = [
        "/mise/installs/", "/.asdf/installs/", "/.volta/", "/.rtx/installs/", "/.proto/tools/",
        "/.pyenv/", "/.rbenv/", "/.nix-profile/", "/nix/store/", "/.cargo/", "/.local/share/uv/",
    ]
    /// Node version managers only switch the runtime. They never pin the npm
    /// packages installed globally under one runtime, so those keep their npm
    /// owner, which the planner resolves next to the executable.
    static func isManagedNodePath(_ path: String) -> Bool {
        ["/.nvm/", "/.fnm/", "/.nodenv/", "/fnm/node-versions/"].contains { path.contains($0) }
    }

    public static func detect(executable: String, fileManager: FileManager = .default) -> InstallOwnership {
        // The whole symlink chain, so shims and bin links land where the bytes
        // actually are; only the target's location proves ownership.
        let path = (executable as NSString).resolvingSymlinksInPath
        // Version managers first: their npm shims resolve inside the manager's
        // own tree, node_modules and all, but the pin still owns the version.
        for marker in versionManagerMarkers where path.contains(marker) { return .versionManager }
        let packageRoot = path.range(of: "/node_modules/").map { String(path[..<$0.lowerBound]) }
        if isManagedNodePath(path), packageRoot?.hasSuffix("/lib") != true { return .versionManager }
        // Check node_modules before Homebrew: `brew install node` puts global
        // npm packages under /opt/homebrew/lib/node_modules/...
        if let packageRoot { return .packageManager(root: packageRoot) }
        for prefix in ["/opt/homebrew/", "/usr/local/Cellar/", "/usr/local/Caskroom/", "/usr/local/Homebrew/"] where path.hasPrefix(prefix) {
            return .homebrew(prefix: prefix)
        }
        guard !path.contains(".app/"), !path.hasSuffix(".app") else { return .unknown }
        let directory = (path as NSString).deletingLastPathComponent
        let home = (NSHomeDirectory() as NSString).resolvingSymlinksInPath
        let homePrefix = home.hasSuffix("/") ? home : home + "/"
        if fileManager.isWritableFile(atPath: directory), path.hasPrefix(homePrefix) { return .standalone }
        return .unknown
    }
}

/// Fixed public metadata sources. No command, download URL or credential is
/// supplied by a feed or selected by a client.
public struct ReleaseSource: Hashable, Sendable {
    public enum Format: Hashable, Sendable {
        case json, text, formula, cask
        case appBundleYAML(bundleID: String, fallbackCask: String)
    }
    public var bundleID: String? {
        guard case let .appBundleYAML(id, _) = format else { return nil }
        return id
    }

    #if arch(arm64)
    private static let macPlatform = "darwin-aarch64"
    #else
    private static let macPlatform = "darwin-x86_64"
    #endif
    public let endpoint: String
    public let format: Format

    public static let sources: [String: ReleaseSource] = [
        "claude": ReleaseSource(endpoint: "https://registry.npmjs.org/@anthropic-ai/claude-code/latest", format: .json),
        "trae": ReleaseSource(endpoint: "https://lf-cdn.trae.com.cn/obj/trae-com-cn/trae-cli/v2/public/stable/latest.json", format: .json),
        "codex": ReleaseSource(endpoint: "https://registry.npmjs.org/@openai/codex/latest", format: .json),
        "pi": ReleaseSource(endpoint: "https://registry.npmjs.org/@earendil-works/pi-coding-agent/latest", format: .json),
        "opencode": ReleaseSource(endpoint: "https://registry.npmjs.org/opencode-ai/latest", format: .json),
        "antigravity": ReleaseSource(endpoint: "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_arm64.json", format: .json),
        "kiro": ReleaseSource(endpoint: "https://prod.download.cli.kiro.dev/stable/latest/manifest.json", format: .json),
        "workbuddy": ReleaseSource(endpoint: "https://registry.npmjs.org/@tencent-ai/codebuddy-code/latest", format: .json),
        "devin": ReleaseSource(endpoint: "https://static.devin.ai/cli/current/manifest.json", format: .json),
        "zcode": ReleaseSource(
            endpoint: "https://zcode.z.ai/api/v1/releases/electron/manifest?platform=\(macPlatform)&channel=1",
            format: .appBundleYAML(bundleID: "dev.zcode.app", fallbackCask: "https://formulae.brew.sh/api/cask/zcode.json")),
        "grok": ReleaseSource(endpoint: "https://x.ai/cli/unified/latest", format: .text),
        "dsh": ReleaseSource(endpoint: "https://registry.npmjs.org/@deepseek-ai/dsh/latest", format: .json),
        "kimi": ReleaseSource(endpoint: "https://cdn.kimi.com/kimi-code/latest", format: .text),
        "minimax": ReleaseSource(endpoint: "https://registry.npmjs.org/@minimax-ai/code/latest", format: .json),
    ]

    /// Only use built-in package identifiers for public lookups, even when an
    /// online signed manifest has changed the commands for a setup plan.
    public static func resolve(_ driver: String, ownership: InstallOwnership?) -> ReleaseSource? {
        guard let fallback = sources[driver], fallback.bundleID == nil,
              let entry = ProviderManifest.entry(for: driver) else { return sources[driver] }
        switch ownership {
        case .homebrew:
            guard let command = entry.homebrewUpdateCommand, let token = command.split(separator: " ").last else { return nil }
            let cask = command.contains("--cask")
            let kind = cask ? "cask" : "formula"
            return ReleaseSource(endpoint: "https://formulae.brew.sh/api/\(kind)/\(token).json", format: cask ? .cask : .formula)
        case .packageManager:
            guard let package = entry.npmPackage else { return nil }
            return ReleaseSource(endpoint: "https://registry.npmjs.org/\(package)/latest", format: .json)
        default:
            return fallback
        }
    }
}
