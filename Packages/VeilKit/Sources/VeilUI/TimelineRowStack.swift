import SwiftUI

/// Keep short conversations fully measured when a turn folds. Long
/// conversations load on demand, with the bottom anchor in the last stack.
public struct TimelineRowStack<Content: View, Trailing: View>: View {
    private let rows: [TimelinePresentation.Row]
    private let usesLazyStack: Bool
    private let usesPagedHistory: Bool
    private let sections: [Section]
    private let measurements: TimelineHistoryMeasurements?
    private let folds: [String: TurnFold]
    private let expandedTurns: Set<String>
    private let spacing: CGFloat
    private let bottomID: String?
    private let trailing: () -> Trailing
    private let content: (TimelinePresentation.Row) -> Content

    public init(
        _ timeline: TimelinePresentation,
        expandedTurns: Set<String>,
        spacing: CGFloat,
        omitting rowIDs: Set<String> = [],
        measurements: TimelineHistoryMeasurements? = nil,
        preserveLayout: Bool = false,
        bottomID: String? = nil,
        @ViewBuilder content: @escaping (TimelinePresentation.Row) -> Content,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        // Remove folded rows before virtualization. A lazy ForEach whose items
        // emit zero or several siblings can retain blank space after a fold.
        let rows = timeline.stackRows(expandedTurns: expandedTurns, omitting: rowIDs)
        self.rows = rows
        // Static imports often fold hundreds of tool calls into a handful of
        // rows. Mixing estimated and measured heights here can oscillate at
        // the boundary, changing the visible message at a fixed scroll offset.
        let bounded = rows.count <= 256
        let compactHistory = rows.count <= 128 && rows.allSatisfy { $0.turnID.isEmpty }
        self.expandedTurns = expandedTurns
        self.folds = timeline.turnFoldsByAnchor
        // While reading earlier messages a new reply at the bottom must not
        // replace measured rows with estimates. Revisit the choice on the
        // next open, pinned prepend or update while following the bottom.
        if preserveLayout, bounded, let measurements, measurements.rowCount > 0 {
            usesLazyStack = measurements.lazy
        } else {
            usesLazyStack = !bounded || Self.needsLazyLayout(rows, compactHistory: compactHistory)
        }
        self.measurements = compactHistory ? measurements : nil
        var history = if !usesLazyStack { TimelinePresentation.HistoryLayout() }
                      else if preserveLayout, let measurements, measurements.lazy { measurements.history }
                      else { timeline.historyLayout }
        // A short reply can finish while its text is selected. Keep the same
        // stack until the next turn, even if we're still following the bottom.
        if usesLazyStack, let tail = rows.last, tail.id == measurements?.measuredTailID {
            history.isolatedRows.insert(tail.id)
        }
        let measuredTailID = preserveLayout ? measurements?.measuredTailID : rows.last.flatMap {
            history.isolatedRows.contains($0.id) ? $0.id : nil
        }
        usesPagedHistory = history.usesPages
        measurements?.recordLayout(rows: rows.count, lazy: usesLazyStack, history: history, measuredTailID: measuredTailID)
        var boundaries = history.isolatedRows
        if preserveLayout, let tail = rows.last, tail.isStreamingReply {
            boundaries.insert(tail.id)
        }
        sections = usesLazyStack ? Self.sections(rows, isolating: boundaries, pinning: measurements?.pinnedRowID) : []
        self.spacing = spacing
        self.bottomID = bottomID
        self.trailing = trailing
        self.content = content
    }

    private struct Section: Identifiable {
        enum ID: Hashable { case before(String), message(String), tail }
        let id: ID
        let rows: ArraySlice<TimelinePresentation.Row>
    }

    /// Repeatedly measuring one many-screen reply can make LazyVStack
    /// extrapolate its height to every unseen message. Give that reply
    /// its own estimate, keeping both sides of the history virtualized.
    private static func sections(_ rows: [TimelinePresentation.Row], isolating ids: Set<String>, pinning pinnedID: String?) -> [Section] {
        guard !ids.isEmpty || pinnedID != nil else { return [Section(id: .tail, rows: rows[...])] }
        var sections: [Section] = []
        var start = 0
        for (index, row) in rows.enumerated() where ids.contains(row.id) || row.id == pinnedID {
            if start < index { sections.append(Section(id: .before(row.id), rows: rows[start..<index])) }
            sections.append(Section(id: .message(row.id), rows: rows[index...index]))
            start = index + 1
        }
        if start < rows.count { sections.append(Section(id: .tail, rows: rows[start...])) }
        return sections
    }

