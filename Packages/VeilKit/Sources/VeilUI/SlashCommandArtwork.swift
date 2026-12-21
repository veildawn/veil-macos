import Foundation

/// Asset names are chosen from bundled artwork, never from paths supplied by an agent.
public enum SlashCommandArtwork {
    public static func asset(for name: String, isSkill: Bool, available: Set<String>) -> String {
        let key = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/$"))
        let leaf = key.split(separator: ":").last.map(String.init) ?? key
        if isSkill {
            if available.contains(key) { return key }
            if available.contains(leaf) { return leaf }
        }
        switch leaf {
        case "create-skill": return "command-template"
        case "sub-skill": return "command-workflow"
        default: break
        }
        let words = Set(leaf.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        for (icon, terms) in groups where !terms.isDisjoint(with: words) {
            let asset = "command-" + icon
            if available.contains(asset) { return asset }
        }
        return isSkill ? "skill-spark" : "command-terminal"
    }

    // More specific intent wins, e.g. site-analytics before site, docs before code,
    // and analytics-dashboard before the generic artifact-template category.
    private static let groups: [(String, Set<String>)] = [
        ("status", ["statusline", "status", "hud"]),
        ("image", ["image", "images", "imagegen", "imagine", "photo", "screenshot", "图片", "绘图"]),
        ("video", ["video", "sora", "movie", "视频"]),
        ("analytics", ["analytics", "dashboard", "chart", "charts", "metrics", "growth", "分析"]),
        ("slides", ["slides", "deck", "presentation", "presentations", "pptx", "pitch", "business", "演示"]),
        ("spreadsheet", ["excel", "sheets", "xlsx", "csv", "spreadsheet", "spreadsheets", "表格"]),
        ("literature", ["literature", "paper", "citation", "research", "arxiv", "调研"]),
        ("book", ["docs", "guide", "documentation", "learn", "teach", "manual", "文档"]),
        ("document", ["doc", "docx", "document", "documents", "pdf", "markdown", "notes", "logs", "report"]),
        ("template", ["template", "templates", "creator", "customizations", "wizard", "模板"]),
        ("hook", ["hook", "hooks"]),
        ("mcp", ["mcp", "connector", "connectors"]),
        ("mail", ["email", "mail", "gmail", "inbox", "邮件"]),
        ("schedule", ["schedule", "calendar", "cron", "remind", "loop", "定时"]),
        ("lock", ["permissions", "bypass", "approve", "auth", "credentials", "security", "login", "logout", "trust"]),
        ("bug", ["bug", "bugs", "debug", "debugging", "feedback", "troubleshooting", "crashlytics", "调试"]),
        ("firebase", ["firebase", "firestore"]),
        ("database", ["database", "dataset", "sql", "postgres", "sqlite", "数据库"]),
        ("chemistry", ["chemistry", "cheminformatics", "rdkit", "pymol"]),
        ("dna", ["dna", "genome", "alphagenome", "protein", "sequence", "biomolecular", "foldseek", "ncbi", "uberon", "ucsc"]),
        ("science", ["science", "experiment", "embl", "predictingthepast"]),
        ("phone", ["android", "ios", "iphone", "mobile", "device"]),
        ("game", ["game", "games", "threejs", "unity", "游戏"]),
        ("design", ["design", "drawing", "figma", "ui", "canvas", "prototype", "preview", "设计"]),
        ("deploy", ["deploy", "publish", "release", "launch", "hosting", "部署"]),
        ("badge", ["badge", "award", "certificate"]),
        ("cloud", ["cloud", "cloudflare", "workers", "wrangler", "durable", "turnstile", "aws"]),
        ("credit", ["billing", "usage", "cost", "quota", "credits"]),
        ("fast", ["fast", "boost", "perf", "performance", "optimize", "lcp"]),
        ("web", ["web", "browser", "chrome", "site", "website", "webbridge", "playwright", "reach", "浏览器"]),
        ("workflow", ["workflow", "workflows", "pipeline", "automation", "automations"]),
        ("team", ["team", "teamwork", "agents", "subagents", "delegate"]),
        ("history", ["resume", "history", "restore", "rewind", "undo", "redo", "session", "sessions"]),
        ("plugin", ["plugins", "plugin", "extensions", "extension"]),
        ("package", ["install", "installer", "package", "packages", "import", "uv", "npm"]),
        ("settings", ["config", "settings", "configure", "preferences", "setup", "init", "配置"]),
        ("git", ["git", "github", "pr", "branch", "commit", "diff", "fork", "merge"]),
        ("compact", ["compact", "summarize", "consolidate", "压缩"]),
        ("context", ["context", "memory", "tokens"]),
        ("goal", ["goal", "goals", "target", "目标"]),
        ("help", ["help", "faq", "帮助"]),
        ("model", ["model", "models", "effort", "reasoning", "模型"]),
        ("plan", ["plan", "review", "tasks", "task", "todo", "verify", "test", "checklist", "计划", "审查"]),
        ("clear", ["clear", "clean", "cleanup", "reset"]),
        ("search", ["search", "find", "explore", "grep", "搜索"]),
        ("folder", ["dir", "directory", "files", "workspace", "folder", "project"]),
        ("computer", ["computer", "desktop", "cu", "sandbox"]),
        ("chat", ["ask", "grill", "chat", "message", "question", "translate", "翻译"]),
        ("code", ["code", "codebase", "sdk", "rust", "python", "xcode", "engineer", "build", "implement", "代码"]),
        ("terminal", ["cli", "terminal", "shell", "bash", "command", "run"])
    ]
}
