import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders

/// Skill catalog lookup and the session launch configuration that reads it.
extension AgentLibrary {
    struct SessionConfiguration: Equatable {
        let environmentRevision: UInt64
        let startupSkillIDs: [String]
    }

    /// Only settings read at startup invalidate a live session. The public
    /// instance revision can also advance for a different project's skills.
    func sessionConfiguration(_ id: InstanceID, driver: String, projectID: ProjectID?) -> SessionConfiguration {
        let startupSkills = isolation(for: driver)?.supportsSkillReload == false
            ? activeSkills(instanceID: id.rawValue, project: projectID).map(\.id) : []
        return SessionConfiguration(environmentRevision: state.revisions[id.rawValue] ?? 0, startupSkillIDs: startupSkills)
    }

    /// Attach import suggestions only to the response, never to the saved catalog.
    func environmentsWithSkillImports(_ records: [InstanceRecord]) -> [VPAgentEnvironment] {
        let installed = Set(catalog.skills.map { $0.name.lowercased() })
        var remaining = 128
        return records.sorted { $0.id < $1.id }.compactMap { record in
            guard let profile = isolation(for: record.driver) else { return nil }
            var row = settings(record)
            if remaining > 0 {
                row.importableSkills = WorkspaceSkills.importable(in: environment.home(record.id), profile: profile,
                                                                  excluding: installed, maxSkills: remaining)
                remaining -= row.importableSkills.count
            }
            return row
        }
    }

    func activeSkills(instanceID: String, project: ProjectID?) -> [VPSkill] {
        catalog.skills.filter { isEnabled($0, forProject: project) && !$0.excludedInstances.contains(instanceID) }
    }

    private func isEnabled(_ skill: VPSkill, forProject projectID: ProjectID?) -> Bool {
        if let pid = projectID?.rawValue, let override = skill.projectOverrides[pid] { return override }
        return skill.enabled
    }

    /// The generation changes even when we switch from A to B and back to A.
    /// An existing session may have observed B through a file watcher.
    @discardableResult
    func refreshSkills(_ record: InstanceRecord, projectID: ProjectID?, force: Bool = false) throws -> UUID {
        guard let profile = isolation(for: record.driver), settings(record).isolated else {
            throw DomainError(VPErrorCode.isolationUnsupported)
        }
        let skills = activeSkills(instanceID: record.id.rawValue, project: projectID)
        let ids = skills.map(\.id)
        let current = projectedSkills[record.id].flatMap { $0.ids == ids ? $0.generation : nil }
        if !force, let current { return current }
        projectedSkills[record.id] = nil
        try packages.project(skills, into: environment.home(record.id).appendingPathComponent(profile.skillDirectory))
        let generation = current ?? UUID()
        projectedSkills[record.id] = (ids, generation)
        return generation
    }

    struct Launch {
        let environment: [String: String]
        let revision: UInt64
        let configuration: SessionConfiguration
        let skillGeneration: UUID?
        var servers: [SessionMCPServer] = []
    }

    func launch(_ record: InstanceRecord, projectID: ProjectID? = nil, includeServers: Bool = true) throws -> Launch {
        let env = try variables(record, projectID: projectID, projectSkills: true)
        let configuration = sessionConfiguration(record.id, driver: record.driver, projectID: projectID)
        var launch = Launch(environment: env, revision: revision(record.id), configuration: configuration,
                            skillGeneration: projectedSkills[record.id]?.generation)
        if !includeServers { return launch }
        let row = settings(record)
        let active = catalog.servers.filter {
            isEnabled($0, forProject: projectID) && !$0.excludedInstances.contains(row.instanceID) && $0.compatID.isEmpty && ($0.url.isEmpty ? row.stdio : row.http)
        }
        launch.servers = try active.map(resolve)
        return launch
    }
    func preview(_ id: String) throws -> VPSkillPreview {
        guard catalog.skills.contains(where: { $0.id == id }) else { throw DomainError(VPErrorCode.invalidSkill) }
        let markdown = try packages.markdown(id)
        return .with { $0.markdown = markdown }
    }

}
