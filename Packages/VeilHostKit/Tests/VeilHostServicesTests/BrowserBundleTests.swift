import Foundation
import Testing
@testable import VeilHostServices

@Suite struct BrowserBundleTests {
    @Test func explicitDevelopmentOverrideDoesNotUseManagedDownloads() throws {
        let env = Fixture()
        var config = env.configuration()
        config.browserApp = env.directory + "/override/veil-browser.app"
        let kernel = try #require(VeilHost.browserConfiguration(config))
        #expect(kernel.appPath == config.browserApp)
        #expect(kernel.managed == nil)
        #expect(!kernel.isInstalled)
    }

    @Test func standaloneHostIgnoresUnpinnedDataDirectoryComponents() throws {
        let env = Fixture()
        defer { try? FileManager.default.removeItem(atPath: env.directory) }
        let stale = env.directory + "/browsers/999.0/veil-browser.app"
        try FileManager.default.createDirectory(atPath: stale, withIntermediateDirectories: true)
        let release = try #require(BrowserRelease.current)
        let kernel = try #require(VeilHost.browserConfiguration(env.configuration()))
        #expect(kernel.appPath == release.location(in: env.directory).path)
        #expect(kernel.managed != nil)
        #expect(!kernel.isInstalled)
        #expect(kernel.rootDirectory == env.directory + "/browser-profiles")
    }
}
