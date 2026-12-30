import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@MainActor
@Suite struct SelectableMarkdownTests {
    private func findTextView(in node: NSView) -> MarkdownTextView? {
        if let view = node as? MarkdownTextView { return view }
        for child in node.subviews {
            if let view = findTextView(in: child) { return view }
        }
        return nil
    }

    // NSHostingView probes the minimum width between normal placement passes.
    private struct MinimumWidthProbe: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let child = subviews[0]
            let normal = child.sizeThatFits(.init(width: 480, height: nil))
            let minimum = child.sizeThatFits(.init(width: 0, height: nil))
            return CGSize(width: normal.width, height: minimum.height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, proposal: .init(width: 480, height: nil))
        }
    }

    @Test func minimumWidthProbeDoesNotReflowTheReply() {
        _ = NSApplication.shared
        let text = AttributedString(String(repeating: "A long message 这里有一些内容。", count: 40))
        let host = NSHostingView(rootView: MinimumWidthProbe {
            SelectableMarkdown(value: text, size: 14, weight: .regular, muted: false)
        })
        #expect(host.fittingSize == CGSize(width: 480, height: 0))
    }

    @Test func returningToCachedWidthsKeepsEveryLineVisible() throws {
        _ = NSApplication.shared
        let source = String(repeating: "A long message 这里有一些内容。", count: 18)
        func reply(_ width: CGFloat, _ text: String) -> some View {
            SelectableMarkdown(value: AttributedString(text), size: 14, weight: .regular, muted: false)
                .frame(width: width).fixedSize()
        }
        let host = NSHostingView(rootView: reply(480, source))
        let window = NSWindow(contentRect: CGRect(x: -5000, y: 0, width: 540, height: 920),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let view = try #require(findTextView(in: host))
        let layout = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        let initialHeight = view.frame.height
        for (width, text) in [(CGFloat(240), source), (480, source), (240, source), (480, source + source)] {
            host.rootView = reply(width, text)
            host.layoutSubtreeIfNeeded()
            layout.ensureLayout(for: container)
            #expect(findTextView(in: host) === view)
            #expect(view.string == text)
            #expect(container.containerSize.width == width)
            #expect(view.frame.height == ceil(layout.usedRect(for: container).height))
            if width == 480 && text == source { #expect(view.frame.height == initialHeight) }
            else { #expect(view.frame.height > initialHeight) }
        }
    }

    @Test func finishingAShortReplyKeepsTheReaderSelection() throws {
        _ = NSApplication.shared
        let positions = TimelineRowPositions()
        let measurements = TimelineHistoryMeasurements()
        func conversation(_ status: VPItemStatus) -> some View {
            let items = (0..<24).map { i in
                VPItem.with {
                    $0.id = "row-\(i)"
                    $0.turnID = "turn-\(i / 2)"
                    $0.ordinal = UInt64(i + 1)
                    $0.kind = i.isMultiple(of: 2) ? .userMessage : .assistantMessage
                    $0.status = i == 23 ? status : .completed
                    $0.text = "Message \(i)"
                }
            }
            return ScrollView {
                TimelineRowStack(TimelinePresentation(items), expandedTurns: [], spacing: 0, measurements: measurements) { row in
                    if row.id == "row-23", case .assistant(let item) = row.value {
                        SelectableMarkdown(value: AttributedString(item.text), size: 14, weight: .regular, muted: false)
                            .trackTimelineRow(row, in: positions)
                    } else {
                        Color.clear.frame(height: 8)
                    }
                }.trackTimelineDocument(positions)
            }
        }
        let host = NSHostingView(rootView: conversation(.inProgress))
        let window = NSWindow(contentRect: CGRect(x: -5000, y: 0, width: 540, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let text = try #require(findTextView(in: host))
        let selection = NSRange(location: 1, length: 4)
        window.makeFirstResponder(text)
        text.setSelectedRange(selection)
        host.rootView = conversation(.completed)
        host.layoutSubtreeIfNeeded()
        #expect(findTextView(in: host) === text)
        #expect(window.firstResponder === text)
        #expect(text.selectedRange() == selection)
    }

    @Test func copyPlainReplyAndWebLink() throws {
        _ = NSApplication.shared
        let url = "https://example.org/help?id=1#steps"
        let source = "⚠ Service unavailable. Please try again.\n\nHelp: " + url
        let host = NSHostingView(rootView: MarkdownView(source).frame(width: 280))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 280, height: 160),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let view = try #require(findTextView(in: host))
        #expect(view.isSelectable && !view.isEditable)
        #expect(view.string == source)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let text = view.string as NSString
        for part in ["Service unavailable", "try again.\n\nHelp: " + url, url] {
            let range = text.range(of: part)
            try #require(range.location != NSNotFound)
            view.setSelectedRange(range)
            #expect(view.writeSelection(to: board, types: view.writablePasteboardTypes))
            #expect(board.string(forType: .string) == part)
        }
    }

    @Test func optionClickCopiesDestinationWithoutOpening() throws {
        _ = NSApplication.shared
        let url = "https://example.org/path?q=1#help"
        var opened: [URL] = []
        let host = NSHostingView(rootView: MarkdownView("[Help](\(url))")
            .environment(\.veilOpenWebURL, MarkdownWebLinkAction { opened.append($0); return true })
            .frame(width: 200, height: 100, alignment: .topLeading))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let view = try #require(findTextView(in: host))
        #expect(view.string == "Help")
        let target = try #require(view.textStorage?.attribute(.link, at: 0, effectiveRange: nil) as? URL)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        view.activateLink(target, modifiers: .option, pasteboard: board)
        #expect(board.string(forType: .string) == url)
        #expect(opened.isEmpty)
        board.clearContents()
        view.activateLink(target, modifiers: [], pasteboard: board)
        #expect(opened == [target])
        #expect(board.string(forType: .string) == nil)
        let path = "/tmp/My Files/test.swift"
        let file = try #require(MarkdownFileLinks.url(for: .init(path: path, line: 10)))
        view.activateLink(file, modifiers: .option, pasteboard: board)
        #expect(board.string(forType: .string) == path)
        #expect(opened == [target])
    }

    @Test func shortBubbleKeepsItsNaturalWidth() throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: MarkdownView("你好")
            .environment(\.veilBubbleMarkdown, true)
            .frame(width: 400, alignment: .trailing))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let view = try #require(findTextView(in: host))
        #expect(view.frame.width > 0 && view.frame.width < 100)
    }

    @Test func copyInlineCommand() throws {
        _ = NSApplication.shared
        let source = "✅ 可以运行 `brew uninstall opencode` 完成，或用 `other`。"
        let host = NSHostingView(rootView: InlineText(source, size: 14).frame(width: 200))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 120),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let view = try #require(findTextView(in: host))
        #expect(view.isSelectable && !view.isEditable)
        #expect(view.frame.height > 30)
        let text = view.string as NSString
        let command = text.range(of: "brew uninstall opencode")
        let word = text.range(of: "uninstall")
        let selection = view.selectionRange(forProposedRange: NSRange(location: word.location, length: 0),
                                            granularity: .selectByWord)
        #expect(selection == command)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for range in [selection, word, text.range(of: "运行 brew")] {
            view.setSelectedRange(view.selectionRange(forProposedRange: range, granularity: .selectByCharacter))
            #expect(view.selectedRange() == range)
            #expect(view.writeSelection(to: board, types: view.writablePasteboardTypes))
            #expect(board.string(forType: .string) == text.substring(with: range))
        }
    }
}