    // A reply can contain several native text views. Don't mount dozens of
    // complete exchanges just to show the last two. A single busy turn with
    // many progress messages should still stay measured through a fold.
    private static func needsLazyLayout(_ rows: [TimelinePresentation.Row], compactHistory: Bool) -> Bool {
        guard rows.count >= 24 else { return false }
        var messages = 0
        var prompts = 0
        var replies = 0
        var bytes = 0
        for row in rows {
            switch row.unobservedValue {
            case .user(let item), .assistant(let item), .plan(let item), .notice(let item):
                if row.isUserMessage { prompts += 1 }
                if item.kind == .assistantMessage { replies += 1 }
                if prompts >= 12 && replies >= 12 { return true }
                messages += 1
                bytes += item.text.utf8.count
                if (!compactHistory && messages > 80) || bytes > 48 * 1024 { return true }
            case .activity, .agentSwitch:
                // Tool output and handoff text are collapsed initially.
                continue
            }
        }
        return false
    }

    public var body: some View {
        if usesLazyStack {
            ForEach(sections) { section in
                sectionView(section)
            }
        } else if let measurements {
            ForEach(rows) { row in
                let fold = folds[row.id]
                let collapsed = fold.map { !expandedTurns.contains($0.turnID) } ?? false
                MeasuredHistoryRow(row: row, measurements: measurements,
                                   target: collapsed ? fold?.id ?? row.id : row.id,
                                   spacing: spacing, content: content)
            }
            trailing()
        } else {
            ForEach(rows, content: content)
            trailing()
        }
    }

    @ViewBuilder private func sectionView(_ section: Section) -> some View {
        let isLast = section.rows.endIndex == rows.count
        if case .message = section.id, let row = section.rows.first {
            // A one-row lazy stack has no useful estimate until the reader
            // reaches it. Mounting it then can skip the entire reply.
            VStack(alignment: .leading, spacing: spacing) {
                content(row)
                // A live reply can grow past the clip between two jumps.
                // Keep its bottom target mounted across those updates.
                if isLast { trailing() }
            }.id(row.id)
        } else if usesPagedHistory {
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(historyPages(section.rows)) { page in
                    HistoryPage(rows: page.rows, folds: folds, expanded: expandedTurns, spacing: spacing, content: content)
                }
                if isLast { measuredFooter }
            }
        } else if case .before = section.id, section.rows.count <= 4 {
            // A short lazy section can lose the height of its last prompt
            // when a prepend splits it. Measure these few rows together so
            // the following tall reply never overlaps the prompt.
            VStack(alignment: .leading, spacing: spacing) { sectionRows(section) }
        } else {
            LazyVStack(alignment: .leading, spacing: spacing) {
                sectionRows(section)
                // A non-lazy bottom sibling can leave the stack with no mounted
                // messages after a fold or a jump to the latest turn.
                if isLast { trailing() }
            }
        }
    }

    @ViewBuilder private var measuredFooter: some View {
        // A single lazy child can stay mounted indefinitely. When the caller
        // supplies its anchor, keep the measured space and that destination
        // while the actual work footer is far outside the viewport.
        if let bottomID {
            HistoryCell(target: bottomID, spacing: spacing, content: trailing)
        } else {
            trailing()
        }
    }

    private struct Page: Identifiable {
        // A page and its first message must have different scroll targets.
        struct ID: Hashable { let firstRowID: String }
        let id: ID
        let rows: ArraySlice<TimelinePresentation.Row>
    }

    private func historyPages(_ rows: ArraySlice<TimelinePresentation.Row>) -> [Page] {
        // Group from the start. Appending a reply must not change the
        // identity of the pages the user has already read.
        let size = 32
        return stride(from: rows.startIndex, to: rows.endIndex, by: size).map { start in
            Page(id: .init(firstRowID: rows[start].id), rows: rows[start..<min(start + size, rows.endIndex)])
        }
    }

    private func sectionRows(_ section: Section) -> some View {
        ForEach(section.rows) { row in
            // A date separator, working header and message form one
            // stable layout child, even as the turn changes state.
            VStack(alignment: .leading, spacing: spacing) { content(row) }
        }
    }
}

