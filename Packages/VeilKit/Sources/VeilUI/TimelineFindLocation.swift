import SwiftUI
import VeilClientRuntime

private let findBarClearance: CGFloat = 60

public extension View {
    /// The first prompt needs room below the floating find bar. When reading
    /// farther down, offset the extra space in the same layout pass. Return
    /// nil for pages already following the bottom or restoring a saved row.
    func timelineFindPadding(isOpen: Bool, top: CGFloat,
                             readingScrollView: @escaping @MainActor () -> NSScrollView?) -> some View {
        let inset = isOpen ? max(top, findBarClearance) : top
        return padding(.top, inset)
            .onChange(of: inset) { previous, next in
                guard let scroll = readingScrollView(), scroll.contentView.bounds.minY > 0 else { return }
                let clip = scroll.contentView
                let rect = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: next - previous))
                clip.scroll(to: rect.origin)
                scroll.reflectScrolledClipView(clip)
            }
    }
}

/// SwiftUI text supplies a measured line. A nested lazy stack supplies the
/// identity of the block to mount before its TextKit glyphs can be measured.
struct TimelineFindLocation: NSViewRepresentable {
    struct Block: Hashable {
        let stack: Namespace.ID
        let index: Int
    }

    let rowID: String
    let query: String
    var block: Block?

    final class Marker: NSView {
        var location: TimelineFindLocation?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }

    func updateNSView(_ view: Marker, context: Context) {
        view.location = self
    }
}

struct TimelineFindText: View {
    private struct Hit: TextAttribute {}
    let value: AttributedString
    let range: Range<AttributedString.Index>
    let rowID: String
    let query: String

    var body: some View {
        let before = Text(AttributedString(value[..<range.lowerBound]))
        let hit = Text(AttributedString(value[range])).customAttribute(Hit())
        let after = Text(AttributedString(value[range.upperBound...]))
        Text("\(before)\(hit)\(after)")
            .backgroundPreferenceValue(Text.LayoutKey.self) { layouts in
                if let anchored = layouts.first,
                   let line = anchored.layout.first(where: { $0.contains { $0[Hit.self] != nil } }) {
                    let y = line.typographicBounds.rect.midY
                    GeometryReader { proxy in
                        TimelineFindLocation(rowID: rowID, query: query)
                            .frame(width: 1, height: 1)
                            .position(x: 0, y: proxy[anchored.origin].y + y)
                            .allowsHitTesting(false)
                    }
                }
            }
    }
}

/// Use the same comparison as the row search. A single nested list or table
/// can contain thousands of strings, so cancellation must exit nested scans.
struct MarkdownFindQuery: Sendable {
    let text: String
    private let locale = Locale.current.textSearchLocale

    func matches(_ candidate: String) throws -> Bool {
        try Task.checkCancellation()
        return candidate.range(of: text, options: .caseInsensitive, locale: locale) != nil
    }
}

/// Keep block identities stable while the query changes, so searching does
/// not recreate native text views or discard the reader's selection.
struct SearchableMarkdownStack<Source: Equatable, Content: View>: View {
    let source: Source
    let count: Int
    let spacing: CGFloat
    var lazyThreshold = 48
    let firstMatch: @Sendable (MarkdownFindQuery) throws -> Int?
    @ViewBuilder var content: (Int) -> Content
    @Namespace private var stack

    var body: some View {
        let stack = self.stack
        let indices = (0..<count).lazy.map { TimelineFindLocation.Block(stack: stack, index: $0) }
        MarkdownStack(count: count, spacing: spacing, lazyThreshold: lazyThreshold) {
            ForEach(indices, id: \.self) { block in content(block.index) }
        }
        .background(alignment: .topLeading) {
            if count >= lazyThreshold {
                BlockTarget(source: source, count: count, stack: stack, firstMatch: firstMatch)
            }
        }
    }

    // Observe the query separately from the stack. A streamed edit can move
    // the first hit without changing either the query or the number of blocks.
    private struct BlockTarget: View {
        let source: Source
        let count: Int
        let stack: Namespace.ID
        let firstMatch: @Sendable (MarkdownFindQuery) throws -> Int?
        @Environment(\.timelineFindRowID) private var rowID
        @Environment(\.timelineFindQuery) private var query

        private struct Search: Equatable {
            let query: String
            let source: Source
            let count: Int
        }

        @State private var match: (search: Search, index: Int)?

