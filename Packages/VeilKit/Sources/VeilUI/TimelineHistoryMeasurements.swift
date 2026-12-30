import SwiftUI

/// Keep layout measurements, never the rendered Markdown or its actions.
/// Each window remembers its own row sizes and last visible messages.
@MainActor
public final class TimelineHistoryMeasurements {
    struct Style: Equatable {
        let fontScale: CGFloat
        let typeSize: DynamicTypeSize
        let density: TimelineToolDensity
        let locale: Locale
    }

    struct Entry {
        weak var row: TimelinePresentation.Row?
        let version: UInt64
        let style: Style
        let size: CGSize
        let visible: Bool
    }

    private var entries: [String: Entry] = [:]

    public init() {}

    public private(set) var rowCount = 0
    private(set) var lazy = false
    private(set) var history = TimelinePresentation.HistoryLayout()
    var isolatedRows: Set<String> { history.isolatedRows }
    private(set) var measuredTailID: String?
    private(set) var pinnedRowID: String?

    /// Earlier sections can revise their estimates independently of the
    /// visible reply, even in the middle of a wheel gesture.
    public var usesPagedHistory: Bool { history.usesPages }

    /// In a history with multiple independent height estimates we need the
    /// original reading row to stay measurable throughout a prepend.
    public func keepAnchor(_ id: String?, in timeline: TimelinePresentation) -> Bool {
        // A fold has its own scroll ID inside the row that renders it.
        guard let id, timeline.historyLayout.usesPages || !timeline.historyLayout.isolatedRows.isEmpty else { return false }
        pinnedRowID = timeline.scrollRowID(for: id) ?? id
        return true
    }

    func recordLayout(rows: Int, lazy: Bool, history: TimelinePresentation.HistoryLayout = .init(),
                      measuredTailID: String? = nil) {
        if !lazy || (!history.usesPages && history.isolatedRows.isEmpty) { pinnedRowID = nil }
        rowCount = rows
        self.lazy = lazy
        self.history = history
        self.measuredTailID = measuredTailID
    }

    /// A lazy stack may revise the estimate of every unmounted row at once.
    /// Use its new average only until the saved reading row is measured.
    public func estimatedPrependHeight(after previousCount: Int, documentHeight: CGFloat) -> CGFloat? {
        // Separate stacks each have their own average. The change in total
        // height is more reliable than extrapolating a tall reply across them.
        guard lazy, !history.usesPages, isolatedRows.isEmpty, previousCount > 0, rowCount > previousCount else { return nil }
        return documentHeight * CGFloat(rowCount - previousCount) / CGFloat(rowCount)
    }

    func record(_ row: TimelinePresentation.Row, target: String, style: Style, size: CGSize, visible: Bool) {
        if entries.count >= 512 && entries[target] == nil {
            entries = entries.filter { $0.value.row != nil }
            if entries.count >= 512 { entries.removeAll(keepingCapacity: true) }
        }
        entries[target] = Entry(row: row, version: row.version, style: style, size: size, visible: visible)
    }

    func placeholder(_ row: TimelinePresentation.Row, target: String, style: Style) -> CGSize? {
        guard let entry = entries[target], entry.row === row, entry.version == row.version,
              entry.style == style, entry.size.height > 0, !entry.visible else { return nil }
        return entry.size
    }
}

private struct HistoryRowFrame: Equatable {
    var size: CGSize
    var visible: Bool
}

/// Reopening a static import should only reconstruct the visible messages.
/// Keep the measured extent of other rows, mounting each once as it approaches
/// the viewport. A jump via find or the scrubber still has a real scroll target.
struct MeasuredHistoryRow<Content: View>: View {
    let row: TimelinePresentation.Row
    let measurements: TimelineHistoryMeasurements
    let target: String
    let spacing: CGFloat
    let content: (TimelinePresentation.Row) -> Content

    @Environment(\.veilFontScale) private var fontScale
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.veilToolDensity) private var density
    @Environment(\.locale) private var locale
    @Environment(\.timelineFindQuery) private var query
    @State private var mounted = false

    var body: some View {
        let style = TimelineHistoryMeasurements.Style(fontScale: fontScale, typeSize: typeSize,
                                                       density: density, locale: locale)
        if !mounted, query.isEmpty, let size = measurements.placeholder(row, target: target, style: style) {
            Color.clear.frame(height: size.height)
                .id(target)
                .onGeometryChange(for: Bool.self) { geometry in
                    guard abs(geometry.size.width - size.width) < 1,
                          let bounds = geometry.bounds(of: .scrollView) else { return true }
                    return bounds.insetBy(dx: 0, dy: -bounds.height * 0.25)
                        .intersects(CGRect(origin: .zero, size: geometry.size))
                } action: { near in
                    if near { mounted = true }
                }
        } else {
            VStack(alignment: .leading, spacing: spacing) { content(row) }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: HistoryRowFrame.self) { geometry in
                    let bounds = geometry.bounds(of: .scrollView)
                    let frame = CGRect(origin: .zero, size: geometry.size)
                    return HistoryRowFrame(size: geometry.size, visible: bounds?.intersects(frame) ?? true)
                } action: { frame in
                    if !mounted { mounted = true }
                    if query.isEmpty {
                        measurements.record(row, target: target, style: style, size: frame.size, visible: frame.visible)
                    }
                }
        }
    }
}
