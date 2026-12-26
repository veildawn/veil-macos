import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

struct BuiltinSkillPackage: Sendable {
    // Plain app resources have no temporary extraction directory.
    let directory: URL?
    let source: String
    let version: String
    let folders: [URL]
    private static let invalid = DomainError(VPErrorCode.invalidSkill)

    func discard() { if let directory { try? FileManager.default.removeItem(at: directory) } }

    static func archive(_ name: String) throws -> URL {
        guard let url = HostBundle.resource(name, extension: "zip") else { throw invalid }
        return url
    }

    static func download(_ address: String, limit: Int) async throws -> URL {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let url = URL(string: address) else { throw invalid }
        let (file, response) = try await session.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else {
            try? FileManager.default.removeItem(at: file)
            throw invalid
        }
        return file
    }

    static func latestCommit(repo: String, access: SkillGitHubAccess? = nil) async throws -> String {
        // Full commit JSON embeds file patches and can exceed 1 MiB; ask GitHub for the SHA only.
        let data = try await GitHubSkillSource.fetch("https://api.github.com/repos/\(repo)/commits/main",
                                                     limit: 128, sha: true, access: access)
        let sha = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard sha.wholeMatch(of: /[0-9a-f]{40}/) != nil else { throw invalid }
        return sha
    }

    static func unpackArchive(_ archive: URL, into directory: URL, paths: [String]) async throws {
        let result = try await CommandRunner.run("/usr/bin/tar", ["-xf", archive.path, "-C", directory.path] + paths,
                                                 environment: ["PATH": "/usr/bin:/bin"])
        guard result.succeeded else { throw invalid }
    }

    static let sources = [VeilSkillCreator.source, Impeccable.source, MattPocock.source, AnthropicDocuments.source, Unslop.source]

    static func singleSkillName(for source: String) -> String? {
        switch source {
        case VeilSkillCreator.source: VeilSkillCreator.name
        case Impeccable.source: Impeccable.name
        case Unslop.source: Unslop.name
        default: nil
        }
    }

    static func isCommitPinned(_ source: String) -> Bool {
        source == AnthropicDocuments.source || source == Unslop.source
    }

    static func bundled(for source: String) async throws -> BuiltinSkillPackage {
        switch source {
        case VeilSkillCreator.source: try VeilSkillCreator.bundled()
        case Impeccable.source: try await Impeccable.bundled()
        case MattPocock.source: try await MattPocock.bundled()
        case AnthropicDocuments.source: try await AnthropicDocuments.bundled()
        case Unslop.source: try await Unslop.bundled()
        default: throw invalid
        }
    }

    static func latestVersion(for source: String, access: SkillGitHubAccess? = nil) async throws -> String {
        switch source {
        case VeilSkillCreator.source: VeilSkillCreator.bundledVersion
        case Impeccable.source: try await Impeccable.latestVersion(access: access)
        case MattPocock.source: try await MattPocock.latestVersion(access: access)
        case AnthropicDocuments.source: try await AnthropicDocuments.latestVersion(access: access)
        case Unslop.source: try await Unslop.latestVersion(access: access)
        default: throw invalid
        }
    }

    static func download(source: String, version: String) async throws -> BuiltinSkillPackage {
        switch source {
        case VeilSkillCreator.source where version == VeilSkillCreator.bundledVersion: try VeilSkillCreator.bundled()
        case Impeccable.source: try await Impeccable.download(version: version)
        case MattPocock.source: try await MattPocock.download(version: version)
        case AnthropicDocuments.source: try await AnthropicDocuments.download(version: version)
        case Unslop.source: try await Unslop.download(version: version)
        default: throw invalid
        }
    }
}

enum VeilSkillCreator {
    static let name = "veil-skill-creator"
    static let source = "Veil"
    static let bundledVersion = "1.0.0"

    static func bundled() throws -> BuiltinSkillPackage {
        guard let folder = HostBundle.resource(name) else { throw DomainError(VPErrorCode.invalidSkill) }
        return BuiltinSkillPackage(directory: nil, source: source, version: bundledVersion, folders: [folder])
    }
}

enum AnthropicDocuments {
    static let source = "anthropics/skills"
    static let bundledVersion = "c82f95bc9d46711013adb11f692bcd915f559ce0"
    private static let invalid = DomainError(VPErrorCode.invalidSkill)

    private struct Marketplace: Decodable {
        struct Plugin: Decodable {
            let name: String
            let skills: [String]
        }
        let plugins: [Plugin]
    }

    static func bundled() async throws -> BuiltinSkillPackage {
        try await extract(BuiltinSkillPackage.archive("AnthropicDocuments"), version: bundledVersion)
    }

    static func latestVersion(access: SkillGitHubAccess? = nil) async throws -> String {
        try await BuiltinSkillPackage.latestCommit(repo: source, access: access)
    }

    static func download(version: String) async throws -> BuiltinSkillPackage {
        guard version.wholeMatch(of: /[0-9a-f]{40}/) != nil else { throw invalid }
        let archive = try await BuiltinSkillPackage.download("https://codeload.github.com/\(source)/zip/\(version)", limit: 32 << 20)
        defer { try? FileManager.default.removeItem(at: archive) }
        return try await extract(archive, version: version)
    }

