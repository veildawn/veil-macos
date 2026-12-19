import SwiftUI

/// THR-02. When a turn finishes, many activity rows can disappear at the same
/// time as the final Markdown reply changes height. A lazy stack can then
/// underestimate the entire document, leaving no way to scroll to the reply.
/// Measure a bounded window of recent visible rows across turn boundaries.
/// Keep older turns and long runs of expanded activity virtualized.
public struct TimelineRowStack<Content: View>: View {
    private let history: ArraySlice<TimelinePresentation.Row>
    private let tail: ArraySlice<TimelinePresentation.Row>
    private let measurements: TimelineHistoryMeasurements?
    private let folds: [String: TurnFold]
    private let expandedTurns: Set<String>
    private let spacing: CGFloat
    private let content: (TimelinePresentation.Row) -> Content

    public init(
        _ timeline: TimelinePresentation,
        expandedTurns: Set<String>,
        spacing: CGFloat,
        measurements: TimelineHistoryMeasurements? = nil,
        @ViewBuilder content: @escaping (TimelinePresentation.Row) -> Content
    ) {
        // Remove folded rows before virtualization. A lazy ForEach whose items
        // emit zero or several siblings can retain blank space after a fold.
        let rows = timeline.stackRows(expandedTurns: expandedTurns)
        // Keep at least a screen of recent messages mounted when the document
        // shrinks. Move the boundary in batches, not on every streaming insert.
        let batch = 16
        // Static imports often fold hundreds of tool calls into a handful of
        // rows. Mixing estimated and measured heights here can oscillate at
        // the boundary, changing the visible message at a fixed scroll offset.
        let compactHistory = rows.count <= 128 && rows.allSatisfy { $0.turnID.isEmpty }
        self.measurements = compactHistory ? measurements : nil
        self.expandedTurns = expandedTurns
        self.folds = timeline.turnFoldsByAnchor
        let split = compactHistory ? 0 : max(0, rows.count / batch - 1) * batch
        history = rows[..<split]
        tail = rows[split...]
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        if !history.isEmpty {
            LazyVStack(alignment: .leading, spacing: spacing) {
                ForEach(history) { row in
                    // A date separator, working header and message form one
                    // stable layout child, even as the turn changes state.
                    VStack(alignment: .leading, spacing: spacing) { content(row) }
                }
            }
        }
        if let measurements {
            ForEach(tail) { row in
                let fold = folds[row.id]
                let collapsed = fold.map { !expandedTurns.contains($0.turnID) } ?? false
                MeasuredHistoryRow(row: row, measurements: measurements,
                                   target: collapsed ? fold?.id ?? row.id : row.id,
                                   spacing: spacing, content: content)
            }
        } else {
            ForEach(tail, content: content)
        }
    }
}
