import SwiftUI

/// Keep short conversations fully measured when a turn folds. In a long
/// conversation the visible rows must share a lazy stack with the history
/// so SwiftUI can preserve their position as it revises earlier row heights.
public struct TimelineRowStack<Content: View>: View {
    private let rows: [TimelinePresentation.Row]
    private let usesLazyStack: Bool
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
        self.rows = rows
        // Static imports often fold hundreds of tool calls into a handful of
        // rows. Mixing estimated and measured heights here can oscillate at
        // the boundary, changing the visible message at a fixed scroll offset.
        let compactHistory = rows.count <= 128 && rows.allSatisfy { $0.turnID.isEmpty }
        self.measurements = compactHistory ? measurements : nil
        self.expandedTurns = expandedTurns
        self.folds = timeline.turnFoldsByAnchor
        usesLazyStack = !compactHistory && rows.count >= 32
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        if usesLazyStack {
            LazyVStack(alignment: .leading, spacing: spacing) {
                ForEach(rows) { row in
                    // A date separator, working header and message form one
                    // stable layout child, even as the turn changes state.
                    VStack(alignment: .leading, spacing: spacing) { content(row) }
                }
            }
        } else if let measurements {
            ForEach(rows) { row in
                let fold = folds[row.id]
                let collapsed = fold.map { !expandedTurns.contains($0.turnID) } ?? false
                MeasuredHistoryRow(row: row, measurements: measurements,
                                   target: collapsed ? fold?.id ?? row.id : row.id,
                                   spacing: spacing, content: content)
            }
        } else {
            ForEach(rows, content: content)
        }
    }
}
