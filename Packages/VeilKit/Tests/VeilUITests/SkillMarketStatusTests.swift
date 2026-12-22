import Testing
import VeilProtocol
import VeilUI

struct SkillMarketStatusTests {
    @Test func disabledBuiltinsAndImportsCannotBeReinstalled() {
        let item = VPSkillMarketEntry.with {
            $0.name = "reader"
            $0.source = "example/tools"
            $0.folder = "skills/reader"
        }
        var skill = VPSkill.with {
            $0.name = "Reader"
            $0.builtinVersion = "1"
            $0.enabled = false
            $0.source = "Example/Tools"
        }
        #expect(SkillMarketStatus(item, skills: [skill]) == .installed)
        skill.name = "writer"
        #expect(SkillMarketStatus(item, skills: [skill]) == .available)
        skill.builtinVersion = ""
        skill.githubURL = "https://github.com/example/tools"
        skill.githubFolder = item.folder
        #expect(SkillMarketStatus(item, skills: [skill]) == .installed)
        skill.name = item.name
        skill.source = "example/other"
        #expect(SkillMarketStatus(item, skills: [skill]) == .nameConflict)
        #expect(SkillMarketStatus.match(item, skills: [skill]).local == skill)
        var original = skill
        original.source = item.source
        #expect(SkillMarketStatus.match(item, skills: [skill, original]).local == original)
    }
}
