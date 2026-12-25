import AppKit
import SwiftUI
import Testing
@testable import VeilUI

@MainActor
@Suite struct MarkdownListTests {
    private let width: CGFloat = 520

    private func host(_ source: String) -> NSHostingView<AnyView> {
        let view = MarkdownView(source).frame(width: width).fixedSize(horizontal: false, vertical: true)
        let host = NSHostingView(rootView: AnyView(view))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: width + 20, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func textViews(in view: NSView) -> [MarkdownTextView] {
        (view as? MarkdownTextView).map { [$0] } ?? view.subviews.flatMap { textViews(in: $0) }
    }

    private func lines(of view: MarkdownTextView) throws -> [CGRect] {
        let layout = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        var lines: [CGRect] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, used, _, _, _ in
            lines.append(used)
        }
        return lines
    }

    private func height(_ items: Int) -> CGFloat {
        host((0..<items).map { "- Item \($0)" }.joined(separator: "\n")).fittingSize.height
    }

    private func list(_ items: String...) -> MarkdownListText {
        MarkdownListText(items: items.map {
            .init(marker: .bullet(inner: false), text: AttributedString($0), depth: 0, size: 14, weight: .regular, muted: false)
        }, spacing: 9)
    }

    private func merged(_ items: [MarkdownListItem], media: MarkdownMediaContext? = nil) -> Bool {
        MarkdownListView.merge(items: items, checklist: false, fontSize: 14, muted: false, fileLinks: false,
                               media: media, document: nil) != nil
    }

    @Test func itemsShareOneTextView() throws {
        let views = textViews(in: host("- First\n- Second\n- Third"))
        #expect(views.count == 1)
        // Each marker is an attachment, which is left out when text is copied.
        #expect(views.first?.string == "\u{fffc}First\n\u{fffc}Second\n\u{fffc}Third")
    }

