import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct StreamingMarkdownTests {
    init() {
        VeilScrollbars.install()
        _ = NSApplication.shared
    }

    private func textView(in node: NSView) -> MarkdownTextView? {
        if let text = node as? MarkdownTextView { return text }
        for child in node.subviews {
            if let text = textView(in: child) { return text }
        }
        return nil
    }

    private func settle(_ ready: () -> Bool, at location: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ready(), sourceLocation: location)
    }

    @Test func liveTextStaysMountedAcrossBothRenderingThresholdsAndCompletion() async throws {
        func reply(_ source: String, finished: Bool = false) -> some View {
            let item = VPItem.with {
                $0.id = "answer"
                $0.turnID = "turn"
                $0.kind = .assistantMessage
                $0.status = finished ? .completed : .inProgress
                $0.text = source
            }
            return AssistantMessageView(item, onFork: finished ? {} : nil, onQuote: {})
                .frame(width: 620).fixedSize(horizontal: false, vertical: true)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 780),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let sentence = "这里是一段正在生成的回答。"
        var source = String(repeating: sentence, count: 26)
        let host = NSHostingView(rootView: reply(source))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await settle { textView(in: host)?.string == source }
        let original = try #require(textView(in: host))
        let width = original.frame.width
        for count in [27, 52, 53, 60] {
            let previous = source
            source = String(repeating: sentence, count: count)
            host.rootView = reply(source)
            host.layoutSubtreeIfNeeded()
            #expect(textView(in: host) === original)
            #expect(original.string.hasPrefix(previous))
            try await settle { original.string == source }
        }
        host.rootView = reply(source, finished: true)
        host.layoutSubtreeIfNeeded()
        #expect(textView(in: host) === original)
        #expect(original.frame.width == width)
        #expect(original.string == source)
    }

    @Test func mixedPreviewsKeepTheNextRowCloseToTheEndOfTheReply() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 144, pixelsHigh: 144,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(image.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("icon.png"))
        var rect = CGRect(x: 0, y: 0, width: 600, height: 750)
        let pdf = try #require(CGContext(dir.appendingPathComponent("guide.pdf") as CFURL, mediaBox: &rect, nil))
        for _ in 0..<2 { pdf.beginPDFPage(nil); pdf.endPDFPage() }
        pdf.closePDF()

        let item = VPItem.with {
            $0.id = "answer"
            $0.turnID = "turn"
            $0.kind = .assistantMessage
            $0.status = .completed
            $0.text = "Start\n\n![Icon](icon.png)\n\n- Read [Guide](guide.pdf)\n\nEnd"
        }
        let host = NSHostingView(rootView: ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                AssistantMessageView(item, meta: AssistantMessageMeta(modelLabel: "Test"), onFork: {}, onQuote: {})
                MarkdownView("Next")
            }.frame(width: 760).environment(\.veilMarkdownMedia, .init(workspaceRoot: dir.path))
        })
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 760, height: 950),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        func frame(_ text: String, in view: NSView) -> CGRect? {
            if let label = view as? MarkdownTextView, label.string == text { return label.convert(label.bounds, to: host) }
            for child in view.subviews {
                if let found = frame(text, in: child) { return found }
            }
            return nil
        }
        try await settle {
            host.layoutSubtreeIfNeeded()
            return (frame("Next", in: host)?.minY ?? 0) > 800
        }
        let end = try #require(frame("End", in: host))
        let next = try #require(frame("Next", in: host))
        // Allow the hidden action bar and normal row spacing.
        #expect((0...50).contains(next.minY - end.maxY))
    }

    @Test func appendPreservesSelectionAndRestyledPrefixIsReplaced() {
        let text = MarkdownTextView()
        text.isEditable = false
        text.applyRenderedText(NSAttributedString(string: "原文 📝"))
        text.setSelectedRange(NSRange(location: 0, length: 2))
        text.applyRenderedText(NSAttributedString(string: "原文 📝 continued"))
        #expect(text.selectedRange() == NSRange(location: 0, length: 2))
        #expect(text.string == "原文 📝 continued")
        let styled = NSAttributedString(string: "原文 📝 continued!", attributes: [.foregroundColor: NSColor.red])
        text.applyRenderedText(styled)
        #expect(text.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .red)
        text.applyRenderedText(NSAttributedString(string: "修订"))
        #expect(text.string == "修订")
    }

    @Test func incrementalRenderingMatchesFreshTextAcrossStyleAndParagraphChanges() throws {
        let view = MarkdownTextView()
        view.isEditable = false
        let storage = try #require(view.textStorage)
        func render(_ value: AttributedString, size: CGFloat = 14, muted: Bool = false, query: String = "") {
            let markdown = SelectableMarkdown(value: value, size: size, weight: .regular, muted: muted)
            markdown.updateText(view, query: query)
            let fresh = MarkdownTextView()
            fresh.isEditable = false
            markdown.updateText(fresh, query: query)
            #expect(storage.isEqual(to: fresh.textStorage!))
        }
        var text = InlineText.attributed("开头 **bold** 和 `code` 📝", size: 14)
        render(text)
        view.setSelectedRange(NSRange(location: 0, length: 2))
        text.append(AttributedString(" 继续"))
        render(text)
        #expect(view.selectedRange() == NSRange(location: 0, length: 2))
        text.append(AttributedString("\n"))
        render(text)
        text.append(AttributedString("\n下一段"))
        render(text)
        render(text, size: 16, muted: true)
        render(text, query: "段落")
        text.append(AttributedString("落"))
        render(text, query: "段落")
        render(text)
        text.inlinePresentationIntent = .stronglyEmphasized
        text.append(AttributedString("!"))
        render(text)
        render(AttributedString("更正"))
        render(AttributedString())
    }

    @Test func newestRevisionWinsDuringBurstsReplacementsAndCancellation() async throws {
        let buffer = MarkdownRenderBuffer<String>()
        let render: @Sendable (String) async -> String = { text in
            try? await Task.sleep(for: .milliseconds(15))
            return text
        }
        buffer.update("start", ready: "start", render: render)
        for i in 1...100 {
            buffer.update("start-\(i)", ready: nil, render: render)
        }
        #expect(buffer.display(for: "start-100") == "start")
        try await settle { buffer.display(for: "start-100") == "start-100" }
        buffer.update("start-100 and more", ready: nil, render: render)
        await Task.yield()
        buffer.update("replacement", ready: nil, render: render)
        #expect(buffer.display(for: "replacement") == nil)
        try await settle { buffer.display(for: "replacement") == "replacement" }
        buffer.update("replacement pending", ready: nil, render: render)
        await Task.yield()
        buffer.update("short", ready: "short", render: render)
        try await Task.sleep(for: .milliseconds(30))
        #expect(buffer.display(for: "short") == "short")
    }
}
