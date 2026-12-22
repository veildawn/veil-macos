import VeilProtocol

public enum SkillMarketStatus {
    case available, installed, nameConflict

    public init(_ item: VPSkillMarketEntry, skills: [VPSkill]) {
        self = Self.match(item, skills: skills).status
    }

    public static func match(_ item: VPSkillMarketEntry, skills: [VPSkill]) -> (status: Self, local: VPSkill?) {
        // The host reserves a name even when the skill is disabled.
        let sameName = skills.first { $0.name.lowercased() == item.name.lowercased() }
        let samePackage = skills.first {
            $0.source.lowercased() == item.source.lowercased()
                && ((!$0.githubURL.isEmpty && $0.githubFolder == item.folder)
                    || (!$0.builtinVersion.isEmpty && $0.name.lowercased() == item.name.lowercased()))
        }
        if let samePackage { return (.installed, samePackage) }
        if let sameName { return (.nameConflict, sameName) }
        return (.available, nil)
    }
}
