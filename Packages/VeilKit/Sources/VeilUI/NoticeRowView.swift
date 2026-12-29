import SwiftUI
import VeilProtocol

public enum VeilNoticeAction: Sendable {
    case compactNow
}

struct IdleCompactionUsage {
    let fraction: Double
    let detail: String

    static var fallback: String { VeilLabels.string("notice.idle_compaction_suggested") }

    init?(_ notice: VPNotice) {
        guard notice.code == "thread.idle_compaction_suggested",
              let used = notice.args["used"].flatMap(UInt64.init),
              let window = notice.args["window"].flatMap(UInt64.init), window > 0 else { return nil }
        fraction = Double(used) / Double(window)
        detail = VeilLabels.string("notice.idle_compaction_suggested \(String(used)) \(String(window))")
    }

    var summary: String {
        // Match the composer's distinction between nearly full, full and over capacity.
        let percent: String
        if fraction > 1 {
            percent = ">" + 1.0.formatted(.percent)
        } else if fraction > 0.99, fraction < 1 {
            percent = ">" + 0.99.formatted(.percent)
        } else {
            percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        }
        return VeilLabels.string("notice.idle_compaction_usage \(percent)")
    }
}

private struct IdleCompactionNotice: View {
    let usage: IdleCompactionUsage?
    let onAction: ((VeilNoticeAction) -> Void)?
    @State private var hovering = false

    var body: some View {
        Group {
            if let onAction {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        message
                        action(onAction)
                    }
                    VStack(spacing: 8) {
                        message
                        action(onAction)
                    }
                }
            } else {
                Text(verbatim: usage?.detail ?? IdleCompactionUsage.fallback)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(VeilTheme.composerSecondaryText)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
    }

    @ViewBuilder private var message: some View {
        if let usage {
            HStack(spacing: 7) {
                ContextUsageRing(usage.fraction, tint: usage.fraction >= 1 ? VeilTheme.danger : VeilTheme.warning)
                    .frame(width: 13, height: 13)
                    .accessibilityHidden(true)
                Text(verbatim: usage.summary).monospacedDigit()
            }
            .help(usage.detail)
            .accessibilityElement(children: .combine)
            .accessibilityValue(Text(verbatim: usage.detail))
        } else {
            Text(verbatim: IdleCompactionUsage.fallback)
        }
    }

