import Darwin
import Foundation
import VeilEngine
import VeilSystem

protocol ManagedPreview: AnyObject, Sendable {
    var turn: TurnID? { get }
    var epoch: UInt64 { get }
    func stop() async
}

/// A private, read-only static site for one directory in a browser task.
/// No shell commands, external processes, directory listings or fixed ports.
final class LocalPreview: ManagedPreview {
    struct Entry {
        let directory: String
        let file: String
        let components: URLComponents
        let turn: TurnID?

        init(_ raw: JSON, context: BrowserThreadContext?) throws {
            guard let workspace = context?.workspacePath, workspace.hasPrefix("/"),
                  let path = raw.string, let parts = URLComponents(string: path),
                  parts.scheme == nil, parts.host == nil, !parts.path.hasPrefix("/") else {
                throw Self.invalid
            }
            let relative = parts.path.hasPrefix("./") ? String(parts.path.dropFirst(2)) : parts.path
            guard LocalPreview.safePath(relative), ["html", "htm"].contains((relative as NSString).pathExtension.lowercased()) else {
                throw Self.invalid
            }
            guard let resolved = realpath(workspace, nil) else { throw Self.invalid }
            defer { free(resolved) }
            let root = String(cString: resolved)
            guard root != "/" else { throw Self.invalid }
            let location = (root as NSString).appendingPathComponent(relative) as NSString
            directory = location.deletingLastPathComponent
            file = location.lastPathComponent
            components = parts
            turn = context?.activeTurnID
            guard let handle = LocalPreview.openFile(location as String) else { throw Self.invalid }
            try? handle.close()
        }

        static let invalid = StepFailure("invalid_argument", [
            "field": "path", "expected": "an existing workspace-relative HTML file, e.g. Prototypes/index.html?variant=A",
        ])
    }

    let directory: String
    let turn: TurnID?
    let epoch: UInt64
    private let server: LoopbackHTTPServer
    private let prefix = "/" + UUID().uuidString + "/"

    init(entry: Entry, epoch: UInt64) throws {
        directory = entry.directory
        turn = entry.turn
        self.epoch = epoch
        // LoopbackHTTPServer waits for NWListener.ready before returning its assigned port.
        do {
            server = try LoopbackHTTPServer { [directory, prefix] request in
                Self.serve(request, directory: directory, prefix: prefix)
            }
        } catch {
            throw StepFailure("preview_unavailable")
        }
    }

    func address(for entry: Entry) throws -> String {
        var url = entry.components
        url.scheme = "http"
        url.host = "127.0.0.1"
        url.port = Int(server.port)
        url.path = prefix + entry.file
        guard let address = url.string else { throw Entry.invalid }
        return address
    }

    func stop() { server.stop() }

    private static func safePath(_ path: String) -> Bool {
        !path.utf8.contains(0) && !path.contains("\\") &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }

    private static func mime(_ path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        return switch ext {
        case "html", "htm": "text/html; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "svg": "image/svg+xml"
        case "jpg", "jpeg": "image/jpeg"
        case "png", "gif", "webp", "avif": "image/" + ext
        case "ico": "image/x-icon"
        case "woff", "woff2", "ttf", "otf": "font/" + ext
        case "wasm": "application/wasm"
        case "mp4": "video/mp4"
        case "webm": "video/webm"
        case "mp3": "audio/mpeg"
        default: nil
        }
    }

    private static let limit = 16 << 20

