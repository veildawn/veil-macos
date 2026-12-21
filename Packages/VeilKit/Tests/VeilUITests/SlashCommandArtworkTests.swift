import Testing
import VeilUI

@Suite struct SlashCommandArtworkTests {
    @Test func dedicatedArtworkPrecedesCategoriesAndAcceptsAgentPrefixes() {
        let available: Set<String> = ["impeccable", "code-review", "command-plan", "command-code"]
        for name in ["impeccable", "/IMPECCABLE", "skill:impeccable", "$impeccable"] {
            #expect(SlashCommandArtwork.asset(for: name, isSkill: true, available: available) == "impeccable")
        }
        #expect(SlashCommandArtwork.asset(for: "code-review", isSkill: true, available: available) == "code-review")
        #expect(SlashCommandArtwork.asset(for: "review", isSkill: false, available: available) == "command-plan")
    }

    @Test func agentSpecificNamesAndTemplatesUseTheirMostSpecificCategory() {
        let examples = [
            "create-statusline": "status", "imagegen": "image", "openai-docs": "book",
            "openai-templates:artifact-template-analytics-dashboard": "analytics",
            "openai-templates:artifact-template-business-review": "slides",
            "bundled:imagine": "image", "skill:team:site-deploy": "deploy",
            "check-agent-code-docs": "book", "mcp-config": "mcp", "create-skill": "template",
            "sub-skill": "workflow", "hooks-add": "hook", "mobile-preview": "phone",
            "clinical-trials-database": "database", "site-analytics": "analytics",
            "skill:周报-邮件": "mail"
        ]
        let available = Set(examples.values.map { "command-" + $0 } + ["command-plan", "command-web", "command-code"])
        for (name, icon) in examples {
            #expect(SlashCommandArtwork.asset(for: name, isSkill: true, available: available) == "command-" + icon)
        }
    }

    @Test func unknownNamesHaveDistinctFallbacksAndDoNotMatchSubstrings() {
        let available: Set<String> = ["command-code", "command-plan", "command-terminal", "skill-spark"]
        #expect(SlashCommandArtwork.asset(for: "decode", isSkill: false, available: available) == "command-terminal")
        #expect(SlashCommandArtwork.asset(for: "planet", isSkill: true, available: available) == "skill-spark")
    }
}
