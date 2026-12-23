import AppKit
import CoreVideo
import SwiftUI
import Testing
import VeilTestSupport
import VeilClientRuntime
import VeilProtocol
import VeilTransport
@testable import VeilUI

/// BRW-03: a successful configure can precede (or outlive) the next picture.
@MainActor
@Suite struct SurfaceViewportTests {
    @MainActor private final class Viewer {
        let peer: InMemoryTransport
        let session: SurfaceSession
        var sid: UInt64 = 0
        var requests: [VPSurfaceConfigureRequest] = []
        var host: Task<Void, any Error>?

        init(agent: Bool = true) {
            let (endpoint, peer) = InMemoryTransport.pair()
            self.peer = peer
            session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
            host = Task { [weak self] in
                for try await frame in peer.inbound {
                    guard let self else { return }
                    if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                        sid = frame.streamOpen.sid
                        try update(agent: agent)
                    } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                        requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                        peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                    }
                }
            }
        }

        func update(agent: Bool, override: (width: UInt32, height: UInt32, scale: Double)? = nil) throws {
            let data = try VPSurfaceWatchUpdate.with {
                $0.page.surfaceID = "page"
                if let override {
                    $0.page.viewportOverrideWidth = override.width
                    $0.page.viewportOverrideHeight = override.height
                    $0.page.viewportOverrideScale = override.scale
                }
                $0.space.controller = agent ? .agent : .none
                $0.space.epoch = 1
            }.serializedData()
            peer.send(.with { $0.streamItem = .with { $0.sid = sid; $0.payload = data } })
        }

        func layer(width: UInt32, height: UInt32) throws {
            let data = try VPSurfaceLayer.with {
                $0.contextID = 1
                $0.width = width * 2
                $0.height = height * 2
                $0.scale = 2
            }.serializedData()
            peer.send(.with { $0.mediaMeta = .with { $0.sid = sid; $0.kind = "layer"; $0.payload = data } })
        }

        func close() {
            session.stop()
            peer.close()
            host?.cancel()
        }
    }

    @Test func liveLayerKeepsNativeScaleAndRecoversFromMissingResize() async throws {
        guard RemoteLayer.isAvailable else { return }
        let viewer = Viewer()
        defer { viewer.close() }
        let session = viewer.session
        session.start()
        session.containerChanged(CGSize(width: 960, height: 720), scale: 2)
        try await waitUntil { viewer.requests.last?.width == 960 }
        try viewer.layer(width: 960, height: 720)
        try await waitUntil { session.displayRect.width == 960 }

        // A proportional shrink must not temporarily zoom text. No layer follows the first ACK.
        session.containerChanged(CGSize(width: 480, height: 360), scale: 2)
        #expect(session.layer.sublayers?.first?.affineTransform().isIdentity == true)
        #expect(session.videoSize.width == 1920)
        try await waitUntil { viewer.requests.filter { $0.width == 480 }.count == 2 }
        try viewer.layer(width: 480, height: 360)
        try await waitUntil { session.videoSize.width == 960 }
        #expect(session.displayRect.size == CGSize(width: 480, height: 360))
        #expect(session.layer.sublayers?.first?.affineTransform().isIdentity == true)
        let count = viewer.requests.count
        session.resyncIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        #expect(viewer.requests.count == count)
    }

    @Test func fixedViewportRepositionsOnSidebarChangesAndResetFitsLatestBounds() async throws {
        guard RemoteLayer.isAvailable else { return }
        let viewer = Viewer(agent: false)
        defer { viewer.close() }
        let session = viewer.session
        session.start()
        try await waitUntil { viewer.sid != 0 }
        try viewer.update(agent: false, override: (1000, 800, 2))
        try await waitUntil { session.page.viewportOverrideWidth == 1000 }
        session.containerChanged(CGSize(width: 800, height: 700), scale: 2)
        try viewer.layer(width: 1000, height: 800)
        try await waitUntil { session.videoSize.width == 2000 }
        #expect(session.displayRect.midX == 400 && session.displayRect.midY == 350)
        session.containerChanged(CGSize(width: 528, height: 700), scale: 2)
        #expect(session.displayRect == CGRect(x: 14, y: 150, width: 500, height: 400))
        #expect(session.layer.frame == session.displayRect)
        #expect(session.layer.sublayers?.first?.affineTransform().a == 0.5)
        #expect(session.normalized(CGPoint(x: 264, y: 350)) == CGPoint(x: 0.5, y: 0.5))
        session.containerChanged(CGSize(width: 900, height: 760), scale: 2)
        #expect(session.displayRect.midX == 450 && session.displayRect.midY == 380)
        #expect(viewer.requests.isEmpty)
        try viewer.update(agent: false)
        try await waitUntil { viewer.requests.last?.width == 900 && viewer.requests.last?.height == 760 }
        #expect(session.displayRect == CGRect(x: 0, y: 0, width: 1000, height: 800))
    }

    @Test func phonePreviewCentersVideoAndInputWithoutUpscaling() async throws {
        let viewer = Viewer()
        defer { viewer.close() }
        let session = viewer.session
        session.start()
        try await waitUntil { viewer.sid != 0 }
        try viewer.update(agent: true, override: (390, 844, 3))
        try await waitUntil { session.hasFixedViewport }
        session.containerChanged(CGSize(width: 760, height: 900), scale: 2)
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 1170, 2532, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        session.show(try #require(buffer))
        #expect(session.displayRect == CGRect(x: 185, y: 28, width: 390, height: 844))
        #expect(session.layer.frame == session.displayRect)
        #expect(session.normalized(CGPoint(x: 50, y: 450)) == nil)
        #expect(session.normalized(CGPoint(x: 380, y: 450)) == CGPoint(x: 0.5, y: 0.5))
        session.containerChanged(CGSize(width: 600, height: 450), scale: 2)
        #expect(session.displayRect == CGRect(x: 202.5, y: 14, width: 195, height: 422))
        #expect(session.clampedNormalized(CGPoint(x: 599, y: 225)) == CGPoint(x: 1, y: 0.5))
        #expect(viewer.requests.isEmpty)
    }

    @Test func agentViewerFollowsPanelAndWindowWithoutWaitingForHandback() async throws {
        _ = NSApplication.shared
        let viewer = Viewer()
        defer { viewer.close() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        func panel(sidebar: CGFloat) -> some View {
            HStack(spacing: 0) {
                Color.clear.frame(width: sidebar)
                SurfaceViewer(session: viewer.session, agentName: "Test")
            }
        }
        let host = NSHostingView(rootView: panel(sidebar: 240))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await waitUntil { viewer.requests.last?.width == 720 }
        let start = ContinuousClock.now
        host.rootView = panel(sidebar: 0)
        host.layoutSubtreeIfNeeded()
        try await waitUntil { viewer.requests.last?.width == 960 }
        #expect(ContinuousClock.now - start < .milliseconds(160))

        for width in stride(from: 980, through: 1140, by: 20) {
            window.setContentSize(CGSize(width: width, height: 700))
            host.layoutSubtreeIfNeeded()
        }
        host.rootView = panel(sidebar: 240)
        host.layoutSubtreeIfNeeded()
        try await waitUntil { viewer.requests.last?.width == 900 && viewer.requests.last?.height == 700 }
        #expect(!viewer.session.personMayAct)
    }
}
