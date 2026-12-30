import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct StreamingMarkdownTests {
    init() {
        VeilScrollbars.install()
        _ = NSApplication.shared
    }

    @Test func incrementalCacheBoundsRetainedBytesAndReparsesUnicodeEdits() {
        let cache = MarkdownRenderingCache(streamCostLimit: 3000)
        for index in 0..<8 {
            var source = "# Heading \(index)\n\n" + String(repeating: "界", count: 240) + "\n\nLast"
            for change in ["", " bit", "\n\nNext", "\n\n# More", "\n\nText"] {
                source += change
                #expect(cache.blocks(for: source) == MarkdownParser.parseTopLevel(source).blocks)
                #expect(cache.streamCost <= 3000)
            }
            #expect(cache.streamCost > 0)
            let modified = source.replacingOccurrences(of: "More", with: "Other")
            #expect(cache.blocks(for: modified) == MarkdownParser.parseTopLevel(modified).blocks)
        }
        cache.clear()
        #expect(cache.streamCost == 0)
        let oversized = "# A\n\n# B\n\n" + String(repeating: "a", count: 3500)
        #expect(cache.blocks(for: oversized) == MarkdownParser.parseTopLevel(oversized).blocks)
        #expect(cache.streamCost == 0)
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

    @Test func shortProseAndListShareSelectionAndKeepBlockSpacing() throws {
        func host(_ source: String) -> NSHostingView<some View> {
            NSHostingView(rootView: MarkdownView(source).frame(width: 480).fixedSize())
        }
        let intro = "First\n\nNext"
        let list = "- One\n- Two"
        let end = "Last"
        let source = [intro, list, end].joined(separator: "\n\n")
        let combined = host(source)
        let expectedHeight = [intro, list, end].reduce(CGFloat(20)) { $0 + host($1).fittingSize.height }
        #expect(abs(combined.fittingSize.height - expectedHeight) <= 1)
        combined.layoutSubtreeIfNeeded()
        let view = try #require(textView(in: combined))
        view.selectAll(nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(view.writeSelection(to: board, types: [.string]))
        #expect(board.string(forType: .string) == "First\n\nNext\n\nOne\nTwo\n\nLast")
    }

    @Test(arguments: ["# Heading", "## Heading", "### Heading", "- One\n- **Two**", "1. One\n2. Two"])
    func standaloneTextRunsKeepBlockHeight(_ source: String) throws {
        let block = try #require(MarkdownParser.blocks(source).first)
        let reference = MarkdownBlockView(block: block, fontSize: 14, muted: false)
        let expected = NSHostingView(rootView: reference.frame(width: 480).fixedSize()).fittingSize.height
        let height = NSHostingView(rootView: MarkdownView(source).frame(width: 480).fixedSize()).fittingSize.height
        #expect(abs(height - expected) <= 1, "Expected \(expected) pt, got \(height) pt")
    }

    @Test(arguments: ["Select **this** phrase.", "## Select **this** heading", "- Select **this** item\n- Next item"])
    func selectionSurvivesNewParagraphsListsAndLargerTextRuns(_ prefix: String) throws {
        let window = NSWindow(contentRect: CGRect(x: -5000, y: 0, width: 600, height: 540),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        var source = prefix
        let host = NSHostingView(rootView: MarkdownView(source))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let original = try #require(textView(in: host))
        let range = (original.string as NSString).range(of: "this")
        try #require(range.location != NSNotFound)
        try #require(window.makeFirstResponder(original))
        original.setSelectedRange(range)
        for block in ["A second paragraph.", String(repeating: "补充内容", count: 200),
                      String(repeating: "后续说明", count: 200), "- First\n- Second", "Last"] {
            source += "\n\n" + block
            host.rootView = MarkdownView(source)
            host.layoutSubtreeIfNeeded()
            #expect(textView(in: host) === original)
            #expect(window.firstResponder === original)
            #expect(original.selectedRange() == range)
            #expect((original.string as NSString).substring(with: range) == "this")
        }
        #expect(original.string.hasSuffix("Last"))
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

    @Test(arguments: [false, true])
    func longReplyMountsVisibleTextAndCanScrollBothWays(list: Bool) async throws {
        let source = (0..<400).map { index in
            let detail = String(repeating: "内容会自动换行。", count: 1 + index % 12)
            return (list ? "- " : "") + "Part \(index) " + detail
        }.joined(separator: list ? "\n" : "\n\n")
        func reply(_ text: String, following: Bool = false) -> some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    AssistantMessageView(.with {
                        $0.kind = .assistantMessage
                        $0.turnID = "test"
                        $0.status = .inProgress
                        $0.text = text
                    })
                    Color.clear.frame(height: 80)
                }.frame(width: 540)
            }.defaultScrollAnchor(following ? .bottom : nil)
        }
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 560, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: reply(source, following: true))
        window.contentView = host
        window.orderBack(nil)
        func descendants<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
            if let match = view as? T { return [match] }
            return view.subviews.flatMap { descendants($0, of: type) }
        }
        func visible(_ part: String) -> Bool {
            host.layoutSubtreeIfNeeded()
            let views = descendants(host, of: MarkdownTextView.self)
            return views.contains(where: { text in
                let start = (text.string as NSString).range(of: part).location
                guard start != NSNotFound, let layout = text.layoutManager else { return false }
                // List items share a text view, so measure this item's own line.
                let glyph = layout.glyphIndexForCharacter(at: start)
                let line = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
                return text.convert(line, to: host).intersects(host.bounds)
            })
        }
        try await settle { visible("Part 399 ") }
        #expect(descendants(host, of: MarkdownTextView.self).count < 100)
        let scroll = try #require(descendants(host, of: NSScrollView.self).first)
        let document = try #require(scroll.documentView)
        // ConversationViewport pauses bottom following during user scrolling.
        host.rootView = reply(source)
        host.layoutSubtreeIfNeeded()
        document.scroll(.zero)
        try await settle { visible("Part 0 ") }
        let first = try #require(descendants(host, of: MarkdownTextView.self).first { $0.string.contains("Part 0 ") })
        first.setSelectedRange(NSRange(location: 0, length: 4))
        host.rootView = reply(source + " updated")
        try await Task.sleep(for: .milliseconds(100))
        #expect(visible("Part 0 "))
        #expect(first.window === window && first.selectedRange().length == 4)
        host.rootView = reply(source + " updated", following: true)
        host.layoutSubtreeIfNeeded()
        document.scroll(NSPoint(x: 0, y: document.frame.height))
        try await settle {
            visible("Part 399 ") && descendants(host, of: MarkdownTextView.self).contains { $0.string.hasSuffix(" updated") }
        }
    }

    @Test func codeHeaderKeepsOneLineInNarrowMessages() {
        func height(_ language: String?, width: CGFloat) -> CGFloat {
            let block = CodeBlockView(language: language, code: "let scene = 1")
                .frame(width: width, alignment: .leading)
                .fixedSize()
            return NSHostingView(rootView: block).fittingSize.height
        }
        let reference = height("swift", width: 500)
        let languages = [nil, "swift", String(repeating: "长标签", count: 50), String(repeating: "language", count: 55)]
        for width: CGFloat in [120, 180, 280, 500] {
            for language in languages {
                #expect(abs(height(language, width: width) - reference) <= 1)
            }
        }
    }

    // The shorter stream crosses 4 KiB while the reader has text selected.
    @Test(arguments: [227, 2400])
    func streamingCodeKeepsItsSelectionAndMeasuresOnlyActualLines(lines: Int) async throws {
        let code = String(repeating: "let sample = 123\n\n", count: lines)
        func block(_ source: String) -> some View {
            ScrollView { CodeBlockView(language: "swift", code: source).frame(width: 480) }
        }
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 520, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: block(code))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let view = try #require(textView(in: host))
        #expect(view.frame.width < 200 && view.frame.height > CGFloat(lines * 25))
        view.setSelectedRange(NSRange(location: 4, length: 6))
        let next = code + String(repeating: "x", count: 100) + "\u{202E}"
        host.rootView = block(next)
        try await settle {
            host.layoutSubtreeIfNeeded()
            return view.string.hasSuffix("<RLO>")
        }
        #expect(view.selectedRange() == NSRange(location: 4, length: 6))
        #expect((700...1000).contains(view.frame.width))
        host.rootView = block(code)
        try await settle { host.layoutSubtreeIfNeeded(); return view.string == code }
        #expect(view.frame.width < 200)
    }

    @Test func findRevealsTheSelectedRowsGlyphsAcrossBothScrollAxes() throws {
        let positions = TimelineRowPositions()
        let code = String(repeating: "下一行\n", count: 72) + String(repeating: "word ", count: 48) + "🔍 Needle"
        let outer = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 280))
        let host = NSHostingView(rootView: VStack {
            SelectableMarkdown(code: "needle", highlighted: nil, wrap: false)
                .trackTimelineRow("other", in: positions)
            SelectableMarkdown(code: code, highlighted: nil, wrap: false)
                .fixedSize(horizontal: false, vertical: true)
                .trackTimelineRow("target", in: positions)
            Color.clear.frame(height: 360)
        }
        .frame(width: 288)
        .environment(\.timelineFindQuery, "needle"))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        outer.documentView = host
        let window = NSWindow(contentRect: outer.frame, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = outer
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        func target(in node: NSView) -> MarkdownTextView? {
            if let text = node as? MarkdownTextView, text.string == code { return text }
            return node.subviews.lazy.compactMap { target(in: $0) }.first
        }
        let text = try #require(target(in: host))
        let inner = try #require(text.enclosingScrollView)
        try #require(inner !== outer)
        let selection = NSRange(location: 0, length: 2)
        text.setSelectedRange(selection)
        let before = outer.contentView.bounds
        #expect(!outer.revealTimelineHighlight(in: "target", query: "previous", bottomInset: 72))
        #expect(!outer.revealTimelineHighlight(in: "missing", query: "needle", bottomInset: 72))
        #expect(outer.contentView.bounds == before)
        try #require(outer.revealTimelineHighlight(in: "target", query: "needle", bottomInset: 72))
        let range = (code as NSString).range(of: "Needle")
        let manager = try #require(text.layoutManager)
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let container = try #require(text.textContainer)
        let local = manager.boundingRect(forGlyphRange: glyphs, in: container)
        let rect = text.convert(local, to: outer.contentView)
        let bounds = outer.contentView.bounds
        #expect(inner.contentView.bounds.minX > 0)
        #expect(bounds.minY > before.minY)
        #expect(rect.minY > bounds.minY + 48 && rect.maxY < bounds.maxY - 72)
        #expect(rect.minX >= bounds.minX && rect.maxX <= bounds.maxX)
        #expect(outer.revealTimelineHighlight(in: "target", query: "needle", bottomInset: 72))
        #expect(outer.contentView.bounds == bounds)
        #expect(text.selectedRange() == selection)
    }

    @Test func plainFindSkipsMissesAndPreservesTextAcrossAdjacentHits() throws {
        let text = "👨‍💻 AaAA 🔎 a"
        #expect(TimelineHighlight.highlightedText(text, query: "missing") == nil)
        #expect(TimelineHighlight.highlightedText(text, query: " \n") == nil)
        #expect(TimelineHighlight.ranges(in: text, query: "a").count == 5)
        let rendered = try #require(TimelineHighlight.highlightedText(text, query: "a"))
        #expect(String(rendered.characters) == text)
        #expect(rendered.runs.compactMap { run in
            run.backgroundColor == nil ? nil : String(rendered[run.range].characters)
        } == ["AaAA", "a"])
        #expect(rendered == TimelineHighlight.apply(to: AttributedString(text), query: "a"))
    }

    @Test func aHitInsideScrollableOutputIsVisibleInEveryEnclosingViewport() throws {
        final class Document: NSView {
            override var isFlipped: Bool { true }
        }
        let timeline = NSScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 340))
        let history = Document(frame: CGRect(x: 0, y: 0, width: 320, height: 2000))
        timeline.documentView = history
        let details = NSScrollView(frame: CGRect(x: 12, y: 1000, width: 280, height: 160))
        history.addSubview(details)
        let commands = Document(frame: CGRect(x: 0, y: 0, width: 280, height: 1800))
        details.documentView = commands
        let output = NSScrollView(frame: CGRect(x: 8, y: 1400, width: 256, height: 100))
        commands.addSubview(output)
        let code = Document(frame: CGRect(x: 0, y: 0, width: 1900, height: 1200))
        output.documentView = code
        let marker = TimelineFindLocation.Marker(frame: CGRect(x: 1700, y: 1050, width: 12, height: 16))
        marker.location = TimelineFindLocation(rowID: "command", query: "needle")
        code.addSubview(marker)
        let window = NSWindow(contentRect: timeline.frame, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = timeline
        window.orderBack(nil)
        timeline.layoutSubtreeIfNeeded()

        let scrolls = [output, details, timeline]
        try #require(timeline.revealTimelineHighlight(in: "command", query: "needle", bottomInset: 80))
        for scroll in scrolls {
            let clip = scroll.contentView
            #expect(clip.bounds.contains(marker.convert(marker.bounds, to: clip)))
        }
        let first = scrolls.map { $0.contentView.bounds }
        #expect(timeline.revealTimelineHighlight(in: "command", query: "needle", bottomInset: 80))
        #expect(scrolls.map { $0.contentView.bounds } == first)
    }

    @Test func findBarClearsFirstMessageWithoutMovingAReaderFartherDown() async throws {
        weak var scroll: NSScrollView?
        func history(_ open: Bool) -> some View {
            ScrollView {
                VStack(spacing: 0) {
                    MarkdownView("First message")
                    Color.clear.frame(height: 1500)
                }
                .timelineFindPadding(isOpen: open, top: 20) { scroll }
                .veilTimelineScroller { scroll = $0 }
            }
        }
        let host = NSHostingView(rootView: history(false))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 440, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        try await settle { host.layoutSubtreeIfNeeded(); return scroll != nil && self.textView(in: host) != nil }
        let clip = try #require(scroll?.contentView)
        let text = try #require(textView(in: host))
        func top() -> CGFloat { text.convert(text.bounds, to: clip).minY - clip.bounds.minY }
        let height = clip.documentRect.height
        host.rootView = history(true)
        try await settle { host.layoutSubtreeIfNeeded(); return top() >= 60 }
        clip.scroll(to: NSPoint(x: 0, y: 600))
        let before = top()
        host.rootView = history(false)
        try await settle { host.layoutSubtreeIfNeeded(); return clip.documentRect.height == height }
        #expect(abs(top() - before) <= 1)
        host.rootView = history(true)
        try await settle { host.layoutSubtreeIfNeeded(); return clip.documentRect.height > height }
        #expect(abs(top() - before) <= 1)
    }

    @Test func findUsesTheRenderedLineOfAWrappedPromptAndRemovesItOnClose() async throws {
        let positions = TimelineRowPositions()
        let text = String(repeating: "短\n", count: 90) + "🔍 Needle\n" + String(repeating: "短\n", count: 10)
        let item = VPItem.with {
            $0.id = "prompt"
            $0.kind = .userMessage
            $0.turnID = "turn"
            $0.text = text
        }
        func prompt(_ query: String) -> some View {
            ScrollView {
                UserMessageBubble(item).trackTimelineRow(item.id, in: positions, isMessage: true)
            }.environment(\.timelineFindQuery, query)
        }
        let host = NSHostingView(rootView: prompt(""))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 420, height: 280),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        func scrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView($0) }.first
        }
        let scroll = try #require(scrollView(host))
        let initial = scroll.contentView.documentRect.height
        host.rootView = prompt("needle")
        try await settle {
            host.layoutSubtreeIfNeeded()
            return scroll.revealTimelineHighlight(in: item.id, query: "needle", bottomInset: 56)
                && scroll.contentView.bounds.minY > initial * 3
        }
        #expect(scroll.contentView.bounds.midY > scroll.contentView.documentRect.height * 0.8)
        host.rootView = prompt("")
        try await settle {
            host.layoutSubtreeIfNeeded()
            return !scroll.revealTimelineHighlight(in: item.id, query: "needle", bottomInset: 56)
                && scroll.contentView.documentRect.height <= initial + 1
        }
    }

    @Test func nestedMarkdownSearchHonorsCancellationAndUnicodeEquivalence() async throws {
        let segment = MarkdownView.ProseSegment.block(.quote([
            .table(header: ["Place"], rows: [["Paris"], ["Cafe\u{301}"]])
        ]))
        let query = MarkdownFindQuery(text: "CAFÉ")
        let hit = try segment.containsMatch(query)
        #expect(hit)
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try segment.containsMatch(query)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test(arguments: ["list", "longItem", "table", "quote", "code"])
    func findTracksEditsWithinAnExistingLazyBlock(kind: String) async throws {
        let positions = TimelineRowPositions()
        func message(_ target: Int) -> some View {
            let lines = (0..<140).map { offset in
                let text = offset == target ? "Needle" : "Normal"
                switch kind {
                case "list": return "- \(offset) \(text)"
                case "longItem": return "- \(offset) \(text)" + (offset == 1 ? String(repeating: "x", count: 1060) : "")
                case "table": return "| \(offset) | \(text) |"
                case "quote": return "> ### \(offset) \(text)\n>"
                default: return "~~~swift\n// \(offset) \(text)\n~~~\n"
                }
            }
            let header = kind == "table" ? "| A | B |\n| --- | --- |\n" : ""
            return ScrollView {
                MarkdownView(header + lines.joined(separator: "\n"))
                    .trackTimelineRow("reply", in: positions)
            }.environment(\.timelineFindQuery, "needle")
        }
        func targetBlock(in node: NSView) -> TimelineFindLocation.Block? {
            if let marker = node as? TimelineFindLocation.Marker { return marker.location?.block }
            return node.subviews.lazy.compactMap { targetBlock(in: $0) }.first
        }
        let host = NSHostingView(rootView: message(30))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 512, height: 320),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        let chunk = kind == "list" ? MarkdownListText.itemsPerView : kind == "table" ? 24 : 1
        try await settle {
            host.layoutSubtreeIfNeeded()
            return targetBlock(in: host)?.index == 30 / chunk
        }
        let initial = try #require(targetBlock(in: host))
        host.rootView = message(128)
        try await settle {
            host.layoutSubtreeIfNeeded()
            return targetBlock(in: host)?.index == 128 / chunk
        }
        #expect(targetBlock(in: host)?.stack == initial.stack)
    }

    @Test func wideCodeRoutesWheelAndTrackpadMotionByGestureAxis() throws {
        final class ConversationScroll: NSScrollView {
            var events = 0
            override func scrollWheel(with event: NSEvent) { events += 1 }
        }
        let outer = ConversationScroll(frame: NSRect(x: 0, y: 0, width: 240, height: 220))
        let host = NSHostingView(rootView:
            SelectableMarkdown(code: String(repeating: "let value = 1234 ", count: 12), highlighted: nil, wrap: false)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 180, alignment: .leading)
                .frame(width: 240, height: 900)
        )
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 900)
        outer.documentView = host
        let window = NSWindow(contentRect: outer.frame, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = outer
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(textView(in: host)?.enclosingScrollView)
        #expect(scroll !== outer)
        func send(_ x: Int32, _ y: Int32, phase: NSEvent.Phase = [], momentum: CGMomentumScrollPhase = .none) throws {
            let precise = !phase.isEmpty || momentum != .none
            let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line,
                                             wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
            if precise {
                wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
                wheel.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
            }
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        }
        try send(0, -3)
        #expect(outer.events == 1)
        try send(-40, -1, phase: .began)
        try send(-4, -10, phase: .changed)
        try send(0, 0, phase: .ended)
        try send(-3, -9, momentum: .begin)
        try send(0, 0, momentum: .end)
        #expect(scroll.contentView.bounds.minX == 47)
        #expect(outer.events == 1)
        try send(-1, -30, phase: .began)
        try send(-8, -1, phase: .changed)
        try send(0, 0, phase: .ended)
        #expect(outer.events == 4)
        #expect(scroll.contentView.bounds.minX == 47)
        try send(100, 0)
        #expect(scroll.contentView.bounds.minX == 0)
    }

    @Test func shortCodeOnlyCreatesAScrollerOnOverflowAndKeepsTheReadingSelection() throws {
        let code = "let value = 1234  // abcdefghijklmnopqrstuvwxyz"
        func block(width: CGFloat, wrap: Bool = false, suffix: String = "") -> some View {
            SelectableMarkdown(code: code + suffix, highlighted: nil, wrap: wrap)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: width, alignment: .leading)
        }
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 600, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: block(width: 500))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let view = try #require(textView(in: host))
        let width = view.frame.width
        let height = view.frame.height
        #expect(width > 200 && width < 500)
        #expect(view.enclosingScrollView == nil)
        let selection = NSRange(location: 4, length: 5)
        view.setSelectedRange(selection)
        host.rootView = block(width: 160)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(view.enclosingScrollView)
        #expect(textView(in: host) === view && view.selectedRange() == selection)
        #expect(view.frame.width == width && scroll.contentView.bounds.width == 160)
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 74, y: 0))
        host.rootView = block(width: 160, suffix: " repeated")
        host.layoutSubtreeIfNeeded()
        #expect(view.frame.width > width && clip.bounds.minX == 74)
        #expect(view.selectedRange() == selection)
        host.rootView = block(width: 160, wrap: true)
        host.layoutSubtreeIfNeeded()
        #expect(textView(in: host) === view && view.selectedRange() == selection)
        #expect(view.frame.height > height && view.frame.width == 160)
        #expect(clip.bounds.minX == 0)
        host.rootView = block(width: 500)
        host.layoutSubtreeIfNeeded()
        #expect(view.window === window && view.frame.width == width && view.frame.height == height)
        #expect(view.selectedRange() == selection)
    }

    @Test func codePreservesWhitespaceSelectionAndSearchWhenHighlightingArrives() throws {
        let code = "let value = 1\n\nprint(value)"
        let view = MarkdownTextView()
        view.isEditable = false
        SelectableMarkdown(code: code, highlighted: nil, wrap: true).updateText(view, query: "")
        let range = NSRange(location: 4, length: 5)
        view.setSelectedRange(range)
        let highlighted = CodeHighlighter.highlight(code, language: "swift")
        let rich = SelectableMarkdown(code: code, highlighted: highlighted, wrap: true)
        rich.updateText(view, query: "")
        #expect(view.string == code)
        #expect(view.selectedRange() == range)
        let storage = try #require(view.textStorage)
        let keyword = storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let name = storage.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? NSColor
        #expect(keyword != name)
        rich.updateText(view, query: "value")
        #expect(storage.attribute(.backgroundColor, at: 4, effectiveRange: nil) != nil)
        rich.updateText(view, query: "")
        #expect(storage.attribute(.backgroundColor, at: 4, effectiveRange: nil) == nil)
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

@Suite @MainActor struct MarkdownProseSegmentTests {
    private func segments(_ blocks: [MarkdownBlock]) -> [MarkdownView.ProseSegment] {
        MarkdownView.displaySegments(blocks, media: MarkdownMediaContext(workspaceRoot: "/workspace"), document: nil)
    }

    private func isProse(_ segment: MarkdownView.ProseSegment) -> String? {
        if case let .prose(text) = segment { return text }
        return nil
    }

    private func isBlock(_ segment: MarkdownView.ProseSegment) -> MarkdownBlock? {
        if case let .block(block) = segment { return block }
        return nil
    }

    @Test func adjacentParagraphsShareOneTextView() {
        let result = segments([.paragraph("One"), .paragraph("Two"), .paragraph("Three")])
        #expect(result.count == 1)
        #expect(isProse(result[0]) == "One\n\nTwo\n\nThree")
    }

    @Test func listsNeverAbsorbMediaOrLongInlineText() {
        let photo = MarkdownBlock.paragraph("![Preview](preview.png)")
        let long = MarkdownBlock.paragraph(String(repeating: "x", count: 4096))
        let list = MarkdownBlock.list([.init(marker: "-", text: "Example", depth: 0)])
        let withPhoto = MarkdownBlock.list([.init(marker: "-", text: "![Preview](preview.png)", depth: 0)])
        for blocks in [[photo, list, long], [.paragraph("Start"), withPhoto, .paragraph("End")]] {
            #expect(segments(blocks).compactMap { isBlock($0) } == blocks)
        }
    }

    @Test func onlyAdjacentParagraphsMerge() {
        let result = segments([.paragraph("One"), .paragraph("Two"), .rule, .paragraph("Three"), .paragraph("Four")])
        #expect(result.count == 3)
        #expect(isProse(result[0]) == "One\n\nTwo")
        #expect(isBlock(result[1]) == .rule)
        #expect(isProse(result[2]) == "Three\n\nFour")
    }

    @Test func aLoneParagraphKeepsItsMediaHandling() {
        let result = segments([.paragraph("Only"), .code(language: "swift", code: "let a = 1")])
        #expect(result.count == 2)
        #expect(isBlock(result[0]) == .paragraph("Only"))
        #expect(isBlock(result[1]) == .code(language: "swift", code: "let a = 1"))
    }

    @Test func ordinaryLinksShareASelectableRun() throws {
        let result = segments([.paragraph("See [docs](https://example.com)."), .paragraph("Then stop.")])
        try #require(result.count == 1)
        guard case let .mixed(parts) = result[0] else {
            Issue.record("Expected a formatted run")
            return
        }
        #expect(parts.count == 2)
    }

    @Test func mergedRunsRespectTheByteLimit() throws {
        let long = String(repeating: "a", count: 3000)
        let result = segments(Array(repeating: .paragraph(long), count: 3))
        try #require(result.count == 2)
        #expect(isBlock(result[1]) == .paragraph(long))
    }

    @Test func headingsParagraphsAndModerateListsShareSingleRenderedTextView() throws {
        let items = (1...14).map { "- 步骤 \($0)：检查帧耗时与布局稳定性" }.joined(separator: "\n")
        let source = """
        ## 性能优化小结

        已完成首轮验证，详见 [说明文档](https://example.org/perf)。

        \(items)

        ### 后续核对

        继续保持触摸板往返零跳变。
        """
        let host = NSHostingView(rootView: MarkdownView(source).frame(width: 560).fixedSize(horizontal: false, vertical: true))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 580, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()

        func collectTextViews(_ node: NSView) -> [MarkdownTextView] {
            if let text = node as? MarkdownTextView { return [text] }
            return node.subviews.flatMap(collectTextViews)
        }
        let views = collectTextViews(host)
        #expect(views.count == 1)
        let view = try #require(views.first)
        let storage = try #require(view.textStorage)
        let headingFont = try #require(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let bodyIndex = (view.string as NSString).range(of: "已完成首轮验证").location
        try #require(bodyIndex != NSNotFound)
        let bodyFont = try #require(storage.attribute(.font, at: bodyIndex, effectiveRange: nil) as? NSFont)
        #expect(headingFont.pointSize > bodyFont.pointSize)

        view.selectAll(nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(view.writeSelection(to: board, types: [.string]))
        let copied = try #require(board.string(forType: .string))
        #expect(copied.hasPrefix("性能优化小结\n\n已完成首轮验证"))
        #expect(!copied.contains("\u{fffc}"))
        #expect(copied.hasSuffix("继续保持触摸板往返零跳变。"))
    }
}
