/// Wire values for ImportedSessionCandidate.source. Older logs lack client metadata.
public enum HistorySource: String, Sendable, CaseIterable, Codable {
    case codexSessions = "codex_sessions"
    case codexDesktop = "codex_desktop"
    case codexCLI = "codex_cli"
    case traeCLI = "trae_cli"
    case claudeProjects = "claude_projects"
    case claudeDesktop = "claude_desktop"
    case claudeCLI = "claude_cli"
    case piCLI = "pi_cli"
    case antigravityDesktop = "antigravity_desktop"
    case antigravityCLI = "antigravity_cli"
    case devinDesktop = "devin_desktop"

    public static let scanLimit = 250
    public static let batchSize = 20

    public enum Client: Sendable { case desktop, cli, other }

    // Wire names are <driver>_<client or legacy storage>. Only the last
    // component has a reserved meaning, so a driver can contain underscores.
    public var driver: String {
        guard let separator = rawValue.lastIndex(of: "_") else { return rawValue }
        return String(rawValue[..<separator])
    }

    public var client: Client {
        if rawValue.hasSuffix("_desktop") { return .desktop }
        if rawValue.hasSuffix("_cli") { return .cli }
        return .other
    }
}
