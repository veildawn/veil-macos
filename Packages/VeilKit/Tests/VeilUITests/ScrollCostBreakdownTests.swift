import AppKit
import SwiftUI
import VeilProtocol
import Testing
@testable import VeilUI

/// Opt-in breakdown of what one scroll step costs on the main thread
/// (`VEIL_PERF_BASELINE=1`). A narrower harness than `timelineScrollFrames`,
/// with simpler rows so the cost of the stack, the tracking and the text can
/// be told apart. It times the scroll call and the synchronous layout only;
/// work the run loop defers to later in the same frame is left out.
@Suite struct ScrollCostBreakdownTests {
    private static let enabled = ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"
    private static let rows = 400
    private static let rowHeight: CGFloat = 555

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    private static func millis(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// A row that remembers its measured height and then asks for it up front,
    /// so a lazy stack no longer has to re-measure the content on each pass.
    private struct FixedRow<Content: View>: View {
        let index: Int
        @ViewBuilder let content: () -> Content
        @State private var height: CGFloat?

        var body: some View {
            if let height {
                content().frame(height: height, alignment: .top)
            } else {
                content()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
        }
    }

    @MainActor private func findScrollView(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap(findScrollView).first
    }

    @Test(.enabled(if: enabled)) @MainActor
    func breakdown() throws {
        VeilScrollbars.install()
        _ = NSApplication.shared
        let reply = (0..<9).map { "第 \($0) 行：项目文件里有几处修改，需要运行 make test 确认结果。" }.joined(separator: "\n")
        let positions = TimelineRowPositions()

        func measured(_ label: String, tracked: Bool = false, lazy: Bool = true,
                      content: @escaping (Int) -> AnyView) throws {
            let list = Group {
                if lazy {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(0..<Self.rows, id: \.self) { index in
                            if tracked {
                                content(index).trackTimelineRow("row-\(index)", in: positions, isMessage: true)
                            } else {
                                content(index)
                            }
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(0..<Self.rows, id: \.self) { index in
                            if tracked {
                                content(index).trackTimelineRow("row-\(index)", in: positions, isMessage: true)
                            } else {
                                content(index)
                            }
                        }
                    }
                }
                Color.clear.frame(height: 145)
            }
            let view = ScrollView {
                if tracked {
                    list.trackTimelineDocument(positions)
                } else {
                    list
                }
            }
            let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 760, height: 800),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            defer { window.orderOut(nil) }
            let start = ContinuousClock.now
            let host = NSHostingView(rootView: view)
            window.contentView = host
            window.orderBack(nil)
            host.layoutSubtreeIfNeeded()
            let scroll = try #require(findScrollView(host))
            let document = try #require(scroll.documentView)
            for _ in 0..<400 {
                Self.spin(0.002)
                if document.frame.height > 0 { break }
            }
            Self.spin(0.2)
            var frames: [Double] = []
            var setup: [Double] = []
            for step in 0..<1200 {
                let phase = step % 200
                let y = phase < 100 ? CGFloat(phase) * 60 : CGFloat(200 - phase) * 60
                Self.spin(0.004)
                let t0 = CFAbsoluteTimeGetCurrent()
                document.scroll(NSPoint(x: 0, y: y))
                host.layoutSubtreeIfNeeded()
                let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                // The first pass of each ping-pong mounts rows; later passes reuse them.
                if step >= 400 { frames.append(elapsed) } else { setup.append(elapsed) }
            }
            let sorted = frames.sorted()
            let first = setup.sorted()
            print(String(format: "BREAKDOWN %@ height=%.0f initial=%.1fms | later passes p50=%.2fms p90=%.2fms p99=%.2fms max=%.2fms | first pass p50=%.2fms p99=%.2fms",
                         label, document.frame.height, Self.millis(start.duration(to: .now)),
                         Self.percentile(sorted, 0.5), Self.percentile(sorted, 0.9), Self.percentile(sorted, 0.99), sorted.last ?? 0,
                         Self.percentile(first, 0.5), Self.percentile(first, 0.99)))
        }

        func text(_ index: Int) -> AnyView {
            AnyView(Text(verbatim: "\(index) " + reply).font(.system(size: 14)))
        }

        try measured("1 plain-fixed VStack", lazy: false) { _ in AnyView(Color.black.frame(height: Self.rowHeight)) }
        try measured("2 lazy-fixed", lazy: true) { _ in AnyView(Color.black.frame(height: Self.rowHeight)) }
        try measured("3 lazy-text", content: text)
        try measured("4 lazy-text tracked", tracked: true, content: text)
        try measured("5 lazy-text fixed-height", lazy: true) { index in
            AnyView(FixedRow(index: index) { text(index) })
        }
        try measured("6 lazy-markdown", content: { _ in AnyView(MarkdownView(reply)) })
        try measured("7 lazy-markdown fixed-height", lazy: true) { index in
            AnyView(FixedRow(index: index) { MarkdownView(reply) })
        }
        try measured("8 lazy-markdown tracked", tracked: true, content: { _ in AnyView(MarkdownView(reply)) })
    }
}
