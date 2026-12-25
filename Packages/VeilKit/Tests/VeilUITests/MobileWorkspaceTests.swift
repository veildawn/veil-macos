import Foundation
import Testing
import VeilProtocol
import VeilUI

struct MobileWorkspaceTests {
    private func device(_ id: String, _ kind: VPMobileKind, _ agent: String = "") -> VPMobileDevice {
        .with { $0.id = id; $0.kind = kind; $0.state = "ready"; $0.agentThreadID = agent }
    }

    @Test func autoSelectionNeverOpensPhysicalDevices() {
        let phone = device("usb", .android, "thread")
        let a = device("a", .simulator)
        let b = device("b", .emulator, "thread")
        #expect(MobileWorkspace.initial([phone], thread: "thread", last: "usb") == nil)
        #expect(MobileWorkspace.initial([phone, a, b], thread: "thread", last: "a") == "b")
        #expect(MobileWorkspace.initial([phone, a, b], thread: "other", last: "a") == "a")
        #expect(MobileWorkspace.initial([phone, a, b], thread: "other", last: "") == nil)
        #expect(MobileWorkspace.initial([phone, a], thread: "other", last: "") == "a")
    }

    @Test func bootFollowsOnlyTheRequestedVirtualDevice() {
        var emulator = device("running", .emulator)
        emulator.bootDeviceID = "avd"
        #expect(MobileWorkspace.successor("avd", in: [emulator]) == "running")
        #expect(MobileWorkspace.successor("other", in: [emulator]) == nil)
    }

    @Test func previewPreservesAspectAndBoundsPan() {
        let view = CGSize(width: 360, height: 600)
        let portrait = CGSize(width: 1000, height: 2000)
        let fit = MobileWorkspace.fit(portrait, in: view, zoom: 1, pan: CGSize(width: 10, height: 30))
        #expect(fit == CGRect(x: 30, y: 0, width: 300, height: 600))
        let zoom = MobileWorkspace.fit(portrait, in: view, zoom: 2, pan: CGSize(width: 300, height: -500))
        #expect(zoom == CGRect(x: 0, y: -600, width: 600, height: 1200))
    }

    @Test func touchCoordinatesFollowRotatedFrameDimensions() throws {
        let portraitRect = CGRect(x: 30, y: 0, width: 300, height: 600)
        let p = try #require(MobileWorkspace.touch(CGPoint(x: 180, y: 300), in: portraitRect, pixels: CGSize(width: 1000, height: 2000)))
        #expect(p == CGPoint(x: 500, y: 1000))
        // Landscape frame: the same normalized position uses landscape width/height.
        let landscapeRect = CGRect(x: 0, y: 60, width: 600, height: 300)
        let l = try #require(MobileWorkspace.touch(CGPoint(x: 300, y: 210), in: landscapeRect, pixels: CGSize(width: 2000, height: 1000)))
        #expect(l == CGPoint(x: 1000, y: 500))
        #expect(MobileWorkspace.touch(CGPoint(x: 10, y: 10), in: portraitRect, pixels: CGSize(width: 1000, height: 2000)) == nil)
    }
}
