import SwiftUI
import VeilProtocol

public enum VeilNoticeAction: Sendable {
    case compactNow
    case switchAgent(driver: String)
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
        } else if item.notice.code == "switch.recommended",
                  let source = item.notice.args["from"], !source.isEmpty,
                  let target = item.notice.args["to"], !target.isEmpty {
            switchRecommendation(from: source, to: target)
        } else {
            HStack(spacing: 8) {
                Text(verbatim: Self.text(item.notice, status: item.status))
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.tertiaryText)
                if item.notice.code == "thread.idle_compaction_suggested", let onAction {
                    Button {
                        onAction(.compactNow)
                    } label: {
                        Text(verbatim: VeilLabels.string("notice.action.compact_now"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(VeilTheme.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(VeilTheme.accent.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func switchRecommendation(from source: String, to target: String) -> some View {
        let status = HStack(spacing: 7) {
            AgentLogo(source, size: 16)
            Text(verbatim: onAction == nil
                 ? Self.text(item.notice, status: item.status)
                 : VeilLabels.string("notice.switch.interrupted \(VeilLabels.driver(source))"))
        }
        return Group {
            if let onAction {
                let action = Button {
                    onAction(.switchAgent(driver: target))
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: VeilLabels.string("notice.action.switch_agent \(VeilLabels.driver(target))"))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11, weight: .medium))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(VeilTheme.link)
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.link)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        status
                        action
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        status
                        action.padding(.leading, 23)
                    }
                }
            } else {
                status
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(VeilTheme.composerSecondaryText)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Notices with arguments substitute them into the localized format;
    /// plain ones are static strings (§19.1).
    nonisolated static func text(_ notice: VPNotice, status: VPItemStatus) -> String {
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
        case "guardrail.blocked":
            let detail = "\(notice.args["rule"] ?? "") \(notice.args["command"] ?? "")"
            return VeilLabels.string("notice.guardrail.blocked \(detail)")
        case "thread.rolled_back":
            let turns = notice.args["turns"] ?? "1"
            return notice.args["restored"] == "1"
                ? VeilLabels.string("notice.thread.rolled_back_files \(turns)")
                : VeilLabels.string("notice.thread.rolled_back \(turns)")
        case "switch.auto_applied":
            return VeilLabels.string("notice.switch.auto_applied \(notice.args["from"] ?? "") \(notice.args["to"] ?? "")")
        case "switch.recommended":
            let source = VeilLabels.driver(notice.args["from"] ?? "")
            let target = VeilLabels.driver(notice.args["to"] ?? "")
            return VeilLabels.string("notice.switch.recommended \(source) \(target)")
        case "thread.idle_compaction_suggested":
            return VeilLabels.string("notice.idle_compaction_suggested \(notice.args["used"] ?? "") \(notice.args["window"] ?? "")")
        default:
            return VeilLabels.dynamic("notice.\(notice.code)", fallback: VeilLabels.string("notice.unknown"))
        }
    }
}
