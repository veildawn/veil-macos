import AppKit
import SwiftUI
import Testing
@testable import VeilUI

/// Opt-in: which part of a Markdown row pays for a mount (`VEIL_PERF_BASELINE=1`).
@Suite struct MarkdownComponentCostTests {
    private static let enabled = ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"
    private let width: CGFloat = 620
    private let sentence = "项目文件里有 **几处修改**，需要运行 `make test` 确认结果。"
    private let code = String(repeating: "let name = \"Hello world!\"\n", count: 40)

    private func percentile(_ sorted: [Double], _ p: Double) -> Double {
        sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    private func sample(_ name: String, runs: Int = 40, _ run: () -> Void) {
        var durations: [Double] = []
        for index in 0..<(runs + 5) {
            let start = CFAbsoluteTimeGetCurrent()
            run()
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
            if index >= 5 { durations.append(elapsed) }
        }
        let sorted = durations.sorted()
        print(String(format: "COMPONENT %@ p50=%.3fms p90=%.3fms", name,
                     percentile(sorted, 0.5), percentile(sorted, 0.9)))
    }

    @Test(.enabled(if: Self.enabled)) @MainActor
    func components() {
        VeilScrollbars.install()
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 760, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        func mount(_ label: String, @ViewBuilder _ content: () -> some View) {
            sample(label) {
                let host = NSHostingView(rootView: content().frame(width: width).fixedSize(horizontal: false, vertical: true))
                window.contentView = host
                host.layoutSubtreeIfNeeded()
            }
        }
        let attributed = InlineText.attributed(sentence, size: 14)
        let checklist = (1...8).map { "- [ ] 第 \($0) 步：检查项目文件里的修改并确认结果" }
        guard case let .list(list) = MarkdownParser.parseTopLevel(checklist.joined(separator: "\n")).blocks[0] else {
            Issue.record("Expected a list block")
            return
        }

        mount("A SelectableMarkdown bare") { SelectableMarkdown(value: attributed, size: 14, weight: .regular, muted: false) }
        mount("B InlineText") { InlineText(sentence, size: 14) }
        mount("B2 InlineText + router only") {
            InlineText(sentence, size: 14).interceptMarkdownFileLinks(nil, webURL: nil)
        }
        mount("C list item HStack") {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.square.fill").font(.system(size: 13)).frame(width: 15, height: 18)
                MarkdownMediaContent(source: sentence) { segment in InlineText(segment, size: 13).equatable() }
            }
        }
        mount("D MarkdownBlockView list 8") {
            MarkdownBlockView(block: .list(list), fontSize: 14, muted: false)
        }
        mount("D2 MarkdownView checklist 8") { MarkdownView(checklist.joined(separator: "\n")) }
        mount("E Text code monospaced") { Text(verbatim: code).font(.system(size: 12.5, design: .monospaced)) }
        mount("F E + textSelection") {
            Text(verbatim: code).font(.system(size: 12.5, design: .monospaced)).textSelection(.enabled)
        }
        mount("G F + fixedSize + frame") {
            Text(verbatim: code).font(.system(size: 12.5, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }
        mount("H horizontal ScrollView + fixedSize Text") {
            ScrollView(.horizontal, showsIndicators: false) { Text(verbatim: code).font(.system(size: 12.5, design: .monospaced)).fixedSize() }
        }
        mount("I CodeBlockView 40 lines") { CodeBlockView(language: "swift", code: code) }
    }

    @Test(.enabled(if: Self.enabled)) @MainActor
    func textKitCreation() {
        VeilScrollbars.install()
        _ = NSApplication.shared
        let value = InlineText.attributed(sentence, size: 14)
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        container.lineFragmentPadding = 0
        let view = MarkdownTextView(frame: .zero, textContainer: container)
        func toNSAttributedString(_ value: AttributedString) -> NSAttributedString {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 5
            let result = NSMutableAttributedString()
            for run in value.runs {
                var attributes: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraph, .foregroundColor: NSColor.black]
                attributes[.font] = NSFont.systemFont(ofSize: 14)
                if (run.inlinePresentationIntent ?? []).contains(.code) {
                    attributes[.font] = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
                    attributes[.backgroundColor] = NSColor.lightGray
                }
                result.append(NSAttributedString(string: String(value[run.range].characters), attributes: attributes))
            }
            return result
        }
        sample("NSTextView() init") { _ = NSTextView() }
        sample("MarkdownTextView() init") { _ = MarkdownTextView() }
        sample("TextKit1 stack + view init") {
            let storage = NSTextStorage()
            let manager = NSLayoutManager()
            let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
            manager.addTextContainer(container)
            storage.addLayoutManager(manager)
            container.lineFragmentPadding = 0
            _ = MarkdownTextView(frame: .zero, textContainer: container)
        }
        sample("reuse: set text + layout") {
            storage.setAttributedString(toNSAttributedString(value))
            manager.ensureLayout(for: container)
            _ = manager.usedRect(for: container)
        }
        sample("reuse: same text again (noop)") {
            storage.setAttributedString(toNSAttributedString(value))
            manager.ensureLayout(for: container)
            _ = manager.usedRect(for: container)
        }
        sample("InlineText.attributed (cached)") { _ = InlineText.attributed(sentence, size: 14) }
        sample("toNSAttributedString conversion") { _ = toNSAttributedString(value) }
        _ = view
    }
}
