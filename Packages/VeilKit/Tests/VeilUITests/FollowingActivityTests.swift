import SwiftUI
import Testing
import VeilClientRuntime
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
                    Activity(row: row, disclosure: disclosure)
                    WorkingHeaderRowView(startedAtMs: 1)
                        .trackTimelineRow("header", in: positions)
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

    @Test func settledTurnsOmitReasoningWhileRunningTurnStreamsLivePreview() async throws {
        var model = ThreadModel()
        let settledTurn = VPTurn.with {
            $0.id = "t-settled"; $0.ordinal = 1; $0.status = .completed
            $0.startedAtMs = 1_700_000_000_000; $0.completedAtMs = 1_700_000_008_000
            $0.changeStats = .with { $0.files = 2; $0.additions = 31; $0.deletions = 8 }
        }
        let runningTurn = VPTurn.with {
            $0.id = "t-live"; $0.ordinal = 2; $0.status = .running
            $0.startedAtMs = Int64(Date.now.timeIntervalSince1970 * 1000) - 66_000
        }
        let items: [VPItem] = [
            .with {
                $0.id = "u1"; $0.turnID = "t-settled"; $0.ordinal = 1
                $0.kind = .userMessage; $0.status = .completed
                $0.text = "优化历史会话加载性能，不要搞两套不同待遇"
            },
            .with {
                $0.id = "r1"; $0.turnID = "t-settled"; $0.ordinal = 2
                $0.kind = .reasoning; $0.status = .completed
                $0.text = "HISTORICAL_REASONING_SHOULD_NOT_RENDER " + String(repeating: "CoT ", count: 500)
            },
            .with {
                $0.id = "tool1"; $0.turnID = "t-settled"; $0.ordinal = 3
                $0.kind = .toolCall; $0.status = .completed
                $0.toolCall.tool = "Read"; $0.toolCall.argumentsSummary = #"{"path":"/repo/Queries.swift"}"#
            },
            .with {
                $0.id = "cmd1"; $0.turnID = "t-settled"; $0.ordinal = 4
                $0.kind = .command; $0.status = .completed
                $0.command.command = "swift test --filter TimelineWindowTests"; $0.command.exitCode = 0
            },
            .with {
                $0.id = "a1"; $0.turnID = "t-settled"; $0.ordinal = 5
                $0.kind = .assistantMessage; $0.status = .completed
                $0.text = "已在快照查询、历史分页与客户端状态机中统一过滤已结束回合的思考内容，仅在运行中实时展示单行思考流。"
            },
            .with {
                $0.id = "u2"; $0.turnID = "t-live"; $0.ordinal = 6
                $0.kind = .userMessage; $0.status = .completed
                $0.text = "再检查一下展开已完成回合时的工具明细与流式状态"
            },
            .with {
                $0.id = "tool2"; $0.turnID = "t-live"; $0.ordinal = 7
                $0.kind = .toolCall; $0.status = .completed
                $0.toolCall.tool = "Read"; $0.toolCall.argumentsSummary = #"{"path":"/repo/TimelineActivityViews.swift"}"#
            },
            .with {
                $0.id = "r2"; $0.turnID = "t-live"; $0.ordinal = 8
                $0.kind = .reasoning; $0.status = .inProgress
                $0.text = "**核对活动分组**\n\n正在检查运行态单行思考摘要与折叠过渡"
            },
        ]
        model.apply(.with {
            $0.snapshot = .with {
                $0.turns = [settledTurn, runningTurn]
                $0.items = items
            }
        }, seq: 1)
        #expect(model.items["r1"] == nil)

        let timeline = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: "t-live")
        let expandedTurns: Set<String> = ["t-settled"]
        func makeCanvas(_ presentation: TimelinePresentation) -> some View {
            VStack(alignment: .leading, spacing: 14) {
                TimelineRowStack(presentation, expandedTurns: expandedTurns, spacing: 14) { row in
                    let isLiveTurn = row.turnID == "t-live"
                    let isTrailing = row.id == presentation.liveTrailingActivityRowID
                    if row.id == presentation.workingAnchorRowID {
                        WorkingHeaderRowView(startedAtMs: runningTurn.startedAtMs)
                    }
                    if let fold = presentation.turnFoldsByAnchor[row.id] {
                        TurnFoldRowView(fold, expanded: expandedTurns.contains(fold.turnID), toggle: {})
                    }
                    if !presentation.isRowHidden(row.id, expandedTurns: expandedTurns) {
                        TimelineRowView(
                            row.value,
                            turnActive: isLiveTurn,
                            isLiveTrailing: isLiveTurn && isTrailing,
                            workspaceRoot: "/repo",
                            assistantMeta: row.id == "a1" ? { _ in
                                AssistantMessageMeta(modelLabel: "Gemini Carbon", timestampMs: 1_700_000_008_000, turnID: "t-settled",
                                                     changeStats: settledTurn.changeStats)
                            } : nil,
                            isActivityExpanded: row.turnID == "t-settled" ? true : false
                        )
                        .environment(\.veilFooterActivity, isLiveTurn)
                    }
                }
                if let status = presentation.runningActivity(in: "t-live") {
                    BottomLiveStatusView(status).environment(\.veilToolDensity, .detailed)
                }
            }
            .padding(24)
            .frame(width: 820, alignment: .leading)
            .background(VeilTheme.background)
            .environment(\.colorScheme, .light)
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: makeCanvas(timeline))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        let fit1 = host.fittingSize
        window.setContentSize(NSSize(width: 820, height: max(420, fit1.height)))
        host.layoutSubtreeIfNeeded()

        func capturePNG(_ view: NSView) throws -> Data {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            return try #require(rep.representation(using: .png, properties: [:]))
        }
        func containsString(_ view: NSView, _ needle: String) -> Bool {
            if let textView = view as? NSTextView, textView.string.contains(needle) { return true }
            if let textField = view as? NSTextField, textField.stringValue.contains(needle) { return true }
            return view.subviews.contains { containsString($0, needle) }
        }

        #expect(!containsString(host, "HISTORICAL_REASONING_SHOULD_NOT_RENDER"))
        let frame1 = try capturePNG(host)

        let delta = VPThreadDelta.with {
            $0.appends = [.with { $0.itemID = "r2"; $0.text = "。确认已完成回合零思考块残留" }]
        }
        model.apply(.with { $0.delta = delta }, seq: 2)
        #expect(timeline.patch(delta, items: model.items))
        host.rootView = makeCanvas(timeline)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(220))
        host.layoutSubtreeIfNeeded()
        let frame2 = try capturePNG(host)
        #expect(frame1 != frame2)

        if let dir = ProcessInfo.processInfo.environment["VEIL_EXPORT_TIMELINE_PREVIEW_DIR"], !dir.isEmpty {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try frame1.write(to: URL(fileURLWithPath: dir).appendingPathComponent("timeline-live-frame1.png"), options: .atomic)
            try frame2.write(to: URL(fileURLWithPath: dir).appendingPathComponent("timeline-live-frame2.png"), options: .atomic)
        }
    }
}
