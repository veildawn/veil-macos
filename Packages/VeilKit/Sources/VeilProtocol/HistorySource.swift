/// Wire values for ImportedSessionCandidate.source. Older logs lack client metadata.
public enum HistorySource: String, Sendable, CaseIterable, Codable {
    case claudeProjects = "claude_projects"
    case claudeDesktop = "claude_desktop"
    case claudeCLI = "claude_cli"
    case codexSessions = "codex_sessions"
    case codexDesktop = "codex_desktop"
    case codexCLI = "codex_cli"
    case piCLI = "pi_cli"
    case antigravityDesktop = "antigravity_desktop"
    case antigravityCLI = "antigravity_cli"
    case devinDesktop = "devin_desktop"

    public static let scanLimit = 250
    public static let batchSize = 20

    public enum Client: Sendable { case desktop, cli, other }

    public var driver: String {
        switch self {
        case .claudeProjects, .claudeDesktop, .claudeCLI: "claude"
        case .codexSessions, .codexDesktop, .codexCLI: "codex"
        case .antigravityDesktop, .antigravityCLI: "antigravity"
        case .devinDesktop: "devin"
        case .piCLI: "pi"
        }
    }

    public var client: Client {
        switch self {
        case .claudeDesktop, .codexDesktop, .devinDesktop, .antigravityDesktop: .desktop
        case .claudeCLI, .codexCLI, .piCLI, .antigravityCLI: .cli
        default: .other
        }
    }
}
