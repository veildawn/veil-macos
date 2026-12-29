import AppKit
import SwiftUI
import Testing
@testable import VeilUI

@MainActor
@Suite struct AgentLogoTests {
    private let drivers = ["claude", "codex", "trae", "antigravity", "kiro", "grok", "zcode", "kimi", "pi", "opencode", "dsh", "workbuddy", "devin"]

    @Test func everySupportedAgentHasAMark() {
        for driver in drivers {
            #expect(AgentLogo.hasMark(driver), "missing asset agent.\(driver)")
        }
    }

    @Test func distinctByDefaultAndNeutralOnlyWhenSelected() throws {
        _ = NSApplication.shared
        let suite = "com.veildawn.veil.tests.icons.\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        func render(_ driver: String) throws -> Data {
            let view = AgentLogo(driver, size: 32).defaultAppStorage(preferences)
            let renderer = ImageRenderer(content: view)
            let image = try #require(renderer.cgImage)
            return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        }
        let robot = try render("replay")
        let marks = try drivers.map(render)
        #expect(Set(marks).count == drivers.count)
        #expect(!marks.contains(robot))
        preferences.set(true, forKey: AgentLogo.neutralIconsKey)
        #expect(try drivers.map(render).allSatisfy { $0 == robot })
        preferences.set(false, forKey: AgentLogo.neutralIconsKey)
        #expect(try drivers.map(render) == marks)
    }

    @Test func replayAndUnknownAgentsFallBackToRobotSymbol() {
        #expect(!AgentLogo.hasMark("replay"))
        #expect(!AgentLogo.hasMark("nonexistent"))
    }
}
