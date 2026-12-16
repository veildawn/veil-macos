import Foundation
import Testing
import VeilProtocol
import VeilSurfaces
import os
@testable import VeilHostServices

@Suite(.serialized)
struct BrowserComponentTests {
    private let release = BrowserRelease(version: "1.0.0", arch: "arm64", size: 3, expanded: 12,
                                         sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

    @Test func exactBytesAndVersionAreRequired() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc".utf8).write(to: file)
        try release.checkArchive(file)
        for altered in ["abd", "ab", "abcd"] {
            try Data(altered.utf8).write(to: file)
            #expect(throws: ComponentFailure.checksum) { try release.checkArchive(file) }
        }
        #expect(release.url.lastPathComponent == "veil-browser-1.0.0-macos-arm64.zip")
        #expect(release.location(in: "/example").path == "/example/components/browser/1.0.0/arm64/veil-browser.app")
    }

    @Test func statusIsOfflineAndCancellationOnlyStopsLastWaiter() async throws {
        let env = Fixture()
        let host = try await env.start()
        defer { try? FileManager.default.removeItem(atPath: env.directory) }
        let browser = try #require(host.context.browser)
        let count = OSAllocatedUnfairLock(initialState: 0)
        let component = BrowserComponent(release: release, dataDirectory: env.directory) { _, _, _ in
            count.withLock { $0 += 1 }
            try await Task.sleep(for: .seconds(60))
            throw URLError(.timedOut)
        }
        let status = try await component.handle(.init(), browser: browser)
        #expect(status.state == "missing")
        #expect(count.withLock { $0 } == 0)
        let first = try await component.handle(.with { $0.action = .install }, browser: browser)
        let second = try await component.handle(.with { $0.action = .install }, browser: browser)
        #expect(first.waiterID != second.waiterID)
        for _ in 0..<100 where count.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(count.withLock { $0 } == 1)
        let partial = try await component.handle(.with { $0.action = .cancel; $0.waiterID = first.waiterID }, browser: browser)
        #expect(partial.state == "downloading")
        let final = try await component.handle(.with { $0.action = .cancel; $0.waiterID = second.waiterID }, browser: browser)
        #expect(final.state == "missing")
        await host.shutdown()
    }

    @Test func failedDownloadCanRetryAndUninstallKeepsProfiles() async throws {
        let env = Fixture()
        let host = try await env.start()
        defer { try? FileManager.default.removeItem(atPath: env.directory) }
        let browser = try #require(host.context.browser)
        let app = release.location(in: env.directory)
        let component = BrowserComponent(release: release, dataDirectory: env.directory) { _, url, _ in
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data("bad".utf8).write(to: file)
            return (file, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        for _ in 0..<2 {
            var state = try await component.handle(.with { $0.action = .install }, browser: browser)
            for _ in 0..<100 {
                if state.state == "failed" { break }
                try await Task.sleep(for: .milliseconds(10))
                state = try await component.handle(.init(), browser: browser)
            }
            #expect(state.failure == "checksum")
            #expect(!FileManager.default.fileExists(atPath: app.path))
        }
        let profile = URL(fileURLWithPath: env.directory).appendingPathComponent(DataDirectory.browserProfiles + "/default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let result = try await component.handle(.with { $0.action = .remove }, browser: browser)
        #expect(result.state == "missing")
        #expect(!FileManager.default.fileExists(atPath: app.path))
        #expect(FileManager.default.fileExists(atPath: profile.path))
        await host.shutdown()
    }
}

/// Opt in only in the integration job. No fallback to a development browser.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_BROWSER_RELEASE"] == "1"))
struct BrowserReleaseIntegrationTests {
    @Test(.timeLimit(.minutes(20)))
    func downloadOpenRestartAndRemove() async throws {
        let env = Fixture()
        defer { try? FileManager.default.removeItem(atPath: env.directory) }
        let release = try #require(BrowserRelease.current)
        let app = release.location(in: env.directory)
        let host = try await env.start()
        do {
            let client = try await env.client()
            defer { client.close() }
            let list = try await client.call(.surfaceList, VPSurfaceListRequest(), as: VPSurfaceListResponse.self)
            #expect(!list.kernelAvailable)
            _ = try? await client.call(.surfacePrewarm, VPEmpty(), as: VPEmpty.self)
            let status = try await client.call(.surfaceComponent, VPSurfaceComponentRequest(), as: VPSurfaceComponentResponse.self)
            #expect(status.state == "missing")
            #expect(!FileManager.default.fileExists(atPath: app.path))
            let request = VPSurfaceComponentRequest.with { $0.action = .install }
            var result = try await client.call(.surfaceComponent, request, as: VPSurfaceComponentResponse.self)
            let deadline = ContinuousClock.now + .seconds(1050)
            while ["downloading", "verifying"].contains(result.state), ContinuousClock.now < deadline {
                try await Task.sleep(for: .seconds(1))
                result = try await client.call(.surfaceComponent, VPSurfaceComponentRequest(), as: VPSurfaceComponentResponse.self)
            }
            try #require(result.state == "ready", "Browser installation failed at \(result.failure)")
            try release.verify(app)
            let opened = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with { $0.url = "about:blank" },
                                               as: VPSurfaceOpenResponse.self)
            let remove = VPSurfaceComponentRequest.with { $0.action = .remove }
            let busy = try await client.call(.surfaceComponent, remove, as: VPSurfaceComponentResponse.self)
            #expect(busy.failure == "busy")
            _ = try await client.call(.surfaceClose, VPSurfaceCloseRequest.with { $0.surfaceID = opened.surfaceID }, as: VPEmpty.self)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()

        let restarted = try await env.start()
        do {
            let client = try await env.client()
            defer { client.close() }
            let status = try await client.call(.surfaceComponent, VPSurfaceComponentRequest(), as: VPSurfaceComponentResponse.self)
            #expect(status.state == "ready")
            let remove = VPSurfaceComponentRequest.with { $0.action = .remove }
            let result = try await client.call(.surfaceComponent, remove, as: VPSurfaceComponentResponse.self)
            #expect(result.state == "missing")
            #expect(!FileManager.default.fileExists(atPath: app.path))
        } catch {
            await restarted.shutdown()
            throw error
        }
        await restarted.shutdown()
    }
}
