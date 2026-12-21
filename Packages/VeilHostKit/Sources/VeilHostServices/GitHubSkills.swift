import Foundation
import VeilEngine
import VeilProtocol

/// A public repository tracks stable releases (or HEAD if there are none).
/// A tree or blob URL follows its explicit ref. Only the selected skill is copied.
struct GitHubSkillSource: Sendable {
    let repo: String
    private(set) var ref: String?
    private(set) var folder: String
    private(set) var tag: String?
    private static let invalid = DomainError(VPErrorCode.invalidSkill)
    var address: String {
        let root = "https://github.com/" + repo
        guard let ref else { return root }
        return URL(string: root)!.appendingPathComponent("tree/\(ref)/\(folder)").absoluteString
    }

    init(_ address: String) throws {
        guard address.utf8.count <= 2048,
              let url = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { throw Self.invalid }
        var parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { throw Self.invalid }
        if parts[1].hasSuffix(".git") { parts[1].removeLast(4) }
        guard parts.prefix(2).allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9_-][a-zA-Z0-9._-]{0,99}/) != nil }),
              parts.dropFirst(2).allSatisfy(Self.validComponent) else { throw Self.invalid }
        repo = parts.prefix(2).joined(separator: "/")
        ref = nil
        tag = nil
        folder = ""
        if parts.count == 2 || parts.dropFirst(2).elementsEqual(["releases", "latest"]) { return }
        if parts.count == 5, parts[2] == "releases", parts[3] == "tag", Self.validRef(parts[4]) {
            tag = parts[4]
            return
        }
        guard parts.count >= 4, ["tree", "blob"].contains(parts[2]), Self.validRef(parts[3]) else { throw Self.invalid }
        if parts[2] == "blob" {
            guard parts.last == "SKILL.md" else { throw Self.invalid }
            parts.removeLast()
        }
        ref = parts[3]
        folder = parts.dropFirst(4).joined(separator: "/")
    }

    private static func validRef(_ value: String) -> Bool {
        value.wholeMatch(of: /[a-zA-Z0-9_-][a-zA-Z0-9._+-]{0,127}/) != nil
    }

    private static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && ![".", "..", ".git"].contains(value.lowercased())
            && !value.contains(where: { $0.isNewline || $0 == "\\" || $0 == ":" || $0.isASCII && $0.asciiValue! < 32 })
    }

    struct Snapshot: Sendable {
        let revision: String
        let version: String
    }
    struct Package: Sendable {
        let source: GitHubSkillSource
        let snapshot: Snapshot
        let folder: String
        let directory: URL
        func discard() { try? FileManager.default.removeItem(at: directory) }
    }
    private struct Release: Decodable { let tag_name: String }
    private struct Tree: Decodable {
        struct Entry: Decodable {
            let path, mode: String
            let size: Int?
        }
        let tree: [Entry]
        let truncated: Bool
    }

    private var api: String { "https://api.github.com/repos/\(repo)" }

    func snapshot() async throws -> Snapshot {
        var release = tag
        if ref == nil && release == nil {
            do {
                let data = try await Self.fetch(api + "/releases/latest", limit: 1 << 20)
                release = try JSONDecoder().decode(Release.self, from: data).tag_name
            } catch FetchError.missing { /* A repository without releases follows HEAD. */ }
        }
        let revision = ref ?? release ?? "HEAD"
        guard Self.validRef(revision) else { throw Self.invalid }
        let data = try await Self.fetch(api + "/commits/" + revision, limit: 128, sha: true)
        let commit = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard commit.wholeMatch(of: /[a-f0-9]{40}/) != nil else { throw Self.invalid }
        return Snapshot(revision: commit, version: release ?? "")
    }

    private func entries(_ snapshot: Snapshot) async throws -> [Tree.Entry] {
        let data = try await Self.fetch(api + "/git/trees/" + snapshot.revision + "?recursive=1", limit: 12 << 20)
        let tree = try JSONDecoder().decode(Tree.self, from: data)
        guard !tree.truncated else { throw Self.invalid }
        return tree.tree
    }

    func discover() async throws -> VPSkillUpdateInfo {
        let snapshot = try await snapshot()
        let entries = try await entries(snapshot)
        var folders = entries.compactMap { entry -> String? in
            guard entry.mode == "100644" || entry.mode == "100755" else { return nil }
            var components = entry.path.components(separatedBy: "/")
            guard components.popLast() == "SKILL.md", components.allSatisfy(Self.validComponent) else { return nil }
            let path = components.joined(separator: "/")
            guard folder.isEmpty || path == folder || path.hasPrefix(folder + "/") else { return nil }
            return path
        }
        // Prefer portable packages to CLI-specific mirrors of the same skills.
        if folder.isEmpty {
            let portable = Set(folders.filter { $0.hasPrefix("skills/") })
            folders.removeAll { path in portable.contains(where: { path.hasSuffix("/" + $0) }) }
        }
        let primary = "skills/" + String(repo.split(separator: "/").last!)
        folders.sort { a, b in
            func rank(_ path: String) -> Int { path == folder ? 0 : path == primary ? 1 : 2 }
            return (rank(a), a) < (rank(b), b)
        }
        guard (1...512).contains(folders.count) else { throw Self.invalid }
        return .with {
            $0.latestVersion = snapshot.revision
            $0.declaredVersion = snapshot.version
            $0.githubFolders = folders
        }
    }

    func download(_ snapshot: Snapshot, selected: String) async throws -> Package {
        guard folder.isEmpty || selected == folder || selected.hasPrefix(folder + "/"),
              selected.isEmpty || selected.components(separatedBy: "/").allSatisfy(Self.validComponent) else { throw Self.invalid }
        let prefix = selected.isEmpty ? "" : selected + "/"
        let files = try await entries(snapshot).filter { $0.path.hasPrefix(prefix) && $0.mode != "040000" }
        guard files.count <= 4096, files.contains(where: { $0.path == prefix + "SKILL.md" }) else { throw Self.invalid }
        var remaining = 64 << 20
        for file in files {
            let parts = file.path.components(separatedBy: "/")
            guard parts.allSatisfy(Self.validComponent), ["100644", "100755"].contains(file.mode),
                  let size = file.size, (0...remaining).contains(size),
                  file.path != prefix + "SKILL.md" || size <= 512 << 10 else { throw Self.invalid }
            remaining -= size
        }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let package = Package(source: self, snapshot: snapshot, folder: selected, directory: directory)
        do {
            let root = URL(string: "https://raw.githubusercontent.com/\(repo)/\(snapshot.revision)")!
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (i, file) in files.enumerated() {
                    if i >= 6 { try await group.next() }
                    group.addTask {
                        let fm = FileManager.default
                        let url = root.appendingPathComponent(file.path)
                        let data = try await Self.fetch(url.absoluteString, limit: file.size!)
                        guard data.count == file.size else { throw Self.invalid }
                        let dst = directory.appendingPathComponent(String(file.path.dropFirst(prefix.count)))
                        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try data.write(to: dst, options: .withoutOverwriting)
                        try fm.setAttributes([.posixPermissions: file.mode == "100755" ? 0o700 : 0o600], ofItemAtPath: dst.path)
                    }
                }
                try await group.waitForAll()
            }
            return package
        } catch {
            package.discard()
            throw error
        }
    }

    private enum FetchError: Error { case missing }
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private static func fetch(_ address: String, limit: Int, sha: Bool = false) async throws -> Data {
        guard let url = URL(string: address) else { throw invalid }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Veil", forHTTPHeaderField: "User-Agent")
        if sha { request.setValue("application/vnd.github.sha", forHTTPHeaderField: "Accept") }
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 404 { throw FetchError.missing }
        guard status == 200 else { throw invalid }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw invalid }
            data.append(byte)
        }
        return data
    }
}