@MainActor extension SelectableMarkdownTests {
    @Test func fileBadgeIsLinkedAndCopiesCleanly() throws {
        _ = NSApplication.shared
        let value = InlineText.attributed("See [AuthActivity.kt](app/src/AuthActivity.kt)", size: 14, enableFileLinks: true)
        let text = SelectableMarkdown(value: value, size: 14, weight: .regular, muted: false).attributedText()
        let icon = 4
        #expect(text.attribute(.attachment, at: icon, effectiveRange: nil) != nil)
        let view = MarkdownTextView()
        view.textStorage?.setAttributedString(text)
        var opened: [MarkdownFileReference] = []
        view.openLink = { url in
            if let ref = MarkdownFileLinks.parseURL(url) { opened.append(ref) }
        }
        for position in [icon, icon + 1] {
            let url = try #require(text.attribute(.link, at: position, effectiveRange: nil) as? URL)
            view.clicked(onLink: url, at: position)
        }
        #expect(opened == Array(repeating: MarkdownFileReference(path: "app/src/AuthActivity.kt"), count: 2))
        view.selectAll(nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(view.writeSelection(to: board, types: view.writablePasteboardTypes))
        #expect(board.string(forType: .string) == "See AuthActivity.kt")
    }

    @Test func textViewUsesTextKit1DirectlyAndCachesFileBadgeImages() throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: MarkdownView("Compare `Sources/Alpha.swift` and `Sources/Beta.swift`.")
            .environment(\.veilOpenFileLink, MarkdownFileLinkAction { _ in })
            .frame(width: 480))
        let window = NSWindow(contentRect: CGRect(x: -5000, y: 0, width: 480, height: 120),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let view = try #require(findTextView(in: host))
        #expect(view.textLayoutManager == nil)
        #expect(view.layoutManager != nil)
        #expect(!view.isContinuousSpellCheckingEnabled)
        #expect(!view.isAutomaticLinkDetectionEnabled)
        #expect(!view.allowsUndo)

        let storage = try #require(view.textStorage)
        var badgeImages: [NSImage] = []
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if let attachment = value as? NSTextAttachment, let image = attachment.image {
                badgeImages.append(image)
            }
        }
        #expect(badgeImages.count == 2)
        #expect(badgeImages[0] === badgeImages[1])
    }

    @Test func findRestoresInlineBackgroundsAcrossUnicodeAndLinkRuns() throws {
        let view = MarkdownTextView()
        let rich = InlineText.attributed("💬 检查 **Hello** `HELLO` [hello](https://example.org) 👩🏽‍💻 café", size: 14)
        let markdown = SelectableMarkdown(value: rich, size: 14, weight: .regular, muted: false)
        markdown.updateText(view, query: "")
        let storage = try #require(view.textStorage)
        view.frame = CGRect(x: 0, y: 0, width: 640, height: 100)
        if let container = view.textContainer { view.layoutManager?.ensureLayout(for: container) }
        let original = NSAttributedString(attributedString: storage)
        let code = (view.string as NSString).range(of: "HELLO")
        let name = (view.string as NSString).range(of: "hello")
        #expect(storage.attribute(.backgroundColor, at: code.location, effectiveRange: nil) != nil)
        view.setSelectedRange(name)
        markdown.updateText(view, query: " hello ")
        for word in ["Hello", "HELLO", "hello"] {
            let index = (view.string as NSString).range(of: word).location
            let color = storage.attribute(.backgroundColor, at: index, effectiveRange: nil) as? NSColor
            #expect(color == NSColor.systemOrange.withAlphaComponent(0.55))
        }
        markdown.updateText(view, query: "CAFE\u{301}")
        let accent = (view.string as NSString).range(of: "café")
        #expect(storage.attribute(.backgroundColor, at: accent.location, effectiveRange: nil) != nil)
        #expect(storage.attribute(.backgroundColor, at: name.location, effectiveRange: nil) == nil)
        markdown.updateText(view, query: "missing")
        #expect(storage.isEqual(to: original))
        #expect(view.selectedRange() == name)
        markdown.updateText(view, query: "Hello HELLO")
        let combined = try #require(view.firstHighlight(for: "Hello HELLO"))
        markdown.updateText(view, query: "HELLO")
        let single = try #require(view.firstHighlight(for: "HELLO"))
        #expect(combined.width > single.width * 1.5)
        markdown.updateText(view, query: "")
        #expect(view.firstHighlight(for: "") == nil)
        #expect(storage.isEqual(to: original))
        #expect(view.selectedRange() == name)
    }

    @Test func streamingCanCompleteAndThenRemoveAMatchAcrossAnAppendBoundary() throws {
        let view = MarkdownTextView()
        func update(_ text: String) {
            SelectableMarkdown(code: text, highlighted: nil, wrap: false).updateText(view, query: "🙂next")
        }
        update("let a = 🙂ne")
        let storage = try #require(view.textStorage)
        #expect(storage.attribute(.backgroundColor, at: 8, effectiveRange: nil) == nil)
        update("let a = 🙂next")
        #expect(storage.attribute(.backgroundColor, at: 8, effectiveRange: nil) != nil)
        update("let a = 🙂")
        #expect(storage.attribute(.backgroundColor, at: 8, effectiveRange: nil) == nil)
        #expect(view.string == "let a = 🙂")
    }

    @Test func streamingHighlightsAgreeWithAFreshScanAcrossLinesAndGraphemeChanges() throws {
        let parts = ["let title = ", "tit", "le\n", "ca", "fe", "\u{301}", " TITLE", "\r", "\n", "🧑", "🏽", "\u{200d}", "💻",
                     " title", "\n", "TITLE", " aaa", "a", "A", "a", "\n", "Café"]
        for needle in ["tiTle", "e", "cafe\u{301}", "🧑🏽‍💻", "title\ntitle", "aa", "absent"] {
            let view = MarkdownTextView()
            var text = ""
            for (i, part) in parts.enumerated() {
                text += part
                let block = SelectableMarkdown(code: text, highlighted: nil, wrap: false)
                block.updateText(view, query: needle)
                if i == 0 { view.setSelectedRange(NSRange(location: 0, length: 3)) }
                let fresh = MarkdownTextView()
                block.updateText(fresh, query: needle)
                let expected = try #require(fresh.textStorage)
                #expect(view.textStorage?.isEqual(to: expected) == true, "query \(needle), part \(i)")
                #expect(view.selectedRange() == NSRange(location: 0, length: 3))
            }
            let block = SelectableMarkdown(code: text, highlighted: nil, wrap: false)
            block.updateText(view, query: "")
            #expect(view.textStorage?.isEqual(to: block.attributedText()) == true)
        }
    }

    @Test func appendingStyledRunsAndChangingTheQueryRestoresAllPriorAttributes() throws {
        let view = MarkdownTextView()
        let prefix = "**Swift** and `Swift` [Swift](https://swift.org) text"
        for (suffix, query) in [("", "swift"), (" Sw", "swift"), (" Swift", "swift"), (" Swift code", "code"),
                                (" Swift code and `code`", ""), (" Swift code and `code`.", "swift")] {
            let rich = InlineText.attributed(prefix + suffix, size: 14)
            let markdown = SelectableMarkdown(value: rich, size: 14, weight: .regular, muted: false)
            markdown.updateText(view, query: query)
            let fresh = MarkdownTextView()
            markdown.updateText(fresh, query: query)
            let expected = try #require(fresh.textStorage)
            #expect(view.textStorage?.isEqual(to: expected) == true)
        }
    }

    @Test func reuseClearsTextLinksSelectionAndFormattingAcrossRows() throws {
        _ = NSApplication.shared
        MarkdownTextPool.clear()
        defer { MarkdownTextPool.clear() }
        let view = MarkdownTextView()
        let source = InlineText.attributed("**old** [link](https://github.com/example/repo)", size: 14)
        let previous = SelectableMarkdown(value: source, size: 14, weight: .semibold, muted: true)
        previous.updateText(view, query: "old")
        let original = view.string
        #expect(original.contains("link"))
        view.openLink = { _ in Issue.record("Link handler outlived its row") }
        view.setSelectedRange(NSRange(location: 2, length: 0))
        let host = SelectableMarkdown.TextHost(view)
        SelectableMarkdown.dismantleNSView(host, coordinator: ())
        #expect(view.superview == nil)
        #expect(view.string.isEmpty)
        #expect(view.selectedRange() == NSRange(location: 0, length: 0))
        #expect(view.openLink == nil)
        #expect(!view.tracksGitHub)
        #expect(MarkdownTextPool.acquire(tracksWidth: false) == nil)
        let reused = try #require(MarkdownTextPool.acquire(tracksWidth: true))
        #expect(reused === view)
        // An identical source must still populate the emptied text storage.
        previous.updateText(reused, query: "old")
        #expect(reused.string == original)
        let next = SelectableMarkdown(value: AttributedString("新的内容"), size: 16, weight: .regular, muted: false)
        next.updateText(reused, query: "")
        #expect(reused.textStorage?.isEqual(to: next.attributedText()) == true)
    }

    @Test func selectionOversizeAndWrappingKeepTextViewsSeparate() throws {
        _ = NSApplication.shared
        MarkdownTextPool.clear()
        defer { MarkdownTextPool.clear() }
        let selected = MarkdownTextView()
        selected.string = "copy"
        selected.setSelectedRange(NSRange(location: 0, length: 3))
        MarkdownTextPool.release(selected)
        #expect(selected.string == "copy")
        #expect(MarkdownTextPool.acquire(tracksWidth: true) == nil)
        let large = MarkdownTextView()
        large.string = String(repeating: "x", count: 8200)
        MarkdownTextPool.release(large)
        #expect(MarkdownTextPool.acquire(tracksWidth: true) == nil)
        let code = MarkdownTextView(tracksWidth: false)
        MarkdownTextPool.release(code)
        #expect(MarkdownTextPool.acquire(tracksWidth: true) == nil)
        #expect(MarkdownTextPool.acquire(tracksWidth: false) === code)
        MarkdownTextPool.release(code)
        MarkdownTextPool.clear()
        #expect(MarkdownTextPool.acquire(tracksWidth: false) == nil)
    }
}
