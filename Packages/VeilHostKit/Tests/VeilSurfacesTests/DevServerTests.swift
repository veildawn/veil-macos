import Foundation
import os
import Testing
import VeilEngine
@testable import VeilSurfaces
import VeilSystem
import VeilTestSupport

@Suite(.serialized) struct DevServerTests {
    private func begin(_ harness: Harness) async throws {
        try await harness.processor.submit(.sendMessage(threadID: harness.thread, message: MessageInput(text: "preview"), delivery: .queue, route: nil))
    }

    @Test func projectAndRouteStayLocal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("apps/web")
        let bin = root.appendingPathComponent("node_modules/vite/bin")
        for dir in [app, bin] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("{}".utf8).write(to: app.appendingPathComponent("package.json"))
        try Data().write(to: bin.appendingPathComponent("vite.js"))
        let project = try DevServerProject(framework: .vite, workspace: root.path, directory: "apps/web")
        #expect(project.arguments(port: 5173) == ["../../node_modules/vite/bin/vite.js", "--host", "127.0.0.1", "--port", "5173", "--strictPort"])
        for invalid in ["", "../web", "/tmp", "apps/../apps/web", "apps/web\n"] {
            #expect(throws: StepFailure.self) { try DevServerProject(framework: .vite, workspace: root.path, directory: invalid) }
        }
        for invalid in ["", "https://example.com", "//example.com/path", "/\\example.com", "/\n/other"] {
            #expect(throws: StepFailure.self) { try DevServerProject.validateRoute(invalid) }
        }
        try DevServerProject.validateRoute("/dashboard?variant=A#detail")
        #expect(throws: StepFailure.self) { try DevServerProject(framework: .next, workspace: root.path, directory: "apps/web") }
    }

    @Test func rejectsShellArgumentsAndDeniedLaunchBeforeSpawning() async throws {
        let access = DevServerAccess(authorize: { _, _, _ in throw CancellationError() },
                                     observe: { _, _, _ in Issue.record("Unexpected process") })
        let harness = try await Harness(app: "/unused", devServerAccess: access)
        defer { Task { await harness.shutdown() } }
        try await begin(harness)
        let root = URL(fileURLWithPath: harness.directory + "/project")
        try Data("{}".utf8).write(to: root.appendingPathComponent("package.json"))
        let bin = root.appendingPathComponent("node_modules/next/dist/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data().write(to: bin.appendingPathComponent("next"))
        for invalid: JSON in [["framework": "next", "command": "echo test"], ["framework": "other"], ["framework": "vite", "directory": 1]] {
            let failure = await #expect(throws: StepFailure.self) { try await harness.service.devServer(harness.thread, invalid) }
            #expect(failure?.code == "invalid_argument")
        }
        let denied = await #expect(throws: StepFailure.self) {
            try await harness.service.devServer(harness.thread, ["framework": "next"])
        }
        #expect(denied?.code == "dev_server_denied")
        #expect(await harness.service.spacePages(harness.thread).isEmpty)
    }

    /// Set VEIL_TEST_WEB_MODULES to a node_modules directory with vite, next, react and react-dom.
    @Test(arguments: ["vite", "next"])
    func realFrameworkOpensReusesAndStops(framework: String) async throws {
        guard let app = Kernel.appPath, let modules = ProcessInfo.processInfo.environment["VEIL_TEST_WEB_MODULES"] else { return }
        let starts = OSAllocatedUnfairLock(initialState: [ProcessStamp]())
        let access = DevServerAccess(authorize: { _, command, directory in
            #expect(command.contains("127.0.0.1"))
            #expect(directory.hasSuffix("/project"))
            return ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": directory]
        }, observe: { _, stamp, started in
            if started { starts.withLock { $0.append(stamp) } }
        })
        let harness = try await Harness(app: app, devServerAccess: access)
        defer { Task { await harness.shutdown() } }
        try await begin(harness)
        let root = URL(fileURLWithPath: harness.directory + "/project")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: modules), to: root.appendingPathComponent("node_modules"))
        try Data(#"{"name":"test-preview","private":true}"#.utf8).write(to: root.appendingPathComponent("package.json"))
        try Data("<h1>Vite ready</h1>".utf8).write(to: root.appendingPathComponent("index.html"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("pages"), withIntermediateDirectories: true)
        try Data("export default function Home() { return <h1>Next ready</h1> }".utf8).write(to: root.appendingPathComponent("pages/index.js"))
        let first = await harness.call("veil_browser_dev_server", ["framework": JSON(framework), "show": false])
        try #require(!first.isError, "\(first.json)")
        #expect(first.text?.contains(framework == "next" ? "Next ready" : "Vite ready") == true, "\(first.json)")
        let initial = try #require(first.json["navigation"]?["url"]?.string.flatMap(URL.init(string:)))
        let second = await harness.call("veil_browser_dev_server", ["framework": JSON(framework), "route": "/?variant=B", "show": false])
        #expect(second.json["navigation"]?["url"]?.string == initial.absoluteString + "?variant=B", "\(second.json)")
        #expect(second.json["reused"] == true)
        if framework == "vite" {
            try Data("<h1>Live update</h1>".utf8).write(to: root.appendingPathComponent("index.html"))
        } else {
            try Data("export default function Home() { return <h1>Live update</h1> }".utf8).write(to: root.appendingPathComponent("pages/index.js"))
        }
        let updated = await harness.call("veil_browser_act", [
            "epoch": second.json["epoch"] ?? 0,
            "steps": [["wait": ["for": "text=Live update", "timeoutMs": 10_000]]],
        ])
        #expect(!updated.isError, "\(updated.json)")
        let stamps = starts.withLock { $0 }
        try #require(stamps.count == 1)
        #expect(stamps[0].isAlive)
        let finished = await harness.call("veil_browser_finish", ["keep": []])
        #expect(!finished.isError)
        try await waitUntil("development server exited") { !stamps[0].isAlive }
        try await waitUntil("port released") { (try? await URLSession.shared.data(from: initial)) == nil }
        await harness.shutdown()
    }
}