    @Test func wrappedLinesStartUnderTheItemText() throws {
        let source = "- " + String(repeating: "long item ", count: 40) + "\n- Next"
        let lines = try lines(of: try #require(textViews(in: host(source)).first))
        try #require(lines.count > 2)
        #expect(lines[0].minX == 0)
        for wrapped in lines[1..<(lines.count - 1)] {
            #expect(wrapped.minX == 18)
        }
        // The second item's marker is back at the list's edge.
        #expect(lines[lines.count - 1].minX == 0)
    }

    @Test func nestedItemsIndentTheWholeItem() throws {
        let lines = try lines(of: try #require(textViews(in: host("- Sources\n  - Example.swift")).first))
        try #require(lines.count == 2)
        #expect(lines[0].minX == 0 && lines[1].minX == 18)
    }

    @Test func copyingSkipsTheMarkers() throws {
        let text = try #require(textViews(in: host("- First\n- Second")).first)
        text.setSelectedRange(NSRange(location: 0, length: text.string.utf16.count))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(text.writeSelection(to: board, types: [.string]))
        #expect(board.string(forType: .string) == "First\nSecond")
    }

    @Test func adjacentGroupsKeepTheItemRhythm() {
        let pitch = height(2) - height(1)
        // Ten items share a view; the eleventh starts the next one.
        #expect(abs((height(11) - height(10)) - pitch) < 0.5)
        #expect(abs((height(12) - height(11)) - pitch) < 0.5)
        #expect(abs((height(21) - height(20)) - pitch) < 0.5)
    }

    @Test func longListsMountOnlyTheVisibleGroups() async throws {
        let source = (0..<400).map { "- Part \($0) " + String(repeating: "detail ", count: 1 + $0 % 12) }.joined(separator: "\n")
        let scroll = NSHostingView(rootView: AnyView(ScrollView { MarkdownView(source).frame(width: width) }.defaultScrollAnchor(.bottom)))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: width + 20, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = scroll
        window.orderBack(nil)
        // Forty groups of ten; only the last few reach the viewport.
        let deadline = ContinuousClock.now + .seconds(3)
        var views: [MarkdownTextView] = []
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            scroll.layoutSubtreeIfNeeded()
            views = textViews(in: scroll)
            if views.contains(where: { $0.string.contains("Part 399 ") }) { break }
        }
        #expect(views.count > 1 && views.count < 8)
        #expect(views.last?.string.contains("Part 399 ") == true)
    }

    @Test func findHighlightsItemsAndClearsWithTheQuery() throws {
        let view = MarkdownTextView()
        view.isEditable = false
        let markdown = SelectableMarkdown(list: list("Alpha", "Beta"))
        markdown.updateText(view, query: "")
        let storage = try #require(view.textStorage)
        let match = (view.string as NSString).range(of: "et").location
        #expect(storage.attribute(.backgroundColor, at: match, effectiveRange: nil) == nil)
        markdown.updateText(view, query: "et")
        #expect(storage.attribute(.backgroundColor, at: match, effectiveRange: nil) != nil)
        markdown.updateText(view, query: "")
        #expect(storage.attribute(.backgroundColor, at: match, effectiveRange: nil) == nil)
    }

    @Test func aGrowingListKeepsTheSelectionAndTheRenderedPrefix() {
        let view = MarkdownTextView()
        view.isEditable = false
        SelectableMarkdown(list: list("Item 0", "Item 1")).updateText(view, query: "")
        let range = NSRange(location: 1, length: 4)
        view.setSelectedRange(range)
        SelectableMarkdown(list: list("Item 0", "Item 1", "Item 2")).updateText(view, query: "")
        #expect((view.string as NSString).range(of: "Item 2").location != NSNotFound)
        #expect(view.selectedRange() == range)
    }

    @Test func previewsAndLongItemsKeepOneViewPerItem() throws {
        let plain = MarkdownListItem(marker: "-", text: "Text", depth: 0)
        #expect(merged([plain, MarkdownListItem(marker: "1.", text: "See [docs](https://example.com).", depth: 0)]))
        #expect(merged([plain, MarkdownListItem(marker: "-", text: "`code` and **bold**", depth: 1)]))
        #expect(!merged([plain, MarkdownListItem(marker: "-", text: "Shot ![icon](https://example.com/icon.png)", depth: 0)]))
        #expect(!merged([plain, MarkdownListItem(marker: "-", text: String(repeating: "a", count: 1024), depth: 0)]))
        #expect(!merged([]))
        // An item that is only a preview or an embed gets views of its own.
        #expect(!merged([plain, MarkdownListItem(marker: "-", text: "![icon](https://example.com/icon.png)", depth: 0)]))
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let media = MarkdownMediaContext(workspaceRoot: dir.path)
        #expect(!merged([plain, MarkdownListItem(marker: "-", text: "![shot](screen.png)", depth: 0)], media: media))
        let embed = MarkdownListItem(marker: "-", text: "Open [demo](veil-plugin:demo)", depth: 0)
        #expect(!merged([embed], media: media))
        // Without a workspace the embed stays a link.
        #expect(merged([embed]))
        let views = textViews(in: host("- Text\n- Shot ![icon](https://example.com/icon.png)"))
        #expect(views.count >= 2)
        #expect(views.contains { $0.string == "Text" })
    }

    /// The marker's own colour, drawn under the given appearance.
    private func markerColor(_ appearance: NSAppearance.Name) throws -> Double {
        let font = NSFont.systemFont(ofSize: 14)
        let attachment = MarkdownListMarker.attachment(.bullet(inner: false), size: 14, font: font)
            .attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment
        let image = try #require(attachment?.image)
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width) * 2, pixelsHigh: Int(image.size.height) * 2,
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            image.draw(in: NSRect(origin: .zero, size: NSSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)))
        }
        NSGraphicsContext.restoreGraphicsState()
        var darkest: Double = 1
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0.5 else { continue }
                darkest = min(darkest, color.redComponent)
            }
        }
        return darkest
    }

    @Test func markersFollowTheAppearance() throws {
        // A bullet is dark in light mode and light in dark mode. The image is
        // drawn again under each appearance, so mounted lists recolour as well.
        #expect(try markerColor(.aqua) < 0.5)
        #expect(try markerColor(.darkAqua) > 0.5)
    }
}
