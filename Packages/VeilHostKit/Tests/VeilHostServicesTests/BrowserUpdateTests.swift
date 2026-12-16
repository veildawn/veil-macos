import CryptoKit
import Foundation
import Testing
import VeilProtocol
import VeilSurfaces
import os
@testable import VeilHostServices

struct BrowserUpdateTests {
    @Test func signedFeedRequiresExactPathsCompatibilityAndFreshness() throws {
        let signer = Curve25519.Signing.PrivateKey()
        let key = signer.publicKey.rawRepresentation
        func signed(_ name: String = "veil-browser-1.0.10-macos-arm64.zip", major: Int = 1,
                    source: String = "1.0.9") throws -> Data {
            let hash = String(repeating: "a", count: 64)
            let patch: [String: Any] = ["source": source, "bytes": 10, "sha256": hash,
                "name": "veil-browser-1.0.10-from-\(source)-macos-arm64.delta"]
            let asset: [String: Any] = ["name": name, "bytes": 100, "expanded": 120, "cef": "150.25.31",
                "cdhash": String(hash.prefix(40)), "sha256": hash, "deltas": [patch]]
            let payload = try JSONSerialization.data(withJSONObject: [
                "product": "com.veildawn.veil.browser", "version": "1.0.10", "protocolMajor": major,
                "minimumOS": 14, "issued": 1000, "expires": 2000, "assets": ["arm64": asset]
            ])
            return try JSONEncoder().encode(BrowserFeed.Envelope(payload: payload, signature: signer.signature(for: payload)))
        }
        func read(_ data: Data, now: Int64 = 1500) throws -> BrowserRelease {
            try BrowserFeed.verified(data, arch: "arm64", key: key, now: now)
        }
        let valid = try signed()
        #expect(try read(valid).patches.first?.source == "1.0.9")
        #expect(throws: ComponentFailure.expired) { try read(valid, now: 2000) }
        #expect(throws: ComponentFailure.expired) { try read(valid, now: 500) }
        #expect(throws: ComponentFailure.signature) { try BrowserFeed.verified(valid, arch: "arm64", now: nil) }
        #expect(throws: ComponentFailure.signature) { try read(signed("../other.zip")) }
        #expect(throws: ComponentFailure.signature) { try read(signed(source: "1.0.11")) }
        #expect(throws: ComponentFailure.incompatible) { try read(signed(major: 2)) }
        for invalid in ["01.1.0", "1.0.-1", "1.0.0-beta", "1.0", "1..0", "../1.0.0"] {
            #expect(BrowserFeed.numbers(invalid) == nil)
        }
    }

    @Test func pinnedRecordsKeepWorkingOfflineAndRejectTampering() throws {
        let base = try #require(BrowserRelease.current)
        let legacy = try #require(BrowserRelease.legacy)
        let record = BrowserJournal.Record(base)
        let restored = try #require(record.resolve(legacy))
        #expect(restored.version == base.version)
        #expect(restored.codeHash == base.codeHash)
        #expect(restored.sha256 == base.sha256)
        var forged = legacy
        forged.envelope = base.envelope
        #expect(BrowserJournal.Record(forged).resolve(legacy) == nil)
        forged = base
        forged.envelope = Data("{}".utf8)
        #expect(BrowserJournal.Record(forged).resolve(base) == nil)
    }

    @Test func preferencesPersistAndCleanupDoesNotFollowLinks() async throws {
        let env = Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(atPath: env.directory) }
        let base = try #require(BrowserRelease.current)
        let store = BrowserStorage(data: env.directory, base: base)
        var settings = BrowserJournal()
        settings.automatic = false
        try settings.save(store.file)
        let component = BrowserComponent(release: base, dataDirectory: env.directory)
        let journal = await component.journal
        #expect(!journal.automatic)
        let other = URL(fileURLWithPath: env.directory).appendingPathComponent("other")
        let marker = other.appendingPathComponent(base.arch + "/veil-browser.app")
        try fm.createDirectory(at: marker, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: store.root.appendingPathComponent("0.9.0"), withDestinationURL: other)
        try store.removeUnused(keeping: [])
        #expect(fm.fileExists(atPath: marker.path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_BROWSER_UPDATES"] != nil))
    func applySignedDeltaRollbackAndRecoverFromCorruptPatch() async throws {
        let env = Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(atPath: env.directory) }
        let dist = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["VEIL_TEST_BROWSER_UPDATES"]))
        let base = try #require(BrowserRelease.current)
        let old = try #require(BrowserRelease.legacy)
        let parent = old.location(in: env.directory).deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unpack.arguments = ["-x", "-k", dist.appendingPathComponent(old.url.lastPathComponent).path, parent.path]
        try unpack.run()
        unpack.waitUntilExit()
        try #require(unpack.terminationStatus == 0)
        let host = try await env.start()
        do {
            let browser = try #require(host.context.browser)
            let corrupt = OSAllocatedUnfairLock(initialState: false)
            let tool = URL(fileURLWithPath: ".build/update-tools/bin/BinaryDelta").standardizedFileURL
            let component = BrowserComponent(release: base, dataDirectory: env.directory, patchTool: tool) { _, url, _ in
                let fm = FileManager.default
                let file = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                if url.pathExtension == "delta" && corrupt.withLock({ $0 }) {
                    try Data("bad".utf8).write(to: file)
                } else {
                    try fm.copyItem(at: dist.appendingPathComponent(url.lastPathComponent), to: file)
                }
                return (file, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            func perform(_ action: VPSurfaceComponentRequest.Action) async throws -> VPSurfaceComponentResponse {
                var result = try await component.handle(.with { $0.action = action }, browser: browser)
                while ["checking", "downloading", "verifying"].contains(result.state) {
                    try await Task.sleep(for: .milliseconds(100))
                    result = try await component.handle(.init(), browser: browser)
                }
                try #require(result.state == "ready", "Operation failed at \(result.failure)")
                return result
            }
            _ = try await perform(.disableUpdates)
            let installed = try await perform(.update)
            #expect(installed.transfer == "delta")
            #expect(installed.previousVersion == old.version)
            #expect(installed.version == base.version)
            let restarted = BrowserComponent(release: base, dataDirectory: env.directory)
            let status = try await restarted.handle(.init(), browser: browser)
            #expect(status.version == base.version)
            #expect(!status.automatic)
            #expect(status.previousVersion == old.version)
            let back = try await perform(.rollback)
            #expect(back.version == old.version)
            let afterRollback = await component.journal
            #expect(afterRollback.heldVersion == base.version)
            #expect(!afterRollback.pending)
            corrupt.withLock { $0 = true }
            let fallback = try await perform(.update)
            #expect(fallback.transfer == "fallback")
            let managed = try #require(browser.configuration?.managed)
            let recovered = await component.didLaunch(managed, success: false)
            #expect(recovered)
            let cleaned = try await perform(.cleanup)
            #expect(cleaned.version == old.version)
            #expect(!fm.fileExists(atPath: base.location(in: env.directory).path))
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }
}