    private func action(_ onAction: @escaping (VeilNoticeAction) -> Void) -> some View {
        Button {
            onAction(.compactNow)
        } label: {
            Text(verbatim: VeilLabels.string("notice.action.compact_now"))
                .foregroundStyle(VeilTheme.userCommand)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(VeilTheme.link.opacity(hovering ? 0.16 : 0.09), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
    }
}

/// Host notices and errors, rendered from their codes (§19.1).
public struct NoticeRowView: View {
    let item: VPItem
    let turnActive: Bool
    var onAction: ((VeilNoticeAction) -> Void)? = nil
    public init(_ item: VPItem, turnActive: Bool = false, onAction: ((VeilNoticeAction) -> Void)? = nil) {
        self.item = item
        self.turnActive = turnActive
        self.onAction = onAction
    }

    public var body: some View {
        if item.kind == .error, item.hasError {
            if item.error.code == "provider.upstream_retrying" {
                if item.status == .failed || (item.status == .inProgress && turnActive) {
                    RetryStatusView(error: item.error, failed: item.status == .failed)
                }
            } else {
                Label {
                    Text(verbatim: VeilLabels.error(item.error))
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if item.notice.code == "compaction", item.status == .inProgress, turnActive {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(verbatim: Self.text(item.notice, status: item.status))
            }
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.tertiaryText)
            .frame(maxWidth: .infinity, alignment: .center)
        } else if item.notice.code == "thread.idle_compaction_suggested" {
            IdleCompactionNotice(usage: IdleCompactionUsage(item.notice), onAction: onAction)
        } else {
            Text(verbatim: Self.text(item.notice, status: item.status))
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.tertiaryText)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    nonisolated public static func text(_ notice: VPNotice, status: VPItemStatus) -> String {
        switch notice.code {
        case "role.selected", "role.fallback":
            let label = [notice.args["role"], notice.args["agent"], notice.args["model"]]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return notice.code == "role.fallback" ? VeilLabels.string("notice.role.fallback \(label)") :
                VeilLabels.string("notice.role.selected \(label)")
        case "integration.done":
            return VeilLabels.string("notice.integration.done")
        case "integration.stopped":
            let files = HiddenControlVisuals.visualize(notice.args["files"] ?? "")
            let reason: String = switch notice.args["step"] {
            case "rebase": VeilLabels.string("notice.integration.rebase")
            case "verify": VeilLabels.string("notice.integration.verify")
            case "merge": VeilLabels.string("notice.integration.merge")
            case "push", "pr": VeilLabels.string("notice.integration.publish")
            default: VeilLabels.string("notice.integration.changed")
            }
            return files.isEmpty ? reason : reason + "\n" + files
        case "turn.resumed":
            return VeilLabels.string("notice.turn.resumed")
        case "pipeline.stage":
            return VeilLabels.string("notice.pipeline.stage")
        case "pipeline.missing_report":
            return VeilLabels.string("notice.pipeline.missing_report")
        case "orchestration.stalled": return VeilLabels.string("notice.orchestration.stalled")
        case "orchestration.repeatedFailure": return VeilLabels.string("notice.orchestration.repeatedFailure")
        case "orchestration.continue": return VeilLabels.string("notice.orchestration.continue")
        case "role.returned":
            return VeilLabels.string("notice.role.returned \(notice.args["role"] ?? "")")
        case "role.delivery_failed":
            return VeilLabels.string("notice.role.delivery_failed \(notice.args["role"] ?? "")")
        case "compaction":
            let before = notice.args["before"].flatMap(UInt64.init).map {
                $0.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
            }
            let after = notice.args["after"].flatMap(UInt64.init).map {
                $0.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
            }
            switch status {
            case .inProgress:
                if let before {
                    return VeilLabels.string("notice.compaction.in_progress_tokens \(before)")
                }
                return VeilLabels.string("notice.compaction.in_progress")
            case .completed:
                if let before, let after {
                    return VeilLabels.string("notice.compaction.completed_range \(before) \(after)")
                } else if let after {
                    return VeilLabels.string("notice.compaction.completed_after \(after)")
                } else if let before {
                    return VeilLabels.string("notice.compaction.completed_before \(before)")
                }
                return VeilLabels.string("notice.compaction.completed")
            default:
                return VeilLabels.string("notice.compaction.failed")
            }
        case "workspace.branch_changed":
            let from = notice.args["from"] ?? ""
            let to = notice.args["to"] ?? ""
            return notice.args["concurrent"] == "1"
                ? VeilLabels.string("notice.workspace.branch_changed \(from) \(to)")
                : VeilLabels.string("notice.workspace.branch_changed_solo \(from) \(to)")
        case "workspace.recovery_saved":
            return VeilLabels.string("notice.workspace.recovery_saved \(notice.args["ref"] ?? "")")
        case "turn.steer_queued": return VeilLabels.string("notice.turn.steer_queued")
        case "wait.wake": return VeilLabels.string("notice.wait.wake")
        case "share.answered": return VeilLabels.string("notice.share.answered")
        case "guardrail.blocked":
            let detail = "\(notice.args["rule"] ?? "") \(notice.args["command"] ?? "")"
            return VeilLabels.string("notice.guardrail.blocked \(detail)")
        case "thread.rolled_back":
            let turns = notice.args["turns"] ?? "1"
            return notice.args["restored"] == "1"
                ? VeilLabels.string("notice.thread.rolled_back_files \(turns)")
                : VeilLabels.string("notice.thread.rolled_back \(turns)")
        case "quota.continue": return VeilLabels.string("notice.quota.continue")
        case "quota.switched":
            if let label = notice.args["to"], !label.isEmpty { return VeilLabels.string("notice.quota.switched \(label)") }
            return VeilLabels.string("notice.quota.switched")
        case "quota.exhausted": return VeilLabels.string("notice.quota.exhausted")
        case "quota.unavailable": return VeilLabels.string("notice.quota.unavailable")
        // Keep historical notices readable.
        case "switch.auto_applied":
            return VeilLabels.string("notice.switch.auto_applied \(notice.args["from"] ?? "") \(notice.args["to"] ?? "")")
        case "switch.recommended":
            let source = VeilLabels.driver(notice.args["from"] ?? "")
            let target = VeilLabels.driver(notice.args["to"] ?? "")
            return VeilLabels.string("notice.switch.recommended \(source) \(target)")
        case "thread.idle_compaction_suggested":
            return IdleCompactionUsage(notice)?.detail ?? IdleCompactionUsage.fallback
        default:
            return VeilLabels.dynamic("notice.\(notice.code)", fallback: VeilLabels.string("notice.unknown"))
        }
    }
}
