import Testing
import VeilProtocol
import VeilUI

struct SkillEditingScopeTests {
    private let skill = VPSkill.with {
        $0.enabled = false
        $0.projectOverrides = ["other": true]
        $0.excludedInstances = ["agent-a"]
    }

    @Test func projectStartsInheritedAndCanOverrideInBothDirections() {
        let scope = SkillEditingScope.project("demo")
        #expect(!scope.isOn(skill))
        let enabled = scope.setting(skill, to: true)
        #expect(scope.isOn(enabled))
        #expect(!enabled.enabled)
        #expect(enabled.projectOverrides == ["demo": true, "other": true])
        #expect(enabled.excludedInstances == skill.excludedInstances)
        let disabled = scope.setting(enabled, to: false)
        let globallyEnabled = SkillEditingScope.global.setting(disabled, to: true)
        #expect(!scope.isOn(globallyEnabled))
        #expect(SkillEditingScope.project("new").isOn(globallyEnabled))
        #expect(globallyEnabled.excludedInstances == skill.excludedInstances)
    }

    @Test func assignmentDoesNotActivateOrChangeProjectOverrides() {
        let scope = SkillEditingScope.agent("agent-b")
        #expect(scope.isOn(skill))
        let excluded = scope.setting(skill, to: false)
        #expect(!scope.isOn(excluded))
        #expect(excluded.excludedInstances == ["agent-a", "agent-b"])
        #expect(scope.setting(excluded, to: false) == excluded)
        #expect(scope.setting(excluded, to: true) == skill)
    }
}