public extension TimelineRowStack where Trailing == EmptyView {
    init(
        _ timeline: TimelinePresentation,
        expandedTurns: Set<String>,
        spacing: CGFloat,
        measurements: TimelineHistoryMeasurements? = nil,
        preserveLayout: Bool = false,
        @ViewBuilder content: @escaping (TimelinePresentation.Row) -> Content
    ) {
        self.init(timeline, expandedTurns: expandedTurns, spacing: spacing, measurements: measurements, preserveLayout: preserveLayout,
                  content: content, trailing: { EmptyView() })
    }
}

/// Keep only the heights of retired rows. Unknown rows use a local estimate
/// so one unusually tall message cannot change the extent of every page.
@MainActor private final class PageHeights {
    private var sizes: [String: CGFloat] = [:]

    func height(for id: String) -> CGFloat { sizes[id] ?? 100 }
    func record(_ height: CGFloat, for id: String) { sizes[id] = height }
}

/// Limit per-row geometry work to the viewport's neighborhood. More distant
/// pages still expose all their scroll IDs to search and the turn scrubber.
private struct HistoryPage<Content: View>: View {
    let rows: ArraySlice<TimelinePresentation.Row>
    let folds: [String: TurnFold]
    let expanded: Set<String>
    let spacing: CGFloat
    let content: (TimelinePresentation.Row) -> Content
    @State private var heights = PageHeights()
    @State private var active = false

    private func target(_ row: TimelinePresentation.Row) -> String {
        if let fold = folds[row.id], !expanded.contains(fold.turnID) { return fold.id }
        return row.id
    }

    var body: some View {
        // Leave space between the mount and retirement thresholds so a
        // short reversal doesn't rebuild the same views repeatedly.
        let padding: CGFloat = active ? 4 : 2
        Group {
            if active {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(rows) { row in
                        HistoryCell(target: target(row), spacing: spacing, heights: heights) { content(row) }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(rows) { row in
                        let id = target(row)
                        Color.clear.frame(height: heights.height(for: id)).id(id)
                    }
                }
            }
        }
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.isNearHistoryViewport(padding: padding)
        } action: { near in
            if active != near { active = near }
        }
    }
}

private struct HistoryCell<Content: View>: View {
    let target: String
    let spacing: CGFloat
    let heights: PageHeights?
    let content: () -> Content
    @State private var reservedHeight: CGFloat?

    init(target: String, spacing: CGFloat, heights: PageHeights? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.target = target
        self.spacing = spacing
        self.heights = heights
        self.content = content
        // An unmeasured footer starts with its actual content. History
        // pages can defer even the first render until a row is near.
        _reservedHeight = State(initialValue: heights?.height(for: target))
    }

    var body: some View {
        if let reservedHeight {
            Color.clear.frame(height: reservedHeight)
                .id(target)
                .onGeometryChange(for: Bool.self) { geometry in
                    geometry.isNearHistoryViewport(padding: 1)
                } action: { near in
                    if near { self.reservedHeight = nil }
                }
        } else {
            VStack(alignment: .leading, spacing: spacing, content: content)
                .onGeometryChange(for: CGFloat?.self) { geometry in
                    geometry.isNearHistoryViewport(padding: 2) ? nil : geometry.size.height
                } action: { height in
                    guard let height, height > 0 else { return }
                    heights?.record(height, for: target)
                    reservedHeight = height
                }
        }
    }
}

private extension GeometryProxy {
    func isNearHistoryViewport(padding: CGFloat) -> Bool {
        guard let bounds = bounds(of: .scrollView), bounds.height > 0 else { return false }
        return bounds.insetBy(dx: 0, dy: -padding * bounds.height).intersects(CGRect(origin: .zero, size: size))
    }
}
