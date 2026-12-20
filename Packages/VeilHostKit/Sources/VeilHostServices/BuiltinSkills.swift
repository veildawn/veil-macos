import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

struct BuiltinSkillPackage: Sendable {
    let directory: URL
    let source: String
    let version: String
    let folders: [URL]
    private static let invalid = DomainError(VPErrorCode.invalidSkill)

    func discard() { try? FileManager.default.removeItem(at: directory) }

    static func archive(_ name: String) throws -> URL {
        // Xcode embeds the command-line host inside Veil.app without its SwiftPM resource bundle.
        let archive: URL
        if let bin = Bundle.main.executableURL?.deletingLastPathComponent(), bin.lastPathComponent == "MacOS",
           bin.deletingLastPathComponent().lastPathComponent == "Contents" {
            archive = bin.deletingLastPathComponent().appendingPathComponent("Resources/\(name).zip")
        } else {
            guard let resource = Bundle.module.url(forResource: name, withExtension: "zip") else { throw invalid }
            archive = resource
        }
        return archive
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

    static func latestVersion() async throws -> String {
        let release = try await BuiltinSkillPackage.download("https://api.github.com/repos/mattpocock/skills/releases/latest", limit: 1 << 20)
        defer { try? FileManager.default.removeItem(at: release) }
        let info = try JSONDecoder().decode(Release.self, from: Data(contentsOf: release))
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
