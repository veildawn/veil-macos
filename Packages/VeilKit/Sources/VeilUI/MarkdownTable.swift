import SwiftUI
import AppKit

final class TableViewportBox: @unchecked Sendable {
    var width: CGFloat = 0
    var renderedWidth: CGFloat = 0
}

/// Captures the proposed container width synchronously before a child horizontal
/// ScrollView erases it, preventing a 3-frame zero-width table reflow on mount.
private struct TableViewportLayout: Layout {
    let box: TableViewportBox

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let first = subviews.first else { return .zero }
        if let width = proposal.width, width.isFinite, width > 0 { box.width = width }
        return first.sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let first = subviews.first else { return }
        if bounds.width.isFinite, bounds.width > 0 { box.width = bounds.width }
        first.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: bounds.width, height: bounds.height))
    }
}

/// All rows share one set of tracks. Each row starts with a decoration
/// (the header fill or a separator), so it spans even wrapped/empty cells.
struct MarkdownTableLayout: Layout {
    let columns: Int
    let viewport: CGFloat
    var viewportBox: TableViewportBox? = nil
    let fontSize: CGFloat

    /// Short labels keep their natural width. Longer columns wrap before
    /// scrolling; only scroll if wrapping any further would hurt readability.
    static func widths(ideal: [CGFloat], viewport: CGFloat, fontSize: CGFloat) -> [CGFloat] {
        guard !ideal.isEmpty, viewport > 0 else { return ideal }
        let minimum = ideal.map { min($0, 12 * fontSize + 24, viewport) }
        let floorWidth = minimum.reduce(0, +)
        guard viewport > floorWidth else { return minimum }
        let idealWidth = ideal.reduce(0, +)
        let extra = max(0, viewport - idealWidth)
        let fraction = idealWidth > floorWidth ? min(1, (viewport - floorWidth) / (idealWidth - floorWidth)) : 0
        var edge: CGFloat = 0
        return ideal.indices.map { index in
            let previous = edge.rounded()
            edge += minimum[index] + (ideal[index] - minimum[index]) * fraction + extra / CGFloat(ideal.count)
            return (index == ideal.count - 1 ? viewport : edge.rounded()) - previous
        }
    }

    struct Cache {
        var ideal: [CGFloat]
        var widths: [CGFloat] = []
        var heights: [CGFloat] = []
        var totalSize: CGSize = .zero
    }

    func makeCache(subviews: Subviews) -> Cache {
        var ideal = Array(repeating: CGFloat(56), count: columns)
        for i in subviews.indices {
            let column = i % (columns + 1) - 1
            guard column >= 0 else { continue }
            // The proposal caps ideal width without clipping unbroken text.
            let size = subviews[i].sizeThatFits(.init(width: 344, height: nil))
            ideal[column] = max(ideal[column], min(344, ceil(size.width)))
        }
        return Cache(ideal: ideal)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard columns > 0, subviews.count.isMultiple(of: columns + 1) else { return .zero }
        if cache.ideal.count != columns { cache = makeCache(subviews: subviews) }
        let fallback = proposal.width.flatMap { $0.isFinite && $0 > 0 ? max(0, $0 - 2) : nil }
            ?? viewportBox.map { max(0, $0.width - 2) } ?? 0
        let effectiveViewport = viewport > 0 ? viewport : fallback
        let widths = Self.widths(ideal: cache.ideal, viewport: effectiveViewport, fontSize: fontSize)
        let rowCount = subviews.count / (columns + 1)
        if cache.widths == widths, cache.heights.count == rowCount {
            return cache.totalSize
        }
        cache.widths = widths
        cache.heights = stride(from: 0, to: subviews.count, by: columns + 1).map { start in
            widths.indices.reduce(CGFloat.zero) { height, column in
                let size = subviews[start + column + 1].sizeThatFits(.init(width: widths[column], height: nil))
                return max(height, ceil(size.height))
            }
        }
        let total = CGSize(width: widths.reduce(0, +), height: cache.heights.reduce(0, +))
        cache.totalSize = total
        return total
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard cache.heights.count * (columns + 1) == subviews.count else { return }
        var y = bounds.minY
        for (row, height) in cache.heights.enumerated() {
            let start = row * (columns + 1)
            var x = bounds.minX
            subviews[start].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                  proposal: .init(width: bounds.width, height: row == 0 ? height : 1))
            for (column, width) in cache.widths.enumerated() {
                subviews[start + column + 1].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                                   proposal: .init(width: width, height: nil))
                x += width
            }
            y += height
        }
    }
}

struct TableBlockView: View {
    @Environment(\.veilOpenFileLink) private var openFileLink
    @Environment(\.veilOpenWebURL) private var openWebURL
    @Environment(\.veilMarkdownMedia) private var media
    @Environment(\.veilDocumentAssets) private var document
    let header: [String]
    let rows: [[String]]
    let fontSize: CGFloat
    let muted: Bool

