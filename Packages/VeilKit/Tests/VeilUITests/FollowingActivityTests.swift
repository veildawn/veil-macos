import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct FollowingActivityTests {
    init() {
        VeilScrollbars.install()
        _ = NSApplication.shared
    }

    @Observable final class Disclosure {
        var expanded = false
    }

    private struct Activity: View {
        let row: TimelinePresentation.Row
        let disclosure: Disclosure
        var body: some View {
            if case let .activity(group) = row.value {
                ActivityGroupView(group, turnActive: true, isLiveTrailing: true, isExpanded: disclosure.expanded)
            }
        }
    }

    @Test(arguments: [false, true]) func shortThoughtUsesOnlyItsNaturalHeight(grouped: Bool) throws {
        let command = VPItem.with {
            $0.id = "command"; $0.turnID = "turn"; $0.kind = .command; $0.status = .completed
            $0.command.command = "echo example"
        }
        let item = VPItem.with {
            $0.id = "thought"; $0.turnID = "turn"; $0.kind = .reasoning; $0.status = .inProgress
            $0.text = "A short thought"
        }
        let group = ActivityGroup(items: grouped ? [command, item] : [item])
        let host = NSHostingView(rootView: ActivityGroupView(group, turnActive: true, isLiveTrailing: true, isExpanded: true)
            .frame(width: 620).fixedSize(horizontal: false, vertical: true))
        let height = host.fittingSize.height
        #expect(height > 32 && height < 145)
    }

    @Test(arguments: [0, 3, 18]) func expandingLiveThoughtShowsTextOnFirstLayout(commands: Int) async throws {
        let tools = (0..<commands).map { index in
            VPItem.with {
                $0.id = "tool-\(index)"; $0.turnID = "turn"; $0.kind = .command; $0.status = .completed
                $0.command.command = "echo example"
            }
        }
        let thought = VPItem.with {
            $0.id = "live"; $0.turnID = "turn"; $0.kind = .reasoning; $0.status = .inProgress
            $0.text = String(repeating: "检查展示结果，确认工具与正文在同一行内正常显示。", count: 60 + commands)
        }
        let group = ActivityGroup(items: tools + [thought])
        func activity(_ expanded: Bool) -> some View {
            ActivityGroupView(group, turnActive: true, isLiveTrailing: true, isExpanded: expanded)
                .frame(width: 720).fixedSize(horizontal: false, vertical: true)
        }
        func visibleText(_ view: NSView) -> Bool {
            if let text = view as? MarkdownTextView { return !text.string.isEmpty && text.visibleRect.height > 0 }
            return view.subviews.contains { visibleText($0) }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: activity(false))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        host.rootView = activity(true)
        host.layoutSubtreeIfNeeded()
        let first = host.fittingSize.height
        let firstVisible = visibleText(host)
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        let settled = host.fittingSize.height
        #expect(firstVisible)
        #expect(visibleText(host))
        #expect(first == settled)
        #expect(settled > 200 && settled < 330)
    }

    @Test func followingKeepsThinkingHeaderAndReceiptsStationary() async throws {
        let command = VPItem.with {
            $0.id = "tool"; $0.turnID = "turn"; $0.kind = .command; $0.status = .completed
        }
        var thought = VPItem.with {
            $0.id = "thought"; $0.turnID = "turn"; $0.kind = .reasoning; $0.status = .inProgress
            $0.text = "Checking a pattern"
        }
        let timeline = TimelinePresentation([command, thought], activeTurnID: "turn")
        let row = try #require(timeline.rows.last)
        let delta = VPThreadDelta.with { $0.appends = [.with { $0.itemID = "thought" }] }
        // A fully delivered batch has no row to track.
        let receipts = (0..<20).map { i in
            VPDecisionReceipt.with { $0.requestID = "request-\(i)"; $0.delivery = i == 0 ? .pending : .sent }
        }
        let disclosure = Disclosure()
        let tracker = AutoScrollBox()
        let positions = TimelineRowPositions()
        var samples: [ScrollViewportMetrics] = []
        var corrections = 0
        let view = ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Color.clear.frame(height: 2000)
                    WorkingHeaderRowView(.working(startedAtMs: 1))
                        .trackTimelineRow("header", in: positions)
                    Activity(row: row, disclosure: disclosure)
                    DecisionReceiptsView(receipts).trackTimelineRow("receipts", in: positions)
                    Color.clear.frame(height: 140).id("bottom")
                }
                .trackTimelineDocument(positions) { metrics in
                    samples.append(metrics)
                    if case .scrollToBottom = tracker.handleMetrics(metrics) {
                        corrections += 1
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .defaultScrollAnchor(.bottom)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 440),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let deadline = ContinuousClock.now + .seconds(3)
        while samples.last?.distanceFromBottom != 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let initial = try #require(samples.last)
        let header = try #require(positions.visibleOffset(for: "header"))
        let receipt = try #require(positions.visibleOffset(for: "receipts"))
        samples = []
        corrections = 0
        let long = String(repeating: "This sentence grows as more text arrives ", count: 8)
        for suffix in [" " + long, ". Next", "。继续检查", String(repeating: "测试换行", count: 36), "\n```", "\nNew line"] {
            thought.text += suffix
            try #require(timeline.patch(delta, items: ["thought": thought]))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        let heights = Set(samples.map(\.contentHeight) + [initial.contentHeight])
        #expect(heights.count == 1)
        #expect(corrections == 0)
        #expect(positions.visibleOffset(for: "header") == header)
        #expect(positions.visibleOffset(for: "receipts") == receipt)
        #expect(tracker.tracker.isFollowing)

        // The outer document should grow once per opening, even when the
        // inner reasoning text keeps streaming and starts scrolling itself.
        for _ in 0..<3 {
            samples.removeAll()
            disclosure.expanded = true
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let opened = try #require(samples.last)
            #expect(opened.contentHeight > initial.contentHeight)
            #expect(opened.distanceFromBottom <= 1)
            for _ in 0..<4 {
                thought.text += "\n\n" + long
                try #require(timeline.patch(delta, items: ["thought": thought]))
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(Set(samples.map(\.contentHeight)) == [opened.contentHeight])
            #expect(positions.visibleOffset(for: "receipts") == receipt)
            #expect(tracker.tracker.isFollowing)
            disclosure.expanded = false
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            #expect(positions.visibleOffset(for: "header") == header)
            #expect(positions.visibleOffset(for: "receipts") == receipt)
            #expect(tracker.tracker.isFollowing)
        }
    }
}
