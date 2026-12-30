import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Actionable validation for the shared thread and task composer.
struct LaunchIssueBanner: View {
    enum Issue: Hashable {
        case missingAgent
        case agentNotReady(String)
        case missingMember
        case memberAgentNotReady(String)
        case missingProject
        case primaryMismatch(canApply: Bool)
        case unsupportedPrimary
        case routeConflict
        case policyConflict
    }

    @Environment(WindowModel.self) private var window
    @State private var editingPrimary = false
    let issue: Issue
    let emphasized: Bool
    let hasProviders: Bool
    let canSaveAsTodo: Bool
    let useDefault: () -> Void
    let select: (VPWorkMode) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(emphasized ? VeilTheme.danger : VeilTheme.warning)
            Text(verbatim: message)
                .font(.system(size: 12.5))
                .foregroundStyle(emphasized ? VeilTheme.primaryText : VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            switch issue {
            case .missingAgent, .agentNotReady:
                if hasProviders {
                    Button {
                        if case .missingAgent = issue {
                            window.launchDraft.orchestrated = false
                        }
                        useDefault()
                    } label: {
                        Text(verbatim: String(localized: "launch.issue.use_default_agent", defaultValue: "Use Default"))
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
            case .missingMember:
                EmptyView()
            case .unsupportedPrimary:
                Button("orchestration.configure") { editingPrimary = true }.buttonStyle(SecondaryCapsuleStyle())
                Button("orchestration.direct") { select(.direct) }.buttonStyle(SecondaryCapsuleStyle())
            case let .primaryMismatch(canApply):
                if canApply {
                    Button("run.usePrimary") { select(.orchestrated) }.buttonStyle(SecondaryCapsuleStyle())
                }
                Button("orchestration.direct") { select(.direct) }.buttonStyle(SecondaryCapsuleStyle())
            case .routeConflict, .policyConflict:
                Button("action.remove") {
                    if issue == .routeConflict {
                        window.launchDraft.roleID = ""
                        window.launchDraft.initialRoute = nil
                    } else {
                        window.launchDraft.initialPolicy = .init()
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
            case .memberAgentNotReady:
                if hasProviders {
                    Button("banner.open_agents") { window.go(.agents) }
                        .buttonStyle(SecondaryCapsuleStyle())
                }
            case .missingProject:
                Button("new.project.scratch") {
                    window.launchDraft.projectID = ""
                    window.launchDraft.baseBranch = ""
                    window.launchDraft.explicitWorkspaceMode = nil
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .sheet(isPresented: $editingPrimary) { OrchestrationEditor(threadID: nil) }
        .background(
            (emphasized ? VeilTheme.danger : VeilTheme.warning).opacity(emphasized ? 0.1 : 0.07),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder((emphasized ? VeilTheme.danger : VeilTheme.warning).opacity(emphasized ? 0.45 : 0.25))
        )
    }

    private var message: String {
        switch issue {
        case .primaryMismatch: return String(localized: "run.primaryMismatch")
        case .unsupportedPrimary: return String(localized: "run.unsupportedPrimary")
        case .routeConflict: return String(localized: "run.routeConflict")
        case .policyConflict: return String(localized: "run.policyConflict")
        case .missingAgent:
            return String(
                localized: "launch.issue.missing_agent",
                defaultValue: "The saved agent is no longer available. Choose another agent before sending."
            )
        case let .agentNotReady(name):
            if canSaveAsTodo {
                return "\(name) — " + String(
                    localized: "launch.issue.agent_not_ready_todo",
                    defaultValue: "Agent is not ready. You can save as Todo, or choose a ready agent to start now."
                )
            }
            return "\(name) — " + String(
                localized: "launch.issue.agent_not_ready",
                defaultValue: "Agent is not ready. Choose another agent before sending."
            )
        case .missingMember:
            return String(
                localized: "launch.issue.missing_member",
                defaultValue: "The assigned member is no longer available. Choose another assignee before sending."
            )
        case let .memberAgentNotReady(memberName):
            if canSaveAsTodo {
                return "\(memberName) — " + String(
                    localized: "launch.issue.member_agent_not_ready_todo",
                    defaultValue: "Assigned member's agent is not ready. You can save as Todo, or choose another assignee to start now."
                )
            }
            return "\(memberName) — " + String(
                localized: "launch.issue.member_agent_not_ready",
                defaultValue: "Assigned member's agent is not ready. Choose another assignee or check Agents before sending."
            )
        case .missingProject:
            return String(
                localized: "launch.issue.missing_project",
                defaultValue: "The saved project is no longer available. Choose another project or Scratch before sending."
            )
        }
    }
}