        var body: some View {
            if let rowID, !query.isEmpty {
                let search = Search(query: query, source: source, count: count)
                Color.clear.frame(width: 1, height: 1)
                    .overlay {
                        if let match, match.search == search {
                            TimelineFindLocation(rowID: rowID, query: query,
                                                 block: .init(stack: stack, index: match.index))
                        }
                    }
                    .allowsHitTesting(false)
                    .task(id: search) {
                        let worker = Task.detached(priority: .userInitiated) { [query, firstMatch] in
                            try? firstMatch(MarkdownFindQuery(text: query))
                        }
                        let index = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                        guard !Task.isCancelled else { return }
                        match = index.map { (search, $0) }
                    }
                    .onDisappear { match = nil }
            }
        }
    }
}

extension SearchableMarkdownStack where Source == [MarkdownBlock] {
    init(blocks: [MarkdownBlock], spacing: CGFloat, @ViewBuilder content: @escaping (MarkdownBlock) -> Content) {
        self.init(source: blocks, count: blocks.count, spacing: spacing) { query in
            try blocks.firstIndex { try MarkdownView.ProseSegment.block($0).containsMatch(query) }
        } content: { index in
            content(blocks[index])
        }
    }
}

extension MarkdownView.ProseSegment {
    nonisolated func containsMatch(_ query: MarkdownFindQuery) throws -> Bool {
        func matches(_ block: MarkdownBlock) throws -> Bool {
            switch block {
            case .paragraph(let text), .heading(_, let text), .code(_, let text): return try query.matches(text)
            case .list(let items): return try items.contains { try query.matches($0.text) }
            case .quote(let children): return try children.contains(where: matches)
            case .table(let header, let rows):
                return try header.contains(where: query.matches) || rows.contains { try $0.contains(where: query.matches) }
            case .rule: return false
            }
        }
        switch self {
        case .prose(let text): return try query.matches(text)
        case .block(let block): return try matches(block)
        case .mixed(let parts):
            return try parts.contains { part in
                switch part {
                case .heading(_, let text), .paragraph(let text): return try query.matches(text)
                case .list(let items): return try items.contains { try query.matches($0.text) }
                }
            }
        }
    }
}

public extension NSScrollView {
    /// Search navigates by message. Within a multi-screen reply use the
    /// rendered glyphs, without replacing a selection or focusing the text.
    func revealTimelineHighlight(in rowID: String, query: String, bottomInset: CGFloat, proxy: ScrollViewProxy? = nil) -> Bool {
        guard let documentView, !query.isEmpty else { return false }
        var first: (text: NSView, rect: CGRect, y: CGFloat)?
        var block: TimelineFindLocation.Block?
        // Inspect mounted views only when navigating a committed search.
        func visit(_ view: NSView) {
            let rect: CGRect
            if let text = view as? MarkdownTextView {
                guard text.findRowID == rowID, let hit = text.firstHighlight(for: query), !hit.isEmpty else { return }
                rect = hit
            } else if let marker = view as? TimelineFindLocation.Marker, let location = marker.location {
                guard location.rowID == rowID, location.query == query else { return }
                if let id = location.block { block = id; return }
                rect = marker.bounds
            } else {
                for child in view.subviews where !child.isHidden { visit(child) }
                return
            }
            let y = view.convert(rect, to: documentView).minY
            if y < (first?.y ?? .infinity) { first = (view, rect, y) }
        }
        visit(documentView)
        guard let (text, rect, _) = first else {
            if let block { proxy?.scrollTo(block, anchor: .center) }
            return false
        }
        // A command can scroll inside the activity details, which themselves
        // scroll inside the timeline. Resolve each clip from the inside out.
        var ancestor = text.enclosingScrollView
        while let inner = ancestor, inner !== self {
            ancestor = inner.superview?.enclosingScrollView
            let clip = inner.contentView
            let bounds = clip.bounds
            let target = text.convert(rect, to: clip)
            guard !bounds.contains(target) else { continue }
            var next = bounds
            if target.minX < bounds.minX || target.maxX > bounds.maxX {
                next.origin.x = min(target.minX, target.midX - bounds.width / 2)
            }
            if target.minY < bounds.minY || target.maxY > bounds.maxY {
                next.origin.y = min(target.minY, target.midY - bounds.height / 2)
            }
            next = clip.constrainBoundsRect(next)
            if next.origin != bounds.origin {
                clip.scroll(to: next.origin)
                inner.reflectScrolledClipView(clip)
            }
        }
        let clip = contentView
        let target = text.convert(rect, to: clip)
        let top = clip.bounds.minY + findBarClearance
        let bottom = max(top, clip.bounds.maxY - bottomInset - 16)
        if target.minY < top || target.maxY > bottom {
            let y = min(target.midY, target.minY + (bottom - top) / 2)
            let next = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: y - (top + bottom) / 2))
            if abs(next.minY - clip.bounds.minY) > 0.5 {
                clip.scroll(to: next.origin)
                reflectScrolledClipView(clip)
            }
        }
        return true
    }
}