    @State private var showsScrollControls = false
    @State private var viewportWidth: CGFloat = 0
    @State private var viewportBox = TableViewportBox()

    static func overflows(content: CGFloat, viewport: CGFloat) -> Bool {
        viewport > 0 && content > viewport + 1
    }

    private enum EdgeID { case start, end }

    var body: some View {
        TableViewportLayout(box: viewportBox) {
            ScrollViewReader { proxy in
                VStack(alignment: .leading, spacing: 0) {
                    if showsScrollControls {
                        HStack(spacing: 8) {
                            Label { Text("markdown.scroll", bundle: .module) } icon: { Image(systemName: "arrow.left.and.right") }
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            Button { proxy.scrollTo(EdgeID.start, anchor: .leading) } label: { Image(systemName: "chevron.left.to.line") }
                                .accessibilityLabel(Text("markdown.first", bundle: .module))
                            Button { proxy.scrollTo(EdgeID.end, anchor: .trailing) } label: { Image(systemName: "chevron.right.to.line") }
                                .accessibilityLabel(Text("markdown.last", bundle: .module))
                        }
                        .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 6).fixedSize(horizontal: false, vertical: true)
                    }
                    table
                        .foregroundStyle(muted ? VeilTheme.secondaryText : VeilTheme.primaryText)
                        .tint(VeilTheme.link)
                        .interceptMarkdownFileLinks(openFileLink, webURL: openWebURL)
                        .textSelection(.enabled)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                            viewportBox.width = width
                            if abs(width - viewportBox.renderedWidth) >= 0.5, viewportWidth != width {
                                viewportWidth = width
                            }
                        }
                }
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(VeilTheme.separator).frame(height: 1)
        }
    }

    @ViewBuilder
    private func tableCell(_ text: String, weight: Font.Weight) -> some View {
        Group {
            if !InlineText.containsInlineSyntax(text) {
                Text(verbatim: text)
                    .font(.system(size: fontSize - 1, weight: weight))
                    .lineLimit(nil)
            } else {
                MarkdownMediaContent(source: text) { segment in
                    MarkdownFileLinks.decoratedText(InlineText.attributed(segment, size: fontSize - 1, enableFileLinks: openFileLink != nil), size: fontSize)
                        .font(.system(size: fontSize - 1, weight: weight))
                        .lineLimit(nil)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 7).padding(.vertical, 8)
    }

    private var canRenderAsSingleTextTable: Bool {
        guard !header.isEmpty else { return false }
        func pure(_ cell: String) -> Bool {
            if !cell.contains("](") && !cell.contains("![") { return true }
            return MarkdownMedia.rendersAsText(cell, media: media, document: document)
        }
        return header.allSatisfy(pure) && rows.allSatisfy { $0.allSatisfy(pure) }
    }

    private func idealColumnWidths(sampleLimit: Int) -> [CGFloat] {
        let cellSize = fontSize - 1
        let headerFont = NSFont.systemFont(ofSize: cellSize, weight: .semibold)
        let bodyFont = NSFont.monospacedDigitSystemFont(ofSize: cellSize, weight: .regular)
        let links = openFileLink != nil
        var ideal = Array(repeating: CGFloat(56), count: header.count)
        func measure(_ raw: String, font: NSFont) -> CGFloat {
            guard !raw.isEmpty else { return 56 }
            let sample = raw.count > 160 ? String(raw.prefix(160)) : raw
            let display: String
            if InlineText.containsInlineSyntax(sample) {
                display = String(InlineText.attributed(sample, size: cellSize, enableFileLinks: links).characters)
            } else {
                display = sample
            }
            let width = ceil((display as NSString).size(withAttributes: [.font: font]).width) + 18
            return min(344, max(56, width))
        }
        for col in header.indices {
            ideal[col] = max(ideal[col], measure(header[col], font: headerFont))
        }
        for row in rows.prefix(sampleLimit) {
            for col in header.indices where row.indices.contains(col) && ideal[col] < 344 {
                ideal[col] = max(ideal[col], measure(row[col], font: bodyFont))
            }
        }
        return ideal
    }

    // Measuring every cell twice on every new row stalls the timeline.
    // For a long table, sample a stable prefix and wrap later cells to those tracks.
    private var sampledWidths: [CGFloat] {
        let ideal = idealColumnWidths(sampleLimit: 8)
        let effective = viewportWidth > 0 ? viewportWidth : viewportBox.width
        viewportBox.renderedWidth = effective
        return MarkdownTableLayout.widths(ideal: ideal, viewport: max(0, effective - 2), fontSize: fontSize - 1)
    }

    private var fastTableWidths: [CGFloat] {
        let ideal = idealColumnWidths(sampleLimit: 24)
        let effective = viewportWidth > 0 ? viewportWidth : viewportBox.width
        viewportBox.renderedWidth = effective
        return MarkdownTableLayout.widths(ideal: ideal, viewport: max(0, effective - 2), fontSize: fontSize - 1)
    }

    @ViewBuilder
    private func longTable(widths: [CGFloat]) -> some View {
        if canRenderAsSingleTextTable {
            let chunkSize = 24
            let chunkCount = max(1, (rows.count + chunkSize - 1) / chunkSize)
            SearchableMarkdownStack(source: MarkdownBlock.table(header: header, rows: rows),
                                    count: chunkCount, spacing: 0, lazyThreshold: 1) { [header, rows] query in
                if try header.contains(where: query.matches) { return 0 }
                return try rows.firstIndex { try $0.contains(where: query.matches) }.map { $0 / chunkSize }
            } content: { chunk in
                let start = chunk * chunkSize
                let slice = Array(rows[start..<min(rows.count, start + chunkSize)])
                let tableText = MarkdownTableText(
                    header: chunk == 0 ? header : nil,
                    rows: slice,
                    widths: widths,
                    fontSize: fontSize,
                    muted: muted,
                    fileLinks: openFileLink != nil,
                    startsWithSeparator: chunk > 0
                )
                SelectableMarkdown(table: tableText)
                    .fixedSize(horizontal: true, vertical: true)
            }
            .frame(width: widths.reduce(0, +), alignment: .leading)
        } else {
            SearchableMarkdownStack(source: MarkdownBlock.table(header: header, rows: rows),
                                    count: rows.count + 1, spacing: 0) { [header, rows] query in
                if try header.contains(where: query.matches) { return 0 }
                return try rows.firstIndex { try $0.contains(where: query.matches) }.map { $0 + 1 }
            } content: { index in
                if index == 0 {
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(header.indices, id: \.self) { column in
                            tableCell(header[column], weight: .semibold).frame(width: widths[column], alignment: .leading)
                        }
                    }
                } else {
                    let row = rows[index - 1]
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(header.indices, id: \.self) { column in
                            tableCell(row.indices.contains(column) ? row[column] : "", weight: .regular)
                                .monospacedDigit()
                                .frame(width: widths[column], alignment: .leading)
                        }
                    }
                    .overlay(alignment: .top) { Rectangle().fill(VeilTheme.separator).frame(height: 1) }
                }
            }
            .frame(width: widths.reduce(0, +))
        }
    }

    @ViewBuilder
    private var measuredTable: some View {
        if canRenderAsSingleTextTable {
            let widths = rows.count >= 64 ? sampledWidths : fastTableWidths
            if rows.count >= 64 {
                longTable(widths: widths)
            } else {
                let tableText = MarkdownTableText(
                    header: header,
                    rows: rows,
                    widths: widths,
                    fontSize: fontSize,
                    muted: muted,
                    fileLinks: openFileLink != nil
                )
                SelectableMarkdown(table: tableText)
                    .fixedSize(horizontal: true, vertical: true)
            }
        } else {
            MarkdownTableLayout(columns: header.count, viewport: max(0, viewportWidth - 2), viewportBox: viewportBox, fontSize: fontSize - 1) {
                Rectangle().fill(Color.clear)
                ForEach(header.indices, id: \.self) { column in
                    tableCell(header[column], weight: .semibold)
                }
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    Rectangle().fill(VeilTheme.separator)
                    ForEach(header.indices, id: \.self) { column in
                        tableCell(row.indices.contains(column) ? row[column] : "", weight: .regular)
                            .monospacedDigit()
                    }
                }
            }
        }
    }

    @ViewBuilder private var table: some View {
        // A nested horizontal scroll view hides the timeline's vertical
        // viewport from LazyVStack. Only introduce it for overflowing tables.
        let effectiveViewport = viewportWidth > 0 ? viewportWidth : viewportBox.width
        let widths = rows.count >= 64 ? sampledWidths : []
        if !widths.isEmpty, effectiveViewport == 0 || widths.reduce(0, +) <= effectiveViewport {
            longTable(widths: widths)
                .frame(minWidth: 0, maxWidth: .infinity)
                .onAppear { if showsScrollControls { showsScrollControls = false } }
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    Color.clear.frame(width: 1, height: 1).id(EdgeID.start)
                    measuredTable
                    Color.clear.frame(width: 1, height: 1).id(EdgeID.end)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { content in
                    let currentViewport = viewportWidth > 0 ? viewportWidth : viewportBox.width
                    let next = Self.overflows(content: content, viewport: currentViewport)
                    if showsScrollControls != next { showsScrollControls = next }
                }
            }
            .scrollIndicators(.visible, axes: .horizontal)
        }
    }
}
