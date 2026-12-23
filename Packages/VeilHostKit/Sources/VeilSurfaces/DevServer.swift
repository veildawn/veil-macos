import Darwin
import Foundation
import os
import VeilEngine
import VeilSystem

/// The host applies the same command policy, approval and environment as its shell tools.
public struct DevServerAccess: Sendable {
    let authorize: @Sendable (ThreadID, String, String) async throws -> [String: String]
    let observe: @Sendable (ThreadID, ProcessStamp, Bool) -> Void

    public init(authorize: @escaping @Sendable (ThreadID, String, String) async throws -> [String: String],
                observe: @escaping @Sendable (ThreadID, ProcessStamp, Bool) -> Void) {
        self.authorize = authorize
        self.observe = observe
    }
}

struct DevServerProject: Sendable, Equatable {
    enum Framework: String { case vite, next }

    let framework: Framework
    let directory: String
    let cli: String

    init(framework: Framework, workspace: String, directory: String) throws {
        let invalid = StepFailure("invalid_argument", ["field": "directory", "expected": "a project directory inside the workspace"])
        guard workspace.hasPrefix("/"), !directory.isEmpty, !directory.hasPrefix("/"),
              !directory.contains("\\"), !directory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !directory.split(separator: "/").contains(".."),
              let root = Self.canonical(workspace), root != "/",
              let cwd = Self.canonical(root + "/" + directory), cwd == root || cwd.hasPrefix(root + "/"),
              let manifest = Self.canonical(cwd + "/package.json"), manifest.hasPrefix(root + "/") else { throw invalid }
        self.framework = framework
        self.directory = cwd
        // npm and pnpm may hoist the CLI to the workspace root. Only search ancestors
        // inside this workspace, without invoking a package manager or package scripts.
        let entry = framework == .vite ? "vite/bin/vite.js" : "next/dist/bin/next"
        var parent = cwd
        var prefix = ""
        while true {
            let path = "node_modules/" + entry
            if let resolved = Self.canonical(parent + "/" + path), resolved.hasPrefix(root + "/") {
                cli = prefix + path
                return
            }
            guard parent != root else { break }
            parent = (parent as NSString).deletingLastPathComponent
            prefix += "../"
        }
        throw StepFailure("dev_server_missing", ["framework": JSON(framework.rawValue)])
    }

    private static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func arguments(port: UInt16) -> [String] {
        switch framework {
        case .vite: [cli, "--host", "127.0.0.1", "--port", String(port), "--strictPort"]
        case .next: [cli, "dev", "--hostname", "127.0.0.1", "--port", String(port)]
        }
    }

    static func validateRoute(_ route: String) throws {
        guard route.hasPrefix("/"), !route.hasPrefix("//"), !route.contains("\\"),
              !route.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              URLComponents(string: route)?.host == nil, URL(string: "http://127.0.0.1" + route) != nil else {
            throw StepFailure("invalid_argument", ["field": "route", "expected": "a local route starting with /, e.g. /settings?tab=profile"])
        }
    }

    /// Let the OS select a port. Both CLIs must use this exact port and we verify
    /// the listener's process identity before opening any tab.
    static func allocatePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StepFailure("preview_unavailable") }
        defer { close(fd) }
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard bound, address.sin_port != 0 else { throw StepFailure("preview_unavailable") }
        return UInt16(bigEndian: address.sin_port)
    }
}

final class DevServer: ManagedPreview {
    let project: DevServerProject
    let port: UInt16
    let turn: TurnID?
    let epoch: UInt64
    let process: ChildProcess
    private let exited: Task<Void, Never>
    private let shutdown = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(project: DevServerProject, port: UInt16, turn: TurnID, space: BrowserSpaceRecord,
         environment: [String: String], access: DevServerAccess) throws {
        self.project = project
        self.port = port
        self.turn = turn
        epoch = space.epoch
        guard let node = ExecutableLocator.find("node", path: environment["PATH"]), node.hasPrefix("/") else {
            throw StepFailure("dev_server_missing", ["dependency": "node"])
        }
        var env = environment
        env["NEXT_TELEMETRY_DISABLED"] = "1"
        env["BROWSER"] = "none"
        env["PWD"] = project.directory
        do {
            process = try ChildProcess(executable: node, arguments: project.arguments(port: port), environment: env, directory: project.directory)
        } catch {
            throw StepFailure("dev_server_failed", ["reason": "spawn_failed"])
        }
        access.observe(space.threadID, process.stamp, true)
        // Dev logs can include tokens and environment values. Drain both pipes
        // continuously without copying them into the conversation.
        for stream in [process.stdout, process.stderr] {
            Task.detached { for await _ in stream {} }
        }
        exited = Task.detached { [process] in
            _ = await process.wait()
            process.signalGroup(SIGKILL)
            access.observe(space.threadID, process.stamp, false)
        }
    }

