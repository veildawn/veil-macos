import SwiftUI
import VeilProtocol

/// Compact row data for a message waiting in the thread's execution queue.
public struct QueuedTurnDisplay: Identifiable, Equatable, Sendable {
    public let id: String
    public let preview: String
    /// System deliveries belong to the parent run. Stop the run to cancel them.
    public let cancellable: Bool
    public let attachmentCount: Int
    public let routeLabel: String?
    public let isCompaction: Bool
    /// False when the message cannot join the running turn (another agent or model, a host notice).
    public let steerable: Bool
    public let steerHint: DeliveryHint?

    public init(
        id: String,
        preview: String,
        cancellable: Bool = true,
        attachmentCount: Int = 0,
        routeLabel: String? = nil,
        isCompaction: Bool = false,
        steerHint: DeliveryHint? = nil,
        steerable: Bool = true
    ) {
        self.id = id
        self.preview = preview
        self.cancellable = cancellable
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
    public let waitingForReset: Bool
    public let canSteer: Bool
    public let onMove: ((String, VPQueueMove) -> Void)?
    public var onSteer: ((String) -> Void)?
    public let onCancel: (String) -> Void

    public init(
        items: [QueuedTurnDisplay],
        waitingForReset: Bool = false,
        canSteer: Bool = false,
        onMove: ((String, VPQueueMove) -> Void)? = nil,
        onSteer: ((String) -> Void)? = nil,
        onCancel: @escaping (String) -> Void
    ) {
        self.items = items
        self.waitingForReset = waitingForReset
        self.canSteer = canSteer
        self.onMove = onMove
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
                        Text(waitingForReset ? "queue.hint.after_resume" : "queue.hint.auto_run", bundle: .module)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                        RequestCollapseButton {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { collapsed = true }
                        }
                    }
                    // The thread dock scrolls the queue together with pending requests.
                    rows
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
                                  count: items.count, onMove: onMove, onSteer: onSteer, onCancel: onCancel)
            }
        }
    }
}

private struct QueuedTurnRowView: View {
    let index: Int
    let item: QueuedTurnDisplay
    let canSteer: Bool
    let count: Int
    let onMove: ((String, VPQueueMove) -> Void)?
    let onSteer: ((String) -> Void)?
    let onCancel: (String) -> Void

    @State private var cancelHovered = false

    private func moveButton(_ move: VPQueueMove, icon: String, label: Text, disabled: Bool) -> some View {
        Button { onMove?(item.id, move) } label: {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .accessibilityLabel(label)
        .help(label)
    }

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

            if count > 1, onMove != nil {
                HStack(spacing: 1) {
                    moveButton(.up, icon: "chevron.up", label: Text("queue.action.up", bundle: .module), disabled: index == 1)
                    moveButton(.down, icon: "chevron.down", label: Text("queue.action.down", bundle: .module), disabled: index == count)
                    moveButton(.next, icon: "play.fill", label: Text("queue.action.next", bundle: .module), disabled: index == 1)
                }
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

            if item.cancellable {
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
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 5)
        .contentShape(Rectangle())
        .modifier(RequestOptionBackground())
    }
}
