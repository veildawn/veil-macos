import Foundation
import VeilProtocol

extension VPProject {
    /// Returns a human-readable display name for this project within `projects`.
    /// Unique project names remain concise; duplicate names append the shortest
    /// distinguishing parent directory suffix (climbing upward as needed),
    /// falling back to the folder's own path components when aliases collide
    /// in the same parent directory. Never leaks internal project IDs.
    func displayName(in projects: [String: VPProject]) -> String {
        let normalizedBase = Self.normalizedName(name)
        let peers = projects.values.filter { other in
            other.id != id && Self.normalizedName(other.name) == normalizedBase
        }
        guard !peers.isEmpty else { return name }
        let path = Self.pathComponents(of: rootPath)[...]
        guard !path.isEmpty else { return name }
        let paths = peers.map { Self.pathComponents(of: $0.rootPath)[...] }
        let parent = Self.shortestUniqueSuffix(of: path.dropLast()) { candidate in
            !paths.contains { $0.dropLast().suffix(candidate.count) == candidate }
        }
        let suffix = parent ?? Self.shortestUniqueSuffix(of: path) { candidate in
            !paths.contains { $0.suffix(candidate.count) == candidate }
        }
        return "\(name) (\(suffix ?? rootPath))"
    }

    /// Resolve a group once. Multiple checkouts often share both a project
    /// name and several trailing directories.
    static func sidebarProjects(_ projects: [String: VPProject]) -> [(project: VPProject, label: String)] {
        let groups = Dictionary(grouping: projects.values) { normalizedName($0.name) }
        return groups.values.flatMap { labeled($0) }.sorted {
            let order = $0.label.localizedStandardCompare($1.label)
            return order == .orderedSame
                ? $0.project.rootPath.localizedStandardCompare($1.project.rootPath) == .orderedAscending
                : order == .orderedAscending
        }
    }

    private static func labeled(_ group: [VPProject]) -> [(project: VPProject, label: String)] {
        guard group.count > 1 else { return group.map { ($0, $0.name) } }
        let paths = group.map { pathComponents(of: $0.rootPath)[...] }
        let parents = uniqueSuffixes(paths.map { $0.dropLast() })
        let folders = parents.contains(nil) ? uniqueSuffixes(paths) : nil
        return group.indices.map { i in
            let project = group[i]
            let suffix = parents[i] ?? folders?[i] ?? project.rootPath
            let label = paths[i].isEmpty ? project.name : "\(project.name) (\(suffix))"
            return (project, label)
        }
    }

    private static func uniqueSuffixes(_ paths: [ArraySlice<String>]) -> [String?] {
        var counts: [ArraySlice<String>: Int] = [:]
        for path in paths {
            for start in path.indices { counts[path[start...], default: 0] += 1 }
        }
        return paths.map { path in
            shortestUniqueSuffix(of: path) { counts[$0] == 1 }
        }
    }

    private static func shortestUniqueSuffix(of path: ArraySlice<String>, isUnique: (ArraySlice<String>) -> Bool) -> String? {
        for start in path.indices.reversed() where isUnique(path[start...]) {
            return path[start...].joined(separator: "/")
        }
        return nil
    }

    /// Resolves a prompt-link project query against `projects` without
    /// arbitrarily picking among ambiguous matches.
    ///
    /// Priority: exact ID, full path, unique display name, unique project name,
    /// unique folder name. Returns `nil` for empty queries, non-existent paths,
    /// or ambiguity at any matching tier.
    static func resolvePromptProject(_ query: String, in projects: [String: VPProject]) -> VPProject? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let exact = projects[trimmed] {
            return exact
        }
        let idMatches = projects.values.filter { $0.id == trimmed }
        if !idMatches.isEmpty {
            return idMatches.count == 1 ? idMatches[0] : nil
        }

        let isPathQuery = trimmed.hasPrefix("/") || trimmed.hasPrefix("~")
        let pathMatches: [VPProject]
        if isPathQuery {
            let normalizedPath = Self.standardizedPath(trimmed)
            pathMatches = projects.values.filter {
                !$0.rootPath.isEmpty && Self.standardizedPath($0.rootPath) == normalizedPath
            }
        } else {
            pathMatches = projects.values.filter {
                !$0.rootPath.isEmpty && $0.rootPath == trimmed
            }
        }
        if !pathMatches.isEmpty {
            return pathMatches.count == 1 ? pathMatches[0] : nil
        }
        if isPathQuery {
            return nil
        }

        let normalizedQuery = Self.normalizedName(trimmed)

        let displayNameMatches = projects.values.filter {
            Self.normalizedName($0.displayName(in: projects)) == normalizedQuery
        }
        if !displayNameMatches.isEmpty {
            return displayNameMatches.count == 1 ? displayNameMatches[0] : nil
        }

        let nameMatches = projects.values.filter {
            Self.normalizedName($0.name) == normalizedQuery
        }
        if !nameMatches.isEmpty {
            return nameMatches.count == 1 ? nameMatches[0] : nil
        }

        let folderMatches = projects.values.filter { project in
            guard let folder = Self.pathComponents(of: project.rootPath).last else { return false }
            return Self.normalizedName(folder) == normalizedQuery
        }
        if !folderMatches.isEmpty {
            return folderMatches.count == 1 ? folderMatches[0] : nil
        }

        return nil
    }

    private static func normalizedName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func standardizedPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    private static func pathComponents(of path: String) -> [String] {
        guard !path.isEmpty else { return [] }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return standardized.split(separator: "/").map(String.init)
    }
}
