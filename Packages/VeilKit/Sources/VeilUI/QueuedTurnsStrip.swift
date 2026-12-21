import SwiftUI

/// Compact row data for a message waiting in the thread's execution queue.
public struct QueuedTurnDisplay: Identifiable, Equatable, Sendable {
    public let id: String
    public let preview: String
    public let attachmentCount: Int
    public let routeLabel: String?
    public let isCompaction: Bool
    /// False when the message cannot join the running turn (another agent or model, a host notice).
    public let steerable: Bool
    public let steerHint: DeliveryHint?

    public init(
        id: String,
        preview: String,
        attachmentCount: Int = 0,
        routeLabel: String? = nil,
        isCompaction: Bool = false,
        steerHint: DeliveryHint? = nil,
        steerable: Bool = true
    ) {
        self.id = id
        self.preview = preview
        self.attachmentCount = attachmentCount
        self.routeLabel = routeLabel
        self.isCompaction = isCompaction
        self.steerHint = steerHint
        self.steerable = steerable
    }
}

/// Interactive list of pending queued prompts rendered directly above the composer.
public struct QueuedTurnsStrip: View {
    public let items: [QueuedTurnDisplay]
    public let canSteer: Bool
    public var onSteer: ((String) -> Void)?
    public let onCancel: (String) -> Void

    public init(
        items: [QueuedTurnDisplay],
        canSteer: Bool = false,
        onSteer: ((String) -> Void)? = nil,
        onCancel: @escaping (String) -> Void
    ) {
        self.items = items
        self.canSteer = canSteer
        self.onSteer = onSteer
        self.onCancel = onCancel
    }

    @State private var collapsed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public var body: some View {
        if let first = items.first {
            if collapsed {
                HStack(spacing: 8) {
                    Image(systemName: "clock").foregroundStyle(VeilTheme.accent)
                    Text("queue.header \(items.count)", bundle: .module)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(verbatim: first.preview)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { collapsed = false }
                    } label: { Text("request.action.expand", bundle: .module) }
                    .buttonStyle(PrimaryCapsuleStyle())
                }
                .requestPeekSurface()
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 7) {
                        Label {
                            Text("queue.header \(items.count)", bundle: .module)
                        } icon: { Image(systemName: "clock") }
                        .font(.system(size: 13))
                        .foregroundStyle(VeilTheme.secondaryText)
                        Spacer(minLength: 4)
                        Text("queue.hint.auto_run", bundle: .module)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                        RequestCollapseButton {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { collapsed = true }
                        }
                    }
                    if items.count > 3 {
                        ScrollView { rows }.frame(maxHeight: 160)
                    } else { rows }
                }
                .requestCardSurface()
            }
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                QueuedTurnRowView(index: idx + 1, item: item,
                                  canSteer: canSteer && !item.isCompaction && item.steerable,
                                  onSteer: onSteer, onCancel: onCancel)
            }
        }
    }
}

private struct QueuedTurnRowView: View {
    let index: Int
    let item: QueuedTurnDisplay
    let canSteer: Bool
    let onSteer: ((String) -> Void)?
    let onCancel: (String) -> Void

    @State private var cancelHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(index)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 5, style: .continuous))

            Group {
                if !item.preview.isEmpty {
                    Text(verbatim: item.preview)
                } else if item.attachmentCount > 0 {
                    Text("queue.attachments_only \(item.attachmentCount)", bundle: .module)
                } else {
                    Text(verbatim: VeilLabels.status(.queued))
                }
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(VeilTheme.primaryText)
            .lineLimit(2)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)

            if !item.preview.isEmpty && item.attachmentCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 10))
                    Text(verbatim: "\(item.attachmentCount)")
                        .font(.system(size: 11, design: .monospaced))
                }
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(VeilTheme.rowSelected, in: Capsule())
            }

            if let routeLabel = item.routeLabel, !routeLabel.isEmpty {
                RequestSourcePill(label: routeLabel).frame(maxWidth: 126)
            }

            if canSteer, let onSteer {
                if let hint = item.steerHint {
                    Image(systemName: hint.symbol)
                        .foregroundStyle(Color.accentColor)
                        .help(hint.text)
                        .accessibilityLabel(hint.text)
                }
                Button { onSteer(item.id) } label: {
                    Text("queue.action.steer_short", bundle: .module)
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .help(item.steerHint?.text ?? Text("queue.action.steer", bundle: .module))
                .accessibilityLabel(Text("queue.action.steer", bundle: .module))
            }

            Button { onCancel(item.id) } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(cancelHovered ? VeilTheme.danger : VeilTheme.tertiaryText)
                    .frame(width: 22, height: 22)
                    .background(
                        cancelHovered ? VeilTheme.danger.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { cancelHovered = $0 }
            .help(Text("queue.action.cancel", bundle: .module))
            .accessibilityLabel(Text("queue.action.cancel", bundle: .module))
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 5)
        .contentShape(Rectangle())
        .modifier(RequestOptionBackground())
    }
}
