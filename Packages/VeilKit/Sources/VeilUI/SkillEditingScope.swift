import VeilProtocol

/// The switch reflects the setting being edited. Agent assignment is independent
/// of whether the skill is enabled for a particular project.
public enum SkillEditingScope: Hashable, Sendable {
    case global
    case project(String)
    case agent(String)

    public func isOn(_ skill: VPSkill) -> Bool {
        switch self {
        case .global: skill.enabled
        case .project(let id): skill.projectOverrides[id] ?? skill.enabled
        case .agent(let id): !skill.excludedInstances.contains(id)
        }
    }

    public func setting(_ skill: VPSkill, to value: Bool) -> VPSkill {
        var updated = skill
        switch self {
        case .global:
            updated.enabled = value
        case .project(let id):
            updated.projectOverrides[id] = value
        case .agent(let id):
            var excluded = Set(skill.excludedInstances)
            if value { excluded.remove(id) } else { excluded.insert(id) }
            updated.excludedInstances = excluded.sorted()
        }
        return updated
    }
}
