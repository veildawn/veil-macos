import Foundation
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

    @Test func importedSkillsUseShippedArtworkAndRespectExactNames() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let folder = root.appendingPathComponent("Apps/VeilMac/Resources/SkillIcons")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let available = Set(files.filter { $0.pathExtension == "png" }.map { $0.deletingPathExtension().lastPathComponent })
        let examples = [
            "/PONYTAIL": "ponytail", "$Unslop": "unslop", "skill:anthropic:frontend_design": "frontend-design",
            "ai-image-generation": "imagegen", "ai-video-generation": "video-generation", "remotion-multimedia": "remotion",
            "hyperframes-cli": "hyperframes-cli", "design-mobile-apps": "design-mobile-apps",
            "web-design-guidelines": "web-design-guidelines", "superpowers:brainstorming": "brainstorming",
            "vercel-react-best-practices": "react-best-practices", "pptx": "pptx", "anthropic-docs": "anthropic-docs", "skill:Git Commit": "git-commit",
            "test-driven-development": "test-driven-development", "skill:code-review": "code-review"
        ]
        for (input, expected) in examples {
            #expect(available.contains(expected))
            #expect(SlashCommandArtwork.asset(for: input, isSkill: true, available: available) == expected)
        }
        #expect(SlashCommandArtwork.asset(for: "pptx", isSkill: true, available: available.subtracting(["pptx"])) == "slides")
        #expect(SlashCommandArtwork.asset(for: "ponytail", isSkill: false, available: available) == "command-terminal")
        #expect(SlashCommandArtwork.asset(for: "unsloppy", isSkill: true, available: available) == "skill-spark")
    }

    @Test func unknownNamesHaveDistinctFallbacksAndDoNotMatchSubstrings() {
        let available: Set<String> = ["command-code", "command-plan", "command-terminal", "skill-spark"]
        #expect(SlashCommandArtwork.asset(for: "decode", isSkill: false, available: available) == "command-terminal")
        #expect(SlashCommandArtwork.asset(for: "planet", isSkill: true, available: available) == "skill-spark")
    }
}
