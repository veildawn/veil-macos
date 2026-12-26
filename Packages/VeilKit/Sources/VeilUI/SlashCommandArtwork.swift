import Foundation

/// Asset names are chosen from bundled artwork, never from paths supplied by an agent.
public enum SlashCommandArtwork {
    public static func asset(for name: String, isSkill: Bool, available: Set<String>) -> String {
        let key = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/$"))
        let leaf = key.split(separator: ":").last.map(String.init) ?? key
        if isSkill {
            if available.contains(key) { return key }
            if available.contains(leaf) { return leaf }
            let slug = leaf.replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: " ", with: "-")
            if available.contains(slug) { return slug }
            if let asset = aliases[slug], available.contains(asset) { return asset }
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

    // Common manifest names and provider-specific spellings for the same artwork.
    private static let aliases: [String: String] = [
        "veil-skill-creator": "skill-creator",
        "vercel-react-best-practices": "react-best-practices", "react": "react-best-practices",
        "nextjs": "next-best-practices", "nextjs-best-practices": "next-best-practices",
        "tailwindcss": "tailwind-css", "tailwind-design-system": "tailwind-css",
        "swiftui-expert-skill": "swiftui", "swiftui-expert": "swiftui", "vue-best-practices": "vue",
        "flutter-expert": "flutter", "figma-implement-design": "figma", "taste-skill": "design-taste-frontend",
        "ai-image-generation": "imagegen", "ai-video-generation": "video-generation", "remotion-multimedia": "remotion",
        "remotion-best-practices": "remotion", "image-gen": "imagegen", "image-generation": "imagegen",
        "pptx": "slides", "presentations": "slides", "spreadsheets": "xlsx", "excel": "xlsx",
        "documents": "docx", "obsidian-markdown": "obsidian", "notion-knowledge-capture": "notion",
        "playwright-interactive": "playwright", "chrome-devtools-mcp": "chrome-devtools",
        "superpowers": "using-superpowers", "commit": "git-commit", "github-actions": "gh-fix-ci",
        "security-best-practices": "security-review", "web-perf": "performance-optimization",
        "rust": "rust-skills", "python-patterns": "python", "typescript-expert": "typescript",
        "k8s": "kubernetes", "postgresql": "postgres", "supabase": "supabase-postgres-best-practices",
        "cloudflare-deploy": "cloudflare", "stripe-best-practices": "stripe", "transcribe": "audio-transcription",
        "humanizer-zh": "humanizer", "youtube-transcript": "youtube", "sora": "video-generation"
    ]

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
