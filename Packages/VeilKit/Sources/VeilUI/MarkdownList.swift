import AppKit
import SwiftUI

/// One Markdown list as a single selectable text view. Each native text view
/// costs close to a millisecond to mount, and a lazy timeline mounts whole
/// messages while the reader scrolls, so the items share one view.
struct MarkdownListText: Equatable {
    enum Marker: Hashable {
        case bullet(inner: Bool)
        case number(String)
        case task(checked: Bool)
        case step(MarkdownStep)
    }

    struct Item: Equatable {
        /// A paragraph or heading beside the list has no marker.
        let marker: Marker?
        let text: AttributedString
        let depth: Int
        let size: CGFloat
        let weight: Font.Weight
        let muted: Bool
        var topPadding: CGFloat = 0
    }

    let items: [Item]
    /// Space between items, as in the stack they used to live in.
    let spacing: CGFloat

    /// Items that share one text view. A longer list is laid out lazily by
    /// group, so only the visible part is measured when a reply mounts.
    static let itemsPerView = 10

    static func groups(_ items: [Item], spacing: CGFloat) -> [MarkdownListText] {
        stride(from: 0, to: items.count, by: itemsPerView).map {
            MarkdownListText(items: Array(items[$0..<min($0 + itemsPerView, items.count)]), spacing: spacing)
        }
    }

    /// The gap TextKit leaves between the last line of one view and the first of the next.
    @MainActor static func gap(from previous: MarkdownListText, to next: MarkdownListText) -> CGFloat {
        guard let last = previous.items.last, let first = next.items.first else { return 0 }
        return lineSpacing(last.size) + spaceBefore(spacing: next.spacing, size: first.size)
    }

    static func lineSpacing(_ size: CGFloat) -> CGFloat { size >= 14 ? 5 : 3 }
    static func headingPadding(_ level: Int) -> CGFloat { level <= 2 ? 4 : 2 }

    /// A stacked item was as tall as its marker's frame, a little more than a
    /// text line. Keep the distance from one item's text to the next. TextKit
    /// adds the line spacing after a paragraph's last line as well.
    @MainActor static func spaceBefore(spacing: CGFloat, size: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size)
        return spacing + ceil(size * 1.35) - (font.ascender - font.descender).rounded(.up) - lineSpacing(size)
    }
}

extension MarkdownListText {
    enum Block: Equatable, Sendable {
        case heading(Int, String)
        case paragraph(String)
        case list([MarkdownListItem])
    }

    @MainActor init(blocks: [Block], size: CGFloat, muted: Bool, fileLinks: Bool) {
        var items: [Item] = []
        for block in blocks {
            switch block {
            case let .heading(level, text):
                let headingSize = level == 1 ? size + 6 : level == 2 ? size + 4 : size + 1
                items.append(Item(marker: nil, text: InlineText.attributed(text, size: headingSize, enableFileLinks: fileLinks),
                                  depth: 0, size: headingSize, weight: .semibold, muted: muted,
                                  topPadding: Self.headingPadding(level)))
            case let .paragraph(text):
                items.append(Item(marker: nil, text: InlineText.attributed(text, size: size, enableFileLinks: fileLinks),
                                  depth: 0, size: size, weight: .regular, muted: muted))
            case let .list(list):
                for item in list {
                    items.append(MarkdownListView.render(item, checklist: false, fontSize: size, muted: muted, fileLinks: fileLinks))
                }
            }
        }
        self.init(items: items, spacing: 9)
    }
}

