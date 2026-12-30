import SwiftUI
import Testing
import VeilProtocol
import VeilTestSupport
@testable import VeilUI

@Suite @MainActor struct ChatLayoutTests {
    @Test func groupsOnlyAdjacentMessagesWithinThreeMinutes() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let groups = ChatGrouping.groups([
            ("a", .user, 1, false), ("b", .user, 180_000, false), ("c", .user, 181_000, false),
            ("d", .user, 361_000, false), ("e", .member("1"), 362_000, false),
            ("f", .member("2"), 363_000, false), ("g", .member("2"), 364_000, true),
            ("tool", nil, 365_000, false), ("h", .member("2"), 366_000, false),
            ("i", .member("2"), 365_000, false), ("j", .member("2"), 86_399_999, false),
            ("k", .member("2"), 86_400_000, false), ("l", .member("2"), 86_400_001, false)
        ], calendar: calendar)
        #expect(Set(groups.keys) == ["a", "b", "c", "k", "l"])
        #expect(groups["a"]?.continues == false)
        #expect(groups["b"]?.continues == true && groups["b"]?.hasNext == true)
        #expect(groups["c"]?.hasNext == false)
        #expect(groups["l"]?.continues == true)
    }

    private struct Marker: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    @Test(arguments: [true, false], [325.0, 760.0])
    func chatActionsUseTheThreadFooterWithoutChangingMessageHeight(sent: Bool, width: CGFloat) {
        _ = NSApplication.shared
        let item = VPItem.with {
            $0.id = "message"
            $0.turnID = "turn"
            $0.kind = sent ? .userMessage : .assistantMessage
            $0.status = .completed
            $0.text = String(repeating: "一行很长的文字 ", count: 24)
        }
        let row = TimelineRowView(sent ? .user(item) : .assistant(item), turnActive: false,
                                  onFork: { _ in }, onQuote: { _ in })
        let baseline = NSHostingView(rootView: row.frame(width: width)).fittingSize
        let marker = NSView()
        let accessory = AnyView(Color.clear.frame(width: 22, height: 22).background(Marker(view: marker)))
        let host = NSHostingView(rootView: row.environment(\.timelineMessageAccessory, accessory).frame(width: width))
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        let frame = marker.convert(marker.bounds, to: host)
        #expect(host.frame.size == baseline)
        #expect(frame.width == 22)
        #expect(frame.minX >= 0 && frame.maxX <= width)
        #expect(frame.minY >= 0 && frame.maxY <= baseline.height)
    }

    @Test(arguments: [true, false])
    func composerWrapsControlsWithoutChangingTheSendButton(chat: Bool) {
        _ = NSApplication.shared
        let send = NSView()
        let toolbar = ComposerToolbar {
            Color.clear.frame(width: 90, height: 28)
        } status: {
            Color.clear.frame(width: chat ? 150 : 50, height: 28)
        } picker: {
            if !chat { Color.clear.frame(width: 100, height: 26) }
        } send: {
            Color.clear.frame(width: 28, height: 28).background(Marker(view: send))
        }
        for (width, height): (CGFloat, CGFloat) in [(480, 28), (260, 64)] {
            let host = NSHostingView(rootView: toolbar.frame(width: width))
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            let frame = send.convert(send.bounds, to: host)
            #expect(host.frame.height == height)
            #expect(frame.size == CGSize(width: 28, height: 28))
            #expect(frame.maxX == width)
        }
    }

    @Test func waitingHintAndJumpHaveOneSharedVisibilityPolicy() async throws {
        _ = NSApplication.shared
        let follow = AutoScrollBox()
        let title = Text(verbatim: "Jump")
        let jump = NSHostingView(rootView: TimelineJumpButton(follow: follow, title: title) {})
        let hint = NSHostingView(rootView: TimelineJumpButton(follow: follow, title: title, hint: Text(verbatim: "Waiting")) {})
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView?.addSubview(jump)
        window.contentView?.addSubview(hint)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        #expect(jump.fittingSize.height == 0 && hint.fittingSize.height == 0)
        _ = follow.handleMetrics(.init(contentHeight: 1000, viewportHeight: 400, visibleMinY: 600, visibleMaxY: 1000))
        _ = follow.handleScrollPhase(interacting: true)
        #expect(!follow.followsSizeChanges && follow.isFollowing)
        _ = follow.handleMetrics(.init(contentHeight: 1000, viewportHeight: 400, visibleMinY: 590, visibleMaxY: 990))
        try await waitUntil { jump.fittingSize.height == 0 && hint.fittingSize.height == 30 }
        _ = follow.handleMetrics(.init(contentHeight: 1000, viewportHeight: 400, visibleMinY: 300, visibleMaxY: 700))
        try await waitUntil { jump.fittingSize == CGSize(width: 30, height: 30) }
        #expect(hint.fittingSize.width > jump.fittingSize.width)
        #expect(follow.handleContentSignal() == .none)
        #expect(follow.requestScrollToBottom(animated: true) == .scrollToBottom(animated: true))
        try await waitUntil { jump.fittingSize.height == 0 && hint.fittingSize.height == 0 }
        #expect(follow.followsSizeChanges && follow.isFollowing)
    }

    @Test func jumpButtonRemovesGlowWhenTurnEndsWithoutHidingButton() async throws {
        _ = NSApplication.shared
        let follow = AutoScrollBox(following: false)
        _ = follow.handleMetrics(.init(contentHeight: 1000, viewportHeight: 400, visibleMinY: 300, visibleMaxY: 700))
        func button(running: Bool) -> TimelineJumpButton {
            TimelineJumpButton(follow: follow, title: Text(verbatim: "Jump"), isRunning: running) {}
        }
        func hasGlow(_ view: NSView) -> Bool {
            view is JumpGlowLayerView || view.subviews.contains { hasGlow($0) }
        }

        let host = NSHostingView(rootView: button(running: true))
        let window = NSWindow(contentRect: CGRect(x: -5000, y: 0, width: 80, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await waitUntil { hasGlow(host) }
        host.rootView = button(running: false)
        try await waitUntil { !hasGlow(host) }
        #expect(host.fittingSize == CGSize(width: 30, height: 30))
        host.rootView = button(running: true)
        try await waitUntil { hasGlow(host) }
    }

    @Test func jumpArrowRunsOnItsLayerAndStopsWhenDetached() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 80, height: 80),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let arrow = JumpArrowLayerView()
        arrow.frame = NSRect(x: 20, y: 20, width: 14, height: 16)
        window.contentView?.addSubview(arrow)
        arrow.layoutSubtreeIfNeeded()
        let icon = try #require(arrow.icon.layer)
        let nudge = try #require(icon.animation(forKey: "nudge") as? CAKeyframeAnimation)
        #expect(nudge.duration == 2.8)
        #expect(nudge.preferredFrameRateRange == DecorationFrameRate.range)
        #expect(arrow.icon.frame == arrow.bounds)
        #expect(arrow.hitTest(.init(x: 25, y: 25)) == nil)
        arrow.removeFromSuperview()
        #expect(icon.animation(forKey: "nudge") == nil)
    }

    @Test func jumpButtonGlowAnimatesOnGPUAndRespectsReduceMotion() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let glow = JumpGlowLayerView()
        glow.frame = NSRect(x: 85, y: 85, width: 30, height: 30)
        window.contentView?.addSubview(glow)
        glow.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }

        let layers = try #require(glow.hostLayer.sublayers)
        #expect(layers.count == 3)
        let sonar = layers[0]
        let rim = layers[2]
        let rimGradient = try #require(rim.sublayers?.first)

        let turn = try #require(rimGradient.animation(forKey: "turn") as? CABasicAnimation)
        #expect(turn.duration == JumpGlowLayerView.idlePeriod)
        #expect(turn.preferredFrameRateRange == DecorationFrameRate.range)
        #expect(sonar.animation(forKey: "sonar") != nil)

        glow.hovering = true
        #expect(rim.opacity == 1)

        glow.animated = false
        #expect(rimGradient.animation(forKey: "turn") == nil)
        #expect(sonar.animation(forKey: "sonar") == nil)
        #expect(sonar.opacity == 0)

        glow.animated = true
        #expect(rimGradient.animation(forKey: "turn") != nil)
        #expect(sonar.animation(forKey: "sonar") != nil)
    }
}
