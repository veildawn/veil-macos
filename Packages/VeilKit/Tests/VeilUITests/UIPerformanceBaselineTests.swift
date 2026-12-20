import Foundation
import SwiftUI
import VeilProtocol
import Testing
@testable import VeilUI

/// Opt-in benchmarks for timeline updates, Markdown parsing and native text layout (`VEIL_PERF_BASELINE=1`).
@Suite struct UIPerformanceBaselineTests {
    private static let enabled = ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"

    private static func millis(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    @Test(.enabled(if: enabled))
    @MainActor
    func markdownIncrementalStreaming() {
        var document = ""
        for section in 1...40 {
            document += """
            ## Section \(section): Architecture & Invariants

            The host engine processes `CommandEnvelope` deterministically in `Decider.decide` without performing any I/O. See [Decider.swift](file:///Packages/VeilHostKit/Sources/VeilEngine/Decider.swift) for details.

            - Item A with **bold** and *italic* text and `inline_code_\(section)`
            - Item B checking [x] completion state

            ```swift
            struct Snapshot\(section): Sendable {
                let seq: UInt64
                func apply(_ delta: Int) -> Int { seq == 0 ? delta : Int(seq) + delta }
            }
            ```

            | Metric | Baseline | Target |
            | --- | --- | --- |
            | Cold Load | 120ms | 5ms |
            | Stream Delta | 8ms | 0.2ms |


            """
        }

        // 1. Fresh full-document parse baseline (cold cache).
        var fullDurations: [Double] = []
        for _ in 0..<20 {
            let start = ContinuousClock.now
            let blocks = MarkdownParser.blocks(document)
            fullDurations.append(Self.millis(start.duration(to: .now)))
            #expect(!blocks.isEmpty)
        }
        fullDurations.sort()

        // 2. 50-step incremental streaming simulation through MarkdownRenderingCache.
        let utf8 = Array(document.utf8)
        let steps = 50
        let cache = MarkdownRenderingCache()
        var stepDurations: [Double] = []
        let streamStart = ContinuousClock.now
        for step in 1...steps {
            let cutoff = (utf8.count * step) / steps
            let prefix = String(decoding: utf8[..<cutoff], as: UTF8.self)
            let t0 = ContinuousClock.now
            let blocks = cache.blocks(for: prefix)
            stepDurations.append(Self.millis(t0.duration(to: .now)))
            #expect(!blocks.isEmpty)
        }
        let totalStreamMs = Self.millis(streamStart.duration(to: .now))
        stepDurations.sort()

        print(String(
            format: "BASELINE MarkdownParser full(%d bytes): p50=%.3fms p95=%.3fms",
            utf8.count, Self.percentile(fullDurations, 0.50), Self.percentile(fullDurations, 0.95)
        ))
        print(String(
            format: "BASELINE MarkdownRenderingCache 50-step stream(%d bytes): total=%.3fms step_p50=%.3fms step_p95=%.3fms",
            utf8.count, totalStreamMs, Self.percentile(stepDurations, 0.50), Self.percentile(stepDurations, 0.95)
        ))
    }

    @MainActor
    private func sample(_ name: String, run: (Int) -> Void) {
        var durations: [Double] = []
        for index in 0..<65 {
            let start = ContinuousClock.now
            run(index)
            if index >= 5 { durations.append(Self.millis(start.duration(to: .now))) }
        }
        durations.sort()
        print(String(format: "BASELINE %@ p50=%.3fms p95=%.3fms", name,
                     Self.percentile(durations, 0.5), Self.percentile(durations, 0.95)))
    }

    @Test(.enabled(if: enabled)) @MainActor
    func activityStreaming() throws {
        let tools = (0..<120).map { index in
            VPItem.with {
                $0.id = "step-\(index)"
                $0.turnID = "turn"
                $0.kind = .toolCall
                $0.status = .completed
                $0.toolCall.tool = "read_file"
                $0.toolCall.argumentsSummary = "Sources/Example\(index).swift"
            }
        }
        let thought = VPItem.with {
            $0.id = "thought"; $0.turnID = "turn"; $0.kind = .reasoning
            $0.status = .inProgress; $0.text = "Checking the example"
        }
        let all = tools + [thought]
        let timeline = TimelinePresentation(all, activeTurnID: "turn")
        var items = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        let row = try #require(timeline.rows.last)
        let delta = VPThreadDelta.with { $0.appends = [.with { $0.itemID = thought.id }] }
        sample("streaming thought after 120 tools") { _ in
            items[thought.id]?.text += " more"
            _ = timeline.patchRows(delta, items: items)
            if case let .activity(group) = row.value {
                _ = group.latestThoughtLine
                _ = group.detailItems
                _ = group.resultCardItems
            }
        }
        guard case let .activity(group) = row.value else {
            Issue.record("Missing activity row")
            return
        }
        #expect(group.items.last == items[thought.id])
        #expect(group.resultCardItems.count == tools.count)
        let cache = WorkResultCardCache()
        sample("rebuild cards for unchanged tools") { _ in
            _ = WorkResultCardBuilder.build(from: group.resultCardItems)
        }
        sample("reuse cards for unchanged tools") { _ in
            _ = cache.results(for: group.resultCardItems, excluding: [])
        }
        let version = row.version
        let batch = VPThreadDelta.with { $0.items = Array(tools.suffix(12)) }
        sample("12 tool results in a 120-tool group") { step in
            for item in batch.items { items[item.id]?.toolCall.resultSummary = "Finished step \(step)" }
            _ = timeline.patchRows(batch, items: items)
        }
        #expect(row.version == version + 65)
        #expect(timeline.sources.last == items[tools.last!.id])
    }

    @Test(.enabled(if: enabled)) @MainActor
    func nativeStreamingText() {
        VeilScrollbars.install()
        _ = NSApplication.shared
        var text = InlineText.attributed(String(repeating: "Check **status** for `sample.swift` and review. ", count: 60), size: 14)
        func reply() -> some View {
            SelectableMarkdown(value: text, size: 14, weight: .regular, muted: false)
                .frame(width: 720).fixedSize(horizontal: false, vertical: true)
        }
        func textView(in node: NSView) -> MarkdownTextView? {
            if let text = node as? MarkdownTextView { return text }
            return node.subviews.lazy.compactMap(textView(in:)).first
        }
        let host = NSHostingView(rootView: reply())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 720),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        sample("native styled text append and layout") { _ in
            text.append(AttributedString(" next"))
            host.rootView = reply()
            host.layoutSubtreeIfNeeded()
        }
        #expect(textView(in: host)?.string == String(text.characters))
    }
}