/// A Markdown list. Items without previews or embeds share one text view.
struct MarkdownListView: View, Equatable {
    @Environment(\.veilBubbleMarkdown) private var bubble
    @Environment(\.veilOpenFileLink) private var openFileLink
    @Environment(\.veilOpenWebURL) private var openWebURL
    @Environment(\.veilMarkdownMedia) private var media
    @Environment(\.veilDocumentAssets) private var document
    let items: [MarkdownListItem]
    let checklist: Bool
    let fontSize: CGFloat
    let muted: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items && lhs.checklist == rhs.checklist && lhs.fontSize == rhs.fontSize && lhs.muted == rhs.muted
    }

    var body: some View {
        if let items = Self.merge(items: items, checklist: checklist, fontSize: fontSize, muted: muted, fileLinks: openFileLink != nil,
                                  media: media, document: document) {
            let groups = MarkdownListText.groups(items, spacing: checklist ? 7 : 9)
            SearchableMarkdownStack(source: self.items, count: groups.count, spacing: 0, lazyThreshold: 12) { [raw = self.items] query in
                try raw.firstIndex { try query.matches($0.text) }
                    .map { $0 / MarkdownListText.itemsPerView }
            } content: { index in
                groupView(groups, index: index)
            }
        } else {
            stacked
        }
    }

    private func groupView(_ groups: [MarkdownListText], index: Int) -> some View {
        SelectableMarkdown(list: groups[index], bubble: bubble)
            .interceptMarkdownFileLinks(openFileLink, webURL: openWebURL)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: bubble ? nil : .infinity, alignment: .leading)
            .padding(.top, index > 0 ? MarkdownListText.gap(from: groups[index - 1], to: groups[index]) : 0)
    }

    static func canMerge(_ item: MarkdownListItem, media: MarkdownMediaContext?, document: MarkdownDocumentAssets?) -> Bool {
        item.text.utf8.count < 1024 && MarkdownMedia.rendersAsText(item.text, media: media, document: document)
    }

    /// Long inline Markdown renders off the main thread and a preview needs
    /// views of its own; those lists keep one view per item.
    static func merge(items: [MarkdownListItem], checklist: Bool, fontSize: CGFloat, muted: Bool, fileLinks: Bool,
                      media: MarkdownMediaContext?, document: MarkdownDocumentAssets?) -> [MarkdownListText.Item]? {
        guard !items.isEmpty else { return nil }
        var result: [MarkdownListText.Item] = []
        result.reserveCapacity(items.count)
        for item in items {
            guard canMerge(item, media: media, document: document) else { return nil }
            result.append(render(item, checklist: checklist, fontSize: fontSize, muted: muted, fileLinks: fileLinks))
        }
        return result
    }

    static func render(_ item: MarkdownListItem, checklist: Bool, fontSize: CGFloat, muted: Bool,
                       fileLinks: Bool) -> MarkdownListText.Item {
        let step = checklist ? MarkdownStep(item) : nil
        let size = step == nil ? fontSize : fontSize - 1
        let source = step?.title(item.text) ?? item.text
        let marker: MarkdownListText.Marker
        if let step {
            marker = .step(step)
        } else if let checked = item.checked {
            marker = .task(checked: checked)
        } else if item.isOrdered {
            marker = .number(item.marker)
        } else {
            marker = .bullet(inner: item.depth != 0)
        }
        return .init(
            marker: marker,
            text: InlineText.attributed(source, size: size, enableFileLinks: fileLinks),
            depth: item.depth, size: size, weight: step == .active ? .medium : .regular,
            muted: muted || step == .done || step == .skipped
        )
    }

    private var stacked: some View {
        SearchableMarkdownStack(source: items, count: items.count, spacing: checklist ? 7 : 9) { [items] query in
            try items.firstIndex { try query.matches($0.text) }
        } content: { index in
            let item = items[index]
            let step = checklist ? MarkdownStep(item) : nil
            let size = step == nil ? fontSize : fontSize - 1
            HStack(alignment: .top, spacing: 8) {
                if let step {
                    Image(systemName: step.symbol)
                        .font(.system(size: size))
                        .foregroundStyle(step == .active || step == .done ? Color.teal : VeilTheme.tertiaryText)
                        .frame(width: size + 2, height: ceil(size * 1.35))
                } else {
                    marker(item).frame(height: ceil(size * 1.35))
                }
                MarkdownMediaContent(source: step?.title(item.text) ?? item.text) { segment in
                    InlineText(segment, size: size, weight: step == .active ? .medium : .regular,
                               muted: muted || step == .done || step == .skipped).equatable()
                }
            }
            .padding(.leading, CGFloat(item.depth) * 18)
        }
    }

    @ViewBuilder private func marker(_ item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: fontSize - 1))
                .foregroundStyle(checked ? VeilTheme.accent : VeilTheme.secondaryText)
        } else if item.isOrdered {
            Text(verbatim: item.marker)
                .font(.system(size: fontSize).monospacedDigit())
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(minWidth: 16, alignment: .trailing)
        } else {
            Text(verbatim: item.depth == 0 ? "•" : "◦")
                .font(.system(size: fontSize))
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(minWidth: 10, alignment: .center)
        }
    }
}

