import CryptoKit
import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// The universal release contains one copy per CLI. Only install the portable skill,
/// without running upstream installers, registering hooks or changing the user's CLI home.
enum Impeccable {
    static let name = "impeccable"
    static let bundledVersion = "4.13.16"
    private static let invalid = DomainError(VPErrorCode.invalidSkill)
    private static let prefix = ".agents/skills/impeccable"

    static let source = "pbakaus/impeccable"

    static func bundled() async throws -> BuiltinSkillPackage {
        try await extract(BuiltinSkillPackage.archive("Impeccable"), version: bundledVersion)
    }

    private static func extract(_ archive: URL, version: String) async throws -> BuiltinSkillPackage {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let package = BuiltinSkillPackage(directory: folder, source: source, version: version, folders: [folder.appendingPathComponent(prefix)])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let result = try await CommandRunner.run("/usr/bin/tar", ["-xf", archive.path, "-C", folder.path, prefix],
                                                     environment: ["PATH": "/usr/bin:/bin"])
            // scripts/VERSION refers to the helper scripts, not the skill release.
            let markdown = try String(contentsOf: package.folders[0].appendingPathComponent("SKILL.md"), encoding: .utf8)
            let header = markdown.split(whereSeparator: \.isNewline).dropFirst().prefix { $0 != "---" }
            guard result.succeeded, header.contains("  version: \(version)") else { throw invalid }
            return package
        } catch {
            package.discard()
            throw error
        }
    }

    private struct Release: Decodable {
        let tag_name: String
        let prerelease: Bool
        let draft: Bool
    }

    static func latestVersion(_ data: Data) throws -> String {
        let releases = try JSONDecoder().decode([Release].self, from: data)
        let versions = releases.compactMap { release -> String? in
            guard !release.draft, !release.prerelease,
                  release.tag_name.wholeMatch(of: /skill-v[0-9]+\.[0-9]+\.[0-9]+/) != nil else { return nil }
            return String(release.tag_name.dropFirst("skill-v".count))
        }
        guard let newest = versions.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) else { throw invalid }
        return newest
    }

    private struct Envelope: Decodable {
        let schema: Int
        let keyId, version, artifact, sha256, signature: String
        let size: Int
    }

    // Upstream scripts/bundle-signing-keys.json and crates/skills/src/bundle_signature.rs.
    // Key rotations require an app release, never trust a key supplied by the download.
    static func verify(_ archive: Data, signature: Data, version: String) throws {
        let info = try JSONDecoder().decode(Envelope.self, from: signature)
        guard info.schema == 1, info.keyId == "release-2026-09", info.version == version,
              info.artifact == "universal.zip", info.size == archive.count,
              info.sha256 == SHA256.hash(data: archive).map({ String(format: "%02x", $0) }).joined(),
              info.signature.wholeMatch(of: /[0-9a-f]{128}/) != nil else { throw invalid }
        func bytes(_ hex: String) -> Data {
            Data(hex.matches(of: /[0-9a-f]{2}/).compactMap { UInt8($0.output, radix: 16) })
        }
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: bytes("7433133bb92da2c0da4186925f36dbd36219c11192451df56f25fd6a23dd7db9"))
        let payload = "impeccable-skill-bundle-v1\n\(info.keyId)\nskill-v\(version)\n\(info.artifact)\n\(info.size)\n\(info.sha256)\n"
        guard key.isValidSignature(bytes(info.signature), for: Data(payload.utf8)) else { throw invalid }
    }

    static func latestVersion() async throws -> String {
        let list = try await BuiltinSkillPackage.download("https://api.github.com/repos/pbakaus/impeccable/releases?per_page=100", limit: 4 << 20)
        defer { try? FileManager.default.removeItem(at: list) }
        let version = try latestVersion(Data(contentsOf: list))
        return version
    }

    static func download(version: String) async throws -> BuiltinSkillPackage {
        let base = "https://github.com/pbakaus/impeccable/releases/download/skill-v\(version)/universal.zip"
        let signature = try await BuiltinSkillPackage.download(base + ".sig.json", limit: 4096)
        defer { try? FileManager.default.removeItem(at: signature) }
        let archive = try await BuiltinSkillPackage.download(base, limit: 64 << 20)
        defer { try? FileManager.default.removeItem(at: archive) }
        try verify(Data(contentsOf: archive), signature: Data(contentsOf: signature), version: version)
        return try await extract(archive, version: version)
    }
}