    func waitUntilReady(timeout: Duration, cancelled: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            try Task.checkCancellation()
            if cancelled() { throw StepFailure("control_taken") }
            if let status = process.exitStatus {
                throw StepFailure("dev_server_failed", ["exitCode": JSON(Int(status))])
            }
            let listeners = await LocalServices.listeners(roots: [process.stamp], ipv4LoopbackOnly: true)
            if listeners.contains(where: { $0.port == port }), process.exitStatus == nil { return }
            guard ContinuousClock.now < deadline else { throw StepFailure("dev_server_timeout") }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    func stop() async {
        let task = shutdown.withLock { task in
            if let task { return task }
            let stop = Task.detached { [process, exited] in
                process.signalGroup(SIGTERM)
                await process.terminate(grace: .milliseconds(400))
                await exited.value
            }
            task = stop
            return stop
        }
        await task.value
    }
}

extension BrowserService {
    /// Hydration can reveal the page after the load event. A deliberately empty
    /// page still gets a snapshot, without waiting for HMR sockets to go idle.
    func waitForPreviewContent(_ thread: ThreadID, live: LivePage) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline, let frame = live.driver.mainFrame, live.driver.dialog == nil {
            try await assertAgentMayReturn(thread, requireAgent: true)
            if let visible = try? await live.driver.helper("previewContent", frame: frame.id, timeout: .milliseconds(400)), visible == true { return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func devServer(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        guard let raw = arguments["framework"]?.string, let framework = DevServerProject.Framework(rawValue: raw) else {
            throw StepFailure("invalid_argument", ["field": "framework", "expected": "vite or next"])
        }
        for (field, value) in arguments.object ?? [:] {
            switch field {
            case "framework": break
            case "directory", "route":
                guard value.string != nil else { throw StepFailure("invalid_argument", ["field": JSON(field), "expected": "a string"]) }
            case "show", "newTab":
                guard value.bool != nil else { throw StepFailure("invalid_argument", ["field": JSON(field), "expected": "a boolean"]) }
            default: throw StepFailure("invalid_argument", ["field": JSON(field)])
            }
        }
        let directory = arguments["directory"]?.string ?? "."
        let route = arguments["route"]?.string ?? "/"
        try DevServerProject.validateRoute(route)
        guard let access = devServerAccess, let context = await context(thread), let workspace = context.workspacePath,
              let turn = context.activeTurnID, await processor.read({ $0.turns[turn]?.role?.readOnly != true }) else {
            throw StepFailure("dev_server_denied")
        }
        let project = try DevServerProject(framework: framework, workspace: workspace, directory: directory)
        let space = try await acquire(thread, deadline: .now + .seconds(60))
        func validateControl() async throws {
            try Task.checkCancellation()
            guard await processor.read({ $0.threads[thread]?.activeTurnID == turn && $0.threads[thread]?.workspace.path == workspace }) else {
                throw StepFailure("space_ended")
            }
            try await checkEvaluationControl(thread, epoch: space.epoch)
        }

        await stopPreviews(thread) { ($0 as? DevServer)?.process.exitStatus != nil }
        let sites = state.withLock { $0.previews[thread] ?? [] }
        let existing = sites.compactMap { $0 as? DevServer }.first { $0.turn == turn && $0.project == project }
        let site: DevServer
        if let existing {
            site = existing
        } else {
            guard sites.count < Self.pageBudget else { throw StepFailure("preview_unavailable") }
            let port = try DevServerProject.allocatePort()
            let command = (["node"] + project.arguments(port: port)).joined(separator: " ")
            let env: [String: String]
            do {
                env = try await access.authorize(thread, command, project.directory)
            } catch {
                throw StepFailure("dev_server_denied")
            }
            try await validateControl()
            guard try DevServerProject(framework: framework, workspace: workspace, directory: directory) == project else {
                throw StepFailure("dev_server_failed", ["reason": "project_changed"])
            }
            site = try DevServer(project: project, port: port, turn: turn, space: space, environment: env, access: access)
            let registered = state.withLock { state in
                guard !state.stopping, !state.cancelled.contains(thread) else { return false }
                state.previews[thread, default: []].append(site)
                return true
            }
            guard registered else {
                await site.stop()
                throw StepFailure("control_taken")
            }
        }
        do {
            try await validateControl()
            try await site.waitUntilReady(timeout: existing == nil ? .seconds(30) : .seconds(3)) {
                state.withLock { $0.stopping || $0.cancelled.contains(thread) }
            }
            let url = "http://127.0.0.1:\(site.port)" + route
            try await checkSite(url, thread: thread)
            try await validateControl()
            let result = try await openPage(thread, url: url, space: space, deadline: .now + .seconds(60), lifecycle: "ephemeral",
                                            incognito: false, newTab: arguments["newTab"]?.bool ?? false,
                                            showPanel: arguments["show"]?.bool ?? true, loadMode: .devServer)
            try Task.checkCancellation()
            return result
        } catch {
            if existing == nil || site.process.exitStatus != nil { await stopPreviews(thread) { $0 === site } }
            throw error
        }
    }
}