/// The bullet, number or checkbox that begins a list item, with the gap after
/// it. Drawn once per marker, size and appearance so a growing list keeps the
/// attachments it already shows.
enum MarkdownListMarker {
    private enum Tint: Hashable {
        case secondary, tertiary, accent, teal
    }

    private struct Key: Hashable {
        let marker: MarkdownListText.Marker
        let size: CGFloat
        let tint: Tint
        let appearance: String
    }

    @MainActor private static var images: [Key: (image: NSImage, width: CGFloat)] = [:]

    /// The cell a stacked item gave its marker, and the 8 pt gap before the text.
    /// It spans the line's own box, so the marker never changes the line's height.
    @MainActor static func attachment(_ marker: MarkdownListText.Marker, size: CGFloat, font: NSFont) -> NSAttributedString {
        NSAttributedString(attachment: textAttachment(marker, size: size, font: font))
    }

    @MainActor static func textAttachment(_ marker: MarkdownListText.Marker, size: CGFloat, font: NSFont) -> NSTextAttachment {
        let appearance = NSApp?.effectiveAppearance.name.rawValue ?? NSAppearance.Name.aqua.rawValue
        let key = Key(marker: marker, size: size, tint: tint(marker), appearance: appearance)
        if images.count > 512 { images.removeAll(keepingCapacity: true) }
        let entry = images[key] ?? draw(marker, size: size, font: font, tint: tint(marker))
        images[key] = entry
        let attachment = NSTextAttachment()
        attachment.image = entry.image
        attachment.bounds = CGRect(x: 0, y: font.descender, width: entry.width, height: font.ascender - font.descender)
        return attachment
    }

    private static func tint(_ marker: MarkdownListText.Marker) -> Tint {
        switch marker {
        case .step(let step): step == .active || step == .done ? .teal : .tertiary
        case .task(let checked): checked ? .accent : .secondary
        case .bullet, .number: .secondary
        }
    }

    @MainActor private static func draw(_ marker: MarkdownListText.Marker, size: CGFloat, font: NSFont, tint: Tint) -> (image: NSImage, width: CGFloat) {
        let color: NSColor = switch tint {
        case .secondary: NSColor(VeilTheme.secondaryText)
        case .tertiary: NSColor(VeilTheme.tertiaryText)
        case .accent: NSColor(VeilTheme.accent)
        case .teal: NSColor(Color.teal)
        }
        // The frame a stacked item gave its marker.
        let frame = ceil(size * 1.35)
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
        func named(_ name: String) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        }
        var symbol: NSImage?
        var label: NSAttributedString?
        var width: CGFloat
        var alignment: NSTextAlignment
        switch marker {
        case let .step(step):
            symbol = named(step.symbol)
            width = size + 2
            alignment = .center
        case let .task(checked):
            symbol = named(checked ? "checkmark.square.fill" : "square")
            width = ceil(symbol?.size.width ?? size)
            alignment = .center
        case let .number(text):
            label = NSAttributedString(string: text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular), .foregroundColor: color])
            width = max(16, ceil(label?.size().width ?? 0))
            alignment = .right
        case let .bullet(inner):
            label = NSAttributedString(string: inner ? "◦" : "•", attributes: [.font: font, .foregroundColor: color])
            width = max(10, ceil(label?.size().width ?? 0))
            alignment = .center
        }
        let gap: CGFloat = 8
        let image = NSImage(size: NSSize(width: width + gap, height: font.ascender - font.descender), flipped: false) { rect in
            let glyph: (size: NSSize, draw: (NSRect) -> Void)
            if let symbol {
                glyph = (symbol.size, { symbol.draw(in: $0) })
            } else {
                let label = label ?? NSAttributedString(string: "")
                glyph = (label.size(), { label.draw(in: $0) })
            }
            let x = alignment == .right ? width - glyph.size.width : (width - glyph.size.width) / 2
            let y: CGFloat
            if symbol != nil {
                // Centred in its frame, as the symbol view was.
                y = min(frame / 2, rect.height / 2) - glyph.size.height / 2
            } else {
                // A text line centred in that frame, which is where its SwiftUI text sat.
                y = (frame - glyph.size.height) / 2
            }
            let bounds = NSRect(origin: NSPoint(x: x, y: y), size: glyph.size)
            glyph.draw(bounds)
            if symbol != nil {
                // Paint over the symbol's own alpha, which keeps a check-mark cut-out see-through.
                color.set()
                bounds.fill(using: .sourceAtop)
            }
            return true
        }
        return (image, width: width + gap)
    }
}
