import SwiftUI
import Testing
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
}
