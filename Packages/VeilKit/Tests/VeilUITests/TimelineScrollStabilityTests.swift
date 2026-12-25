import AppKit
import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@MainActor
@Suite struct TimelineScrollStabilityTests {
    init() {
        VeilScrollbars.install()
        _ = NSApplication.shared
    }

    private final class VisibilityBox {
        var active = Set<String>()
    }

    private func makeTimeline(turnCount: Int, toolsPerTurn: Int) -> (TimelinePresentation, Set<String>) {
        var turns = [String: VPTurn]()
        var items = [VPItem]()
        for i in 0..<turnCount {
            let turnID = "turn-\(i)"
            turns[turnID] = .with { $0.id = turnID; $0.status = .completed }
            items.append(VPItem.with {
                $0.id = "prompt-\(i)"
                $0.kind = .userMessage
                $0.status = .completed
                $0.turnID = turnID
                $0.text = "Question \(i)"
            })
            // Consecutive commands share an activity row. Interleave progress
            // messages so expanding a turn actually reveals distinct rows.
            for tool in 0..<toolsPerTurn {
                items.append(VPItem.with {
                    $0.id = "progress-\(i)-\(tool)"
                    $0.kind = .assistantMessage
                    $0.status = .completed
                    $0.turnID = turnID
                    $0.text = "Progress \(tool)"
                })
                items.append(VPItem.with {
                    $0.id = "tool-\(i)-\(tool)"
                    $0.kind = .command
                    $0.status = .completed
                    $0.turnID = turnID
                    $0.text = "tool-\(i)-\(tool)"
                })
            }
            items.append(VPItem.with {
                $0.id = "answer-\(i)"
                $0.kind = .assistantMessage
                $0.status = .completed
                $0.turnID = turnID
                $0.text = "Answer \(i)"
            })
        }
        return (TimelinePresentation(items, turns: turns), Set(turns.keys))
    }

    private func findScroll(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for sub in view.subviews { if let found = findScroll(sub) { return found } }
        return nil
    }

    private func settle(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ready())
    }

    @Test func longHistoryStaysLazyWhenCollapsingTurns() async throws {
        // Even folded, 42 prompts and replies exceed the eager message budget.
        let (timeline, allTurns) = makeTimeline(turnCount: 42, toolsPerTurn: 3)
        let foldedCount = timeline.stackRows(expandedTurns: []).count
        let expandedCount = timeline.stackRows(expandedTurns: allTurns).count
        try #require(foldedCount < expandedCount)
        let box = VisibilityBox()

        let host = NSHostingView(rootView: ScrollView {
            TimelineRowStack(timeline, expandedTurns: allTurns, spacing: 0) { row in
                Color.clear.frame(height: 300)
                    .onAppear { box.active.insert(row.id) }
                    .onDisappear { box.active.remove(row.id) }
            }
        })
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 560, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()

        try await settle { box.active.count < expandedCount && !box.active.isEmpty }

        host.rootView = ScrollView {
            TimelineRowStack(timeline, expandedTurns: [], spacing: 0) { row in
                Color.clear.frame(height: 300)
                    .onAppear { box.active.insert(row.id) }
                    .onDisappear { box.active.remove(row.id) }
            }
        }
        host.layoutSubtreeIfNeeded()
        let foldedIDs = Set(timeline.stackRows(expandedTurns: []).map(\.id))
        try await settle { !box.active.isEmpty && box.active.allSatisfy { foldedIDs.contains($0) } }
        try await Task.sleep(for: .milliseconds(80))
        #expect(box.active.count < foldedCount)
    }

    @Test func rowStackStaysEagerWhenExpandingIntoManyRows() async throws {
        // A shorter history expands to 88 rows but only 48 messages.
        let (timeline, allTurns) = makeTimeline(turnCount: 4, toolsPerTurn: 10)
        let foldedCount = timeline.stackRows(expandedTurns: []).count
        let expandedCount = timeline.stackRows(expandedTurns: allTurns).count
        try #require((10...18).contains(foldedCount) && expandedCount >= 80)
        let box = VisibilityBox()

        func makeView(_ expanded: Set<String>) -> some View {
            ScrollView {
                TimelineRowStack(timeline, expandedTurns: expanded, spacing: 0) { row in
                    Color.clear.frame(height: 120)
                        .onAppear { box.active.insert(row.id) }
                        .onDisappear { box.active.remove(row.id) }
                }
            }
        }

        let host = NSHostingView(rootView: makeView([]))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 560, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()

        try await settle { box.active.count == foldedCount }

        host.rootView = makeView(allTurns)
        host.layoutSubtreeIfNeeded()
        // A lazy stack would leave offscreen rows unmounted.
        try await settle { box.active.count == expandedCount }
    }

    @Test func rowTrackingMatchesDocumentOffsetsAndDoesNotBlockHitTesting() async throws {
        let positions = TimelineRowPositions()
        final class HitProbeView: NSView {
            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                identifier = NSUserInterfaceItemIdentifier("row-hit-probe")
            }
            required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        }
        struct ProbeRepresentable: NSViewRepresentable {
            func makeNSView(context: Context) -> NSView { HitProbeView(frame: NSRect(x: 0, y: 0, width: 100, height: 20)) }
            func updateNSView(_ nsView: NSView, context: Context) {}
        }

        let view = ScrollView {
            VStack(spacing: 10) {
                ForEach(0..<20, id: \.self) { index in
                    HStack {
                        ProbeRepresentable().frame(width: 100, height: 20)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 100)
                    .trackTimelineRow("row-\(index)", in: positions, isMessage: true)
                }
            }
            .trackTimelineDocument(positions)
        }
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 560, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScroll(host))
        let document = try #require(scroll.documentView)

        // Row i spans [110*i, 110*i + 100) in document coordinates.
        for y in [CGFloat(440), CGFloat(510), CGFloat(1500)] {
            document.scroll(NSPoint(x: 0, y: y))
            try await settle { abs(scroll.documentVisibleRect.minY - y) <= 1 }
            try await Task.sleep(for: .milliseconds(40))
            let offset = positions.visibleOffset(for: "row-4")
            if y == 1500 {
                #expect(offset == nil)
                #expect(!positions.visibleMessageIDs.contains("row-4"))
            } else {
                let actualMinY = scroll.documentVisibleRect.minY
                #expect(abs((offset ?? .infinity) - (440 - actualMinY)) <= 1)
            }
        }

        document.scroll(NSPoint(x: 0, y: 440))
        try await settle { abs(scroll.documentVisibleRect.minY - 440) <= 1 }

        func findVisibleProbe(_ view: NSView) -> HitProbeView? {
            if let probe = view as? HitProbeView, probe.window != nil {
                let rectInDoc = probe.convert(probe.bounds, to: document)
                if scroll.documentVisibleRect.contains(rectInDoc) { return probe }
            }
            for sub in view.subviews { if let found = findVisibleProbe(sub) { return found } }
            return nil
        }
        let probe = try #require(findVisibleProbe(host))
        let centerInWindow = probe.convert(NSPoint(x: probe.bounds.midX, y: probe.bounds.midY), to: nil)
        let hit = try #require(window.contentView?.hitTest(centerInWindow))
        #expect(hit === probe || probe.isDescendant(of: hit))
    }
}
