import Foundation
import ImageIO
import Testing
import VeilProtocol
@testable import VeilUI

struct MobileWorkspaceTests {
    @Test func usbScreenMatchesIdentityAndRejectsAmbiguousNames() {
        let first = MobileScreenSource(id: "abc", name: "Phone")
        let second = MobileScreenSource(id: "def", name: "Phone")
        let name = MobileScreenKey.name("Phone", viewer: "A")
        let id = MobileScreenKey.identifier("DEF", viewer: "A")
        #expect(MobileScreenSource.index(in: [first, second], keys: [name, id], viewer: "A") == 1)
        #expect(MobileScreenSource.index(in: [first, second], keys: [name], viewer: "A") == nil)
        #expect(MobileScreenSource.index(in: [first], keys: [name], viewer: "A") == 0)
        #expect(MobileScreenSource.index(in: [first], keys: [name], viewer: "B") == nil)
        #expect(MobileScreenSource.index(in: [first], keys: [id], viewer: "A") == nil)
    }

    @Test func fallbackPreviewDecodesPNGAndRejectsBadFrames() async throws {
        let decoder = MobilePreviewDecoder()
        let context = try #require(CGContext(data: nil, width: 32, height: 64, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, nil)
        try #require(CGImageDestinationFinalize(target))
        let decoded = try #require(await decoder.decode(data as Data))
        #expect(decoded.width == 32 && decoded.height == 64)
        #expect(await decoder.decode(Data([0, 1])) == nil)
        #expect(await decoder.decode(Data()) == nil)
    }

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

    @Test func gesturesRespectTheBezelZoomAndControlHandoff() throws {
        let size = CGSize(width: 1179, height: 2556)
        let rect = CGRect(x: 30, y: 16, width: 393, height: 852)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let jitter = CGPoint(x: center.x + 2, y: center.y - 1)
        func gesture(_ end: CGPoint, _ seconds: Double, from: CGPoint = center, frame: String = "human") -> VPMobileAction? {
            MobileWorkspace.gesture(from: from, to: end, seconds: seconds, in: rect, pixels: size, frameID: frame)
        }
        let tap = try #require(gesture(jitter, 0.08))
        #expect(tap.operation == .tap && tap.x == 589 && tap.y == 1278)
        let hold = try #require(gesture(jitter, 0.9))
        #expect(hold.operation == .swipe && hold.durationMs == 900 && hold.x == hold.endX && hold.y == hold.endY)
        let edge = try #require(gesture(CGPoint(x: 510, y: -65), 4))
        #expect(edge.operation == .swipe && edge.durationMs == 3000 && edge.endX == 1178 && edge.endY == 0)
        #expect(gesture(center, 0.1, from: .zero) == nil)
        #expect(gesture(center, 0.1, frame: "") == nil)
        #expect(gesture(center, .nan) == nil)
    }

    @Test func devicePickerSearchesNamesAndVersionsWithinEachFilter() {
        var ipad = device("tablet", .simulator)
        ipad.name = "iPad Air"; ipad.version = "18.5"; ipad.state = "stopped"
        var iphone = device("phone", .simulator)
        iphone.name = "iPhone 16"; iphone.version = "18.5"
        var pixel = device("pixel", .emulator)
        pixel.name = "Pixel"; pixel.state = "starting"
        var avd = device("avd", .avd)
        avd.state = "stopped"
        var offline = device("offline", .android)
        offline.state = "unavailable"
        let devices = [iphone, ipad, device("usb", .ios), pixel, offline, avd]
        func results(_ filter: MobileWorkspace.Filter, _ query: String = "") -> [String] {
            MobileWorkspace.groups(in: devices, query: query, filter: filter, favorites: "pixel,offline")
                .flatMap { $0.1.map(\.id) }
        }
        #expect(results(.all) == ["pixel", "phone", "offline", "usb", "tablet", "avd"])
        #expect(results(.running) == ["pixel", "phone"])
        #expect(results(.android) == ["pixel", "offline", "avd"])
        #expect(results(.ios) == ["phone", "usb", "tablet"])
        #expect(results(.all, "  IPadOS 18.5 ") == ["tablet"])
        #expect(results(.ios, "18.5") == ["phone", "tablet"])
        #expect(results(.android, "iPhone").isEmpty)
        #expect(results(.running, "air").isEmpty)
    }

    @Test func controlsAdaptWithoutCoveringTheDisplay() {
        typealias Controls = MobileWorkspace.Controls
        #expect(Controls(size: .init(width: 360, height: 340)) == .popover)
        #expect(Controls(size: .init(width: 430, height: 700)) == .drawer)
        #expect(Controls(size: .init(width: 718, height: 500)) == .sidebar)
        #expect(Controls(size: .init(width: 717, height: 510)) == .drawer)
        for available: CGFloat in [510, 600, 840, 1200] {
            #expect(Controls.height(-10, available: available) == 150)
            let maxHeight = Controls.height(5000, available: available)
            #expect(available - maxHeight >= 274 && maxHeight <= available * 0.54)
            #expect(Controls.height(212, available: available) == 212)
        }
    }
}