    /// Only extract the document-skills plugin entries listed in marketplace.json.
    private static func extract(_ archive: URL, version: String) async throws -> BuiltinSkillPackage {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let root = "skills-\(version)"
            let manifest = root + "/.claude-plugin/marketplace.json"
            try await BuiltinSkillPackage.unpackArchive(archive, into: directory, paths: [manifest])
            let file = directory.appendingPathComponent(manifest)
            guard file.resolvingSymlinksInPath().path == file.path,
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalid }
            let marketplace = try JSONDecoder().decode(Marketplace.self, from: Data(contentsOf: file))
            guard let plugin = marketplace.plugins.first(where: { $0.name == "document-skills" }),
                  (1...32).contains(plugin.skills.count) else { throw invalid }
            let paths = try plugin.skills.map { path in
                guard path.wholeMatch(of: /\.\/skills\/[a-z0-9-]+/) != nil else { throw invalid }
                return root + String(path.dropFirst())
            }
            try await BuiltinSkillPackage.unpackArchive(archive, into: directory, paths: paths)
            let folders = paths.map { directory.appendingPathComponent($0) }
            guard folders.allSatisfy({ $0.resolvingSymlinksInPath().path == $0.path }),
                  Set(folders.map(\.lastPathComponent)).count == folders.count else { throw invalid }
            return BuiltinSkillPackage(directory: directory, source: source, version: version, folders: folders)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
}

enum Unslop {
    static let name = "unslop"
    static let source = "heydamir/unslop"
    static let bundledVersion = "7b01aa91a3f0074dadc00d6d4b3d098ab12dcbfd"
    private static let invalid = DomainError(VPErrorCode.invalidSkill)

    static func bundled() async throws -> BuiltinSkillPackage {
        try await extract(BuiltinSkillPackage.archive("Unslop"), version: bundledVersion)
    }

    static func latestVersion(access: SkillGitHubAccess? = nil) async throws -> String {
        try await BuiltinSkillPackage.latestCommit(repo: source, access: access)
    }

    static func download(version: String) async throws -> BuiltinSkillPackage {
        guard version.wholeMatch(of: /[0-9a-f]{40}/) != nil else { throw invalid }
        let archive = try await BuiltinSkillPackage.download("https://codeload.github.com/\(source)/zip/\(version)", limit: 16 << 20)
        defer { try? FileManager.default.removeItem(at: archive) }
        return try await extract(archive, version: version)
    }

    private static func extract(_ archive: URL, version: String) async throws -> BuiltinSkillPackage {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let folderPath = "unslop-\(version)/skills/unslop"
            try await BuiltinSkillPackage.unpackArchive(archive, into: directory, paths: [folderPath])
            let folder = directory.appendingPathComponent(folderPath)
            guard folder.resolvingSymlinksInPath().path == folder.path,
                  try folder.appendingPathComponent("SKILL.md").resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw invalid
            }
            return BuiltinSkillPackage(directory: directory, source: source, version: version, folders: [folder])
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
}

enum MattPocock {
    static let source = "mattpocock/skills"
    static let bundledVersion = "1.3.2"
    private static let invalid = DomainError(VPErrorCode.invalidSkill)

    private struct Manifest: Decodable {
        let name, version: String
        let skills: [String]
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft, prerelease: Bool
    }

    static func bundled() async throws -> BuiltinSkillPackage {
        try await extract(BuiltinSkillPackage.archive("MattPocock"), version: bundledVersion)
    }

    static func latestVersion(access: SkillGitHubAccess? = nil) async throws -> String {
        let release = try await GitHubSkillSource.fetch("https://api.github.com/repos/mattpocock/skills/releases/latest", limit: 1 << 20, access: access)
        let info = try JSONDecoder().decode(Release.self, from: release)
        guard !info.draft, !info.prerelease, info.tag_name.wholeMatch(of: /v[0-9]+\.[0-9]+\.[0-9]+/) != nil else { throw invalid }
        let version = String(info.tag_name.dropFirst())
        return version
    }

    static func download(version: String) async throws -> BuiltinSkillPackage {
        let archive = try await BuiltinSkillPackage.download("https://codeload.github.com/mattpocock/skills/zip/refs/tags/v\(version)", limit: 8 << 20)
        defer { try? FileManager.default.removeItem(at: archive) }
        return try await extract(archive, version: version)
    }

    /// Use the published plugin list, excluding experiments and repository tooling.
    private static func extract(_ archive: URL, version: String) async throws -> BuiltinSkillPackage {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let root = "skills-\(version)"
            let manifest = root + "/.claude-plugin/plugin.json"
            func unpack(_ paths: [String]) async throws {
                let result = try await CommandRunner.run("/usr/bin/tar", ["-xf", archive.path, "-C", directory.path] + paths,
                                                         environment: ["PATH": "/usr/bin:/bin"])
                guard result.succeeded else { throw invalid }
            }
            try await unpack([manifest])
            let file = directory.appendingPathComponent(manifest)
            guard file.resolvingSymlinksInPath().path == file.path,
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalid }
            let plugin = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: file))
            guard plugin.name == "mattpocock-skills", plugin.version == version,
                  (1...128).contains(plugin.skills.count) else { throw invalid }
            let paths = try plugin.skills.map { path in
                guard path.wholeMatch(of: /\.\/skills\/[a-z0-9-]+\/[a-z0-9-]+/) != nil else { throw invalid }
                return root + String(path.dropFirst())
            }
            try await unpack(paths)
            let folders = paths.map { directory.appendingPathComponent($0) }
            guard folders.allSatisfy({ $0.resolvingSymlinksInPath().path == $0.path }),
                  Set(folders.map(\.lastPathComponent)).count == folders.count else { throw invalid }
            return BuiltinSkillPackage(directory: directory, source: source, version: version, folders: folders)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
}
