import Foundation
import Testing
import VeilEngine
@testable import VeilSurfaces
import VeilTestSupport

@Suite(.serialized) struct LocalPreviewTests {
    private func makeFixture(_ harness: Harness) throws -> URL {
        let root = URL(fileURLWithPath: harness.directory + "/project/Mock")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<title>Initial</title><p>Page</p><script src=\"script.js?v=1\"></script>".utf8)
            .write(to: root.appendingPathComponent("Demo page.html"))
        try Data("document.title = 'Ready ' + location.search + location.hash".utf8)
            .write(to: root.appendingPathComponent("script.js"))
        return root
    }

    private func status(_ url: URL) async -> Int? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)
        request.setValue("close", forHTTPHeaderField: "Connection")
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }

    @Test func previewAndOpenHaveDistinctInputs() async throws {
        let preview = try #require(BrowserCatalog.tools.first { $0.name == "veil_browser_preview" })
        let open = try #require(BrowserCatalog.tools.first { $0.name == "veil_browser_open" })
        #expect(preview.schema["required"] == ["path"])
        #expect(preview.schema["properties"]?["url"] == nil)
        #expect(open.schema["properties"]?["path"] == nil)
        #expect(open.schema["properties"]?["preview"] == nil)
        let harness = try await Harness(app: "/unused")
        defer { Task { await harness.shutdown() } }
        let path: JSON = ["path": "Mock/Demo page.html"]
        await #expect(throws: StepFailure.self) { try await harness.service.open(harness.thread, path) }
        await #expect(throws: StepFailure.self) { try await harness.service.preview(harness.thread, ["url": "https://example.com"]) }
        #expect(await harness.service.spacePages(harness.thread).isEmpty)
    }

    @Test func standaloneToolHostsAssetsRefreshesAndStopsOnFinish() async throws {
        guard let app = Kernel.appPath else { return }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        let root = try makeFixture(harness)
        let args: JSON = ["path": "Mock/Demo page.html?variant=A#top", "show": false]
        let result = await harness.call("veil_browser_preview", args)
        try #require(!result.isError, "\(result.json)")
        #expect(result.text?.contains("Ready ?variant=A#top") == true, "\(result.json)")
        let url = try #require(result.json["navigation"]?["url"]?.string.flatMap(URL.init(string:)))
        #expect(url.host == "127.0.0.1" && url.port != nil)
        #expect(await status(url) == 200)
        #expect(await harness.service.spacePages(harness.thread).first?.ephemeral == true)
        try Data("<title>Updated</title>".utf8).write(to: root.appendingPathComponent("Demo page.html"))
        let updated = await harness.call("veil_browser_preview", args)
        #expect(updated.json["navigation"]?["url"]?.string == url.absoluteString)
        #expect(updated.json["reused"] == true)
        #expect(updated.text?.contains("Updated") == true, "\(updated.json)")
        let finish = await harness.call("veil_browser_finish", ["keep": []])
        #expect(!finish.isError)
        try await waitUntil("preview port closed") { await status(url) == nil }
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Demo page.html").path))
    }

    @Test func humanTakeoverKeepsThePreviewUntilTheUserEndsTheTask() async throws {
        guard let app = Kernel.appPath else { return }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        _ = try makeFixture(harness)
        let result = await harness.call("veil_browser_preview", ["path": "./Mock/Demo page.html"])
        let url = try #require(result.json["navigation"]?["url"]?.string.flatMap(URL.init(string:)), "\(result.json)")
        try await harness.service.control(thread: harness.thread, action: "takeover", activePage: nil)
        #expect(await status(url) == 200)
        try await harness.service.control(thread: harness.thread, action: "end", activePage: nil)
        try await waitUntil("user ended browser task") { await status(url) == nil }
    }

    @Test(arguments: [TurnOutcome.completed, .interrupted, .failed(DomainError("test")), .limited(resetAt: nil)])
    func terminalTurnStopsPreviewWithoutFinish(outcome: TurnOutcome) async throws {
        guard let app = Kernel.appPath else { return }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        _ = try makeFixture(harness)
        try await harness.processor.submit(.sendMessage(threadID: harness.thread, message: MessageInput(text: "preview"), delivery: .queue, route: nil))
        let record = await harness.processor.read { $0.threads[harness.thread] }
        let turn = try #require(record?.activeTurnID)
        let session = try #require(record?.activeSessionID)
        let result = await harness.call("veil_browser_preview", ["path": "Mock/Demo page.html"])
        let url = try #require(result.json["navigation"]?["url"]?.string.flatMap(URL.init(string:)), "\(result.json)")
        #expect(await status(url) == 200)
        try await harness.processor.submit(.agentEvents([AgentEventEnvelope(threadID: harness.thread, sessionID: session,
                                                                             turnID: turn, event: .turnCompleted(outcome))]))
        try await waitUntil("turn cleanup") { await status(url) == nil }
    }

    @Test func rejectsInvalidPathsAndDoesNotExposeOtherFiles() async throws {
        let harness = try await Harness(app: Kernel.appPath ?? "/unused")
        defer { Task { await harness.shutdown() } }
        let root = try makeFixture(harness)
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside.html")
        try Data("private".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.html"), withDestinationURL: outside)
        let context = await harness.service.context(harness.thread)
        for path in ["http://example.com/test.html", "/tmp/test.html", "../test.html", "Mock/%2e%2e/outside.html",
                     "Mock/link.html", "Mock/script.js", "Mock/missing.html", "Mock/.hidden.html"] {
            #expect(throws: StepFailure.self) { try LocalPreview.Entry(JSON(path), context: context) }
        }
        let entry = try LocalPreview.Entry("Mock/Demo page.html", context: context)
        let (site, _) = try harness.service.startPreview(entry, thread: harness.thread, epoch: 1)
        let url = try #require(URL(string: site.address(for: entry)))
        let base = url.deletingLastPathComponent()
        #expect(await status(url) == 200)
        #expect(await status(base.appendingPathComponent("link.html")) == 404)
        #expect(await status(base.appendingPathComponent("script.js")) == 200)
        #expect(await status(base.deletingLastPathComponent().appendingPathComponent("script.js")) == 404)
        try FileManager.default.removeItem(at: root.appendingPathComponent("script.js"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("script.js"), withDestinationURL: outside)
        #expect(await status(base.appendingPathComponent("script.js")) == 404)
        await harness.service.shutdown()
        try await waitUntil("shutdown cleanup") { await status(url) == nil }
    }
}