    private static func openFile(_ path: String) -> FileHandle? {
        // Check the opened descriptor, including on reload after a file replacement.
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_size <= limit else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func serve(_ request: LoopbackHTTPServer.Request, directory: String, prefix: String) -> LoopbackHTTPServer.Response {
        let missing = LoopbackHTTPServer.Response.text(404, "Not found")
        guard request.method == "GET" else { return .text(405, "Method not allowed") }
        guard request.headers["host"]?.hasPrefix("127.0.0.1:") == true,
              request.headers["service-worker"] == nil, request.path.hasPrefix(prefix),
              let encoded = request.path.dropFirst(prefix.count).split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first,
              let path = String(encoded).removingPercentEncoding, safePath(path), let type = mime(path),
              let file = openFile(directory + "/" + path) else { return missing }
        defer { try? file.close() }
        do {
            let body = try file.read(upToCount: limit + 1) ?? Data()
            guard body.count <= limit else { return .text(413, "File too large") }
            return .init(status: 200, headers: [
                "Content-Type": type, "Cache-Control": "no-store", "Referrer-Policy": "no-referrer",
                "X-Content-Type-Options": "nosniff", "Cross-Origin-Resource-Policy": "same-origin",
            ], body: body)
        } catch {
            return missing
        }
    }
}

extension BrowserService {
    func preview(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        guard let path = arguments["path"], let fields = arguments.object?.keys,
              fields.allSatisfy({ ["path", "show", "newTab"].contains($0) }) else { throw LocalPreview.Entry.invalid }
        for field in ["show", "newTab"] {
            if let value = arguments[field], !value.isNull, value.bool == nil {
                throw StepFailure("invalid_argument", ["field": JSON(field), "expected": "a boolean"])
            }
        }
        let deadline = ContinuousClock.now + .seconds(60)
        let entry = try LocalPreview.Entry(path, context: await context(thread))
        let space = try await acquire(thread, deadline: deadline)
        let (site, created) = try startPreview(entry, thread: thread, epoch: space.epoch)
        do {
            let url = try site.address(for: entry)
            try await checkSite(url, thread: thread)
            try Task.checkCancellation()
            guard await processor.read({ $0.threads[thread]?.activeTurnID }) == entry.turn else {
                throw StepFailure("space_ended")
            }
            try await assertAgentMayReturn(thread, requireAgent: true)
            let result = try await openPage(thread, url: url, space: space, deadline: deadline, lifecycle: "ephemeral",
                                            incognito: false, newTab: arguments["newTab"]?.bool ?? false,
                                            showPanel: arguments["show"]?.bool ?? true, loadMode: .staticPreview)
            try Task.checkCancellation()
            return result
        } catch {
            if created { await stopPreviews(thread) { $0 === site } }
            throw error
        }
    }

    /// Calls on this thread are serialized by its tool gate. Turn and space events
    /// can still arrive while the listener is starting or the browser is loading.
    func startPreview(_ entry: LocalPreview.Entry, thread: ThreadID, epoch: UInt64) throws -> (site: LocalPreview, created: Bool) {
        let sites = state.withLock { $0.previews[thread] ?? [] }
        if let site = sites.compactMap({ $0 as? LocalPreview }).first(where: { $0.turn == entry.turn && $0.directory == entry.directory }) {
            return (site, false)
        }
        guard sites.count < Self.pageBudget else { throw StepFailure("preview_unavailable") }
        let site = try LocalPreview(entry: entry, epoch: epoch)
        let registered = state.withLock { state in
            guard !state.stopping, !state.cancelled.contains(thread) else { return false }
            state.previews[thread, default: []].append(site)
            return true
        }
        guard registered else {
            site.stop()
            throw StepFailure("control_taken")
        }
        return (site, true)
    }

    func stopPreviews(_ thread: ThreadID, matching predicate: @Sendable (any ManagedPreview) -> Bool = { _ in true }) async {
        // Concurrent finish, turn-end and shutdown must all wait for reaping.
        let sites = state.withLock { ($0.previews[thread] ?? []).filter(predicate) }
        guard !sites.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for site in sites { group.addTask { await site.stop() } }
        }
        let stopped = Set(sites.map(ObjectIdentifier.init))
        state.withLock { state in
            state.previews[thread]?.removeAll { stopped.contains(ObjectIdentifier($0)) }
            if state.previews[thread]?.isEmpty == true { state.previews[thread] = nil }
        }
    }
}
