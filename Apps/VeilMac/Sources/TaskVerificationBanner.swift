import SwiftUI
import VeilClientRuntime
import VeilUI

struct TaskVerificationBanner: View {
    let status: TaskVerificationStatus
    let projectHasVerify: Bool
    let verifying: Bool
    let disabled: Bool
    let onRun: () -> Void

    private var tint: Color { TaskStageStyle.verificationTint(status) }

    private var example: String {
        "{\n  \"verify\": \"swift test\"\n}"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(TaskStageStyle.verificationLabel(status))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(tint)
                Spacer()
                if projectHasVerify {
                    Button(action: onRun) {
                        if verifying {
                            ProgressView().controlSize(.mini)
                        } else {
                            Text("task.action.run_verify")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(verifying || disabled)
                }
            }
            if !status.isVerified {
                Text(hintKey)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !projectHasVerify {
                VStack(alignment: .leading, spacing: 4) {
                    Text("task.verify.not_configured_hint")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Text(verbatim: example)
                        .font(.system(size: 11).monospaced())
                        .foregroundStyle(VeilTheme.primaryText)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var icon: String {
        switch status {
        case .passed: "checkmark.shield.fill"
        case .failed: "xmark.shield.fill"
        case .expired: "exclamationmark.triangle.fill"
        case .missing: "shield.slash"
        case .turnCommandsOnly: "terminal"
        case .selfReportOnly: "text.bubble"
        }
    }

    private var hintKey: LocalizedStringKey {
        switch status {
        case .passed: "task.verify.hint.passed"
        case .failed: "task.verify.hint.failed"
        case .expired: "task.verify.hint.expired"
        case .missing: "task.verify.hint.missing"
        case .turnCommandsOnly: "task.verify.hint.turn_commands"
        case .selfReportOnly: "task.verify.hint.self_report"
        }
    }
}
