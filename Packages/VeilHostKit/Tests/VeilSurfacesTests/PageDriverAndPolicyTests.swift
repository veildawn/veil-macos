import Foundation
import os
import Testing
import VeilEngine
@testable import VeilSurfaces
import VeilSystem

@Suite(.serialized) struct PageDriverAndPolicyTests {
    @Test func backgroundFreezePreservesDocumentAndWakesBeforeNextCommand() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        let id = try await harness.service.openForPerson(thread: nil, url: fixture.base + "/index.html")
        let page = try #require(harness.service.live(id))
        let deadline = ContinuousClock.now + .seconds(10)
        while (!page.driver.canFreeze || !page.driver.hasReachedLoadState("load")) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(page.driver.canFreeze)
        let script = """
        window.freezeCount = 0;
        document.addEventListener('freeze', () => { window.freezeCount += 1; });
        document.querySelector('input').value = 'draft@example.com';
        """
        _ = try await page.driver.call("Runtime.evaluate", ["expression": JSON(script)])
        harness.service.reconcileViewers(page)
        let now = ContinuousClock.now
        page.state.withLock { $0.hiddenSince = now - .seconds(301) }
        await page.trimIfIdle(underPressure: false, now: now)
        try #require(page.driver.channel.isFrozen)
        let result = try await page.driver.call("Runtime.evaluate", [
            "expression": "window.freezeCount + ':' + document.querySelector('input').value", "returnByValue": true
        ])
        #expect(!page.driver.channel.isFrozen)
        #expect(result["result"]?["value"]?.string == "1:draft@example.com")
        page.state.withLock { $0.hiddenSince = now }
        await page.trimIfIdle(underPressure: true, now: now + .seconds(29))
        #expect(!page.driver.channel.isFrozen)
        await page.trimIfIdle(underPressure: true, now: now + .seconds(30))
        #expect(page.driver.channel.isFrozen)
        harness.service.setInputStream(id, token: UUID(), open: true)
        #expect(!page.driver.channel.isFrozen)
        await harness.shutdown()
    }

    @Test func hiddenPageTrimsOnceWithoutNavigatingOrInterruptingActiveReads() async throws {
        let channelBox = OSAllocatedUnfairLock<DevToolsChannel?>(initialState: nil)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let channel = DevToolsChannel(page: 1) { data in
            guard let request = try? JSON.parse(data), let id = request["id"], let method = request["method"]?.string else { return }
            calls.withLock { $0.append(method) }
            let reply: JSON = ["id": id, "result": [:]]
            channelBox.withLock { $0 }?.receive(reply.data())
        }
        channelBox.withLock { $0 = channel }
        defer { channelBox.withLock { $0 = nil } }
        let page = LivePage(surface: .make(), kernelPage: 1, driver: PageDriver(page: 1, channel: channel))
        let now = ContinuousClock.now
        await page.trimIfIdle(underPressure: true, now: now)
        page.state.withLock { $0.visible = false; $0.hiddenSince = now }
        await page.trimIfIdle(underPressure: false, now: now)
        page.state.withLock { $0.activeReads = 1 }
        await page.trimIfIdle(underPressure: true, now: now)
        #expect(calls.withLock { $0.isEmpty })
        page.state.withLock { $0.activeReads = 0 }
        await page.trimIfIdle(underPressure: false, now: now + .seconds(181))
        await page.trimIfIdle(underPressure: false, now: now + .seconds(240))
        #expect(calls.withLock { $0 } == ["HeapProfiler.collectGarbage"])
        await page.trimIfIdle(underPressure: true, now: now + .seconds(250))
        await page.trimIfIdle(underPressure: true, now: now + .seconds(251))
        #expect(calls.withLock { $0 } == ["HeapProfiler.collectGarbage", "HeapProfiler.collectGarbage"])
    }

    @Test func pageDriverIgnoresExtensionNoiseAndResolvesNetworkIdleAcrossSPANavigation() async throws {
        let channelBox = OSAllocatedUnfairLock<DevToolsChannel?>(initialState: nil)
        let channel = DevToolsChannel(page: 1) { outbound in
            if let req = try? JSON.parse(outbound), let id = req["id"] {
                let reply: JSON = ["id": id, "result": [:]]
                channelBox.withLock { $0 }?.receive(reply.data())
            }
        }
        channelBox.withLock { $0 = channel }
        let driver = PageDriver(page: 1, channel: channel)
        await driver.start(consoleCapture: true)

        func feed(_ method: String, _ params: JSON) async throws {
            let payload: JSON = ["method": JSON(method), "params": params]
            channel.receive(payload.data())
            try await Task.sleep(for: .milliseconds(20))
        }

        try await feed("Page.frameNavigated", [
            "frame": ["id": "main", "loaderId": "L1", "url": "http://127.0.0.1:8080/"],
        ])
        try await feed("Page.lifecycleEvent", ["frameId": "main", "loaderId": "L1", "name": "DOMContentLoaded"])
        try await feed("Page.lifecycleEvent", ["frameId": "main", "loaderId": "L1", "name": "load"])

        // Internal chrome-extension://invalid/ probes must not increment inflight or emit network diagnostics.
        try await feed("Network.requestWillBeSent", [
            "requestId": "ext-1",
            "request": ["method": "GET", "url": "chrome-extension://invalid/"],
        ])
        try await feed("Network.loadingFailed", [
            "requestId": "ext-1",
            "errorText": "net::ERR_BLOCKED_BY_CLIENT",
        ])
        #expect(driver.network.inflight == 0)
        #expect(driver.diagnostics(after: 0).isEmpty)

        // Real XHR holds networkidle false until finished + 500 ms quiet.
        try await feed("Network.requestWillBeSent", [
            "requestId": "xhr-1",
            "request": ["method": "GET", "url": "http://127.0.0.1:8080/api/items"],
        ])
        #expect(driver.network.inflight == 1)
        #expect(!driver.hasReachedLoadState("networkidle"))

        try await feed("Network.loadingFinished", ["requestId": "xhr-1"])
        #expect(driver.network.inflight == 0)
        try await Task.sleep(for: .milliseconds(550))
        #expect(driver.hasReachedLoadState("networkidle"))

        // SPA history.pushState clears stale networkIdle and waits for fresh 500 ms quietness.
        try await feed("Page.lifecycleEvent", ["frameId": "main", "loaderId": "L1", "name": "networkIdle"])
        try await feed("Page.navigatedWithinDocument", ["frameId": "main", "url": "http://127.0.0.1:8080/search"])
        #expect(!driver.hasReachedLoadState("networkidle"))
        try await Task.sleep(for: .milliseconds(550))
        #expect(driver.hasReachedLoadState("networkidle"))
    }

    @Test func physicalKeyCodesResolveWindowsVirtualKeyCodes() throws {
        #expect(Keys.definition(forCode: "KeyA")?.keyCode == 65)
        #expect(Keys.definition(forCode: "Digit1")?.keyCode == 49)
        #expect(Keys.definition(forCode: "Minus")?.keyCode == 189)
        #expect(Keys.definition(forCode: "Enter")?.keyCode == 13)
        #expect(Keys.definition(forCode: "Numpad1")?.keyCode == 97)
        #expect(Keys.definition(forCode: "NumpadAdd")?.keyCode == 107)
        #expect(Keys.definition("!")?.keyCode == 0)

        let keyDefinition = Keys.definition("!")
        let codeDefinition = Keys.definition(forCode: "Digit1")
        let definition = (keyDefinition?.keyCode ?? 0) != 0 ? keyDefinition : (codeDefinition ?? keyDefinition)
        #expect(definition?.keyCode == 49)
    }

    @Test func subframesAndCustomSchemesDoNotTriggerSiteApprovalPrompts() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><head><title>Subframe Policy</title></head><body>
        <h1>Main Page</h1>
        <iframe src="bitbrowser://cc/"></iframe>
        <iframe src="http://127.0.0.1:1/unreachable-subframe"></iframe>
        <iframe src="https://subframe.invalid.example/"></iframe>
        </body></html>
        """
        let server = try LoopbackHTTPServer { _ in
            .text(200, html, type: "text/html")
        }
        defer { server.stop() }

        let harness = try await Harness(app: app, runtimeMode: .autoAcceptEdits)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON("http://127.0.0.1:\(server.port)/")])
        #expect(opened.isError == false, "\(opened.json.text)")

        // Wait briefly to allow iframe navigation hooks to fire in CEF.
        try await Task.sleep(for: .milliseconds(300))
        let siteRequests = await harness.processor.read { state in
            state.requests.values.filter { $0.kind == .browserSite }
        }
        #expect(siteRequests.isEmpty)
    }
}
