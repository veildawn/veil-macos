import SwiftUI

/// Keep short conversations fully measured when a turn folds. In a long
/// conversation the visible rows must share a lazy stack with the history
/// so SwiftUI can preserve their position as it revises earlier row heights.
public struct TimelineRowStack<Content: View, Trailing: View>: View {
    private let rows: [TimelinePresentation.Row]
    private let usesLazyStack: Bool
    private let measurements: TimelineHistoryMeasurements?
    private let folds: [String: TurnFold]
    private let expandedTurns: Set<String>
    private let spacing: CGFloat
    private let trailing: () -> Trailing
    private let content: (TimelinePresentation.Row) -> Content

    public init(
        _ timeline: TimelinePresentation,
        expandedTurns: Set<String>,
        spacing: CGFloat,
        measurements: TimelineHistoryMeasurements? = nil,
        @ViewBuilder content: @escaping (TimelinePresentation.Row) -> Content,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        // Remove folded rows before virtualization. A lazy ForEach whose items
        // emit zero or several siblings can retain blank space after a fold.
        let rows = timeline.stackRows(expandedTurns: expandedTurns)
        self.rows = rows
        // Static imports often fold hundreds of tool calls into a handful of
        // rows. Mixing estimated and measured heights here can oscillate at
        // the boundary, changing the visible message at a fixed scroll offset.
        let bounded = rows.count <= 256
        let compactHistory = rows.count <= 128 && rows.allSatisfy { $0.turnID.isEmpty }
        self.measurements = compactHistory ? measurements : nil
        self.expandedTurns = expandedTurns
        self.folds = timeline.turnFoldsByAnchor
        usesLazyStack = !bounded || (!compactHistory && Self.needsLazyLayout(rows))
        self.spacing = spacing
        self.trailing = trailing
        self.content = content
    }

    // Keep modest histories measured across direction changes. Recreating
    // rich rows while scrolling also changes the lazy stack's height estimates.
    // Bound the extra work on open by both row count and message size.
    private static func needsLazyLayout(_ rows: [TimelinePresentation.Row]) -> Bool {
        guard rows.count >= 32 else { return false }
        var messages = 0
        var bytes = 0
        for row in rows {
            switch row.unobservedValue {
            case .user(let item), .assistant(let item), .plan(let item), .notice(let item):
                messages += 1
                bytes += item.text.utf8.count
                if messages > 80 || bytes > 48 * 1024 { return true }
            case .activity, .agentSwitch:
                // Tool output and handoff text are collapsed initially.
                continue
            }
        }
        return false
    }

    public var body: some View {
        if usesLazyStack {
            LazyVStack(alignment: .leading, spacing: spacing) {
                ForEach(rows) { row in
                    // A date separator, working header and message form one
                    // stable layout child, even as the turn changes state.
                    VStack(alignment: .leading, spacing: spacing) { content(row) }
                }
                // Keep the bottom anchor inside the lazy stack. When `"bottom"`
                // is a non-lazy sibling of LazyVStack, jumping to it after folds
                // or a new turn can leave LazyVStack with zero materialized
                // children (a blank transcript) that never recovers on its own.
                trailing()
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
}

public extension TimelineRowStack where Trailing == EmptyView {
    init(
        _ timeline: TimelinePresentation,
        expandedTurns: Set<String>,
        spacing: CGFloat,
        measurements: TimelineHistoryMeasurements? = nil,
        @ViewBuilder content: @escaping (TimelinePresentation.Row) -> Content
    ) {
        self.init(timeline, expandedTurns: expandedTurns, spacing: spacing, measurements: measurements,
                  content: content, trailing: { EmptyView() })
    }
}
