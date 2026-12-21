import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension TeamPlan.TaskActivity {
    var progressLabel: String? {
        if attention > 0 { return String(localized: "team.task_count.attention \(attention)") }
        if active > 0 { return String(localized: "team.task_count.active \(active)") }
        return nil
    }
}

struct ChatHeader: View {
    @Environment(WindowModel.self) private var window
    @Environment(HostStore.self) private var host
    let chat: VPTeamChat
    let showsNavigation: Bool
    let showsDetails: Bool
    let toggleDetails: () -> Void

    private var member: VPTeamMember? { host.team.member(id: chat.memberID) }

    var body: some View {
        let presence = host.shell.threads[chat.id].map(TeamPlan.presence(of:)) ?? .idle
        let tasks = TeamPlan.taskActivityByChat(in: host.shell.threads.values)[chat.id]
        TopBar(showsNavigation: showsNavigation) {
            HStack(spacing: 7) {
                Button(action: toggleDetails) {
                    HStack(spacing: 7) {
                        if let member {
                            MemberAvatarView(member.author, size: 22, active: presence == .working)
                        } else {
                            ChatGroupAvatar(chat: chat, size: 22)
                        }
                        Text(verbatim: member?.name ?? chat.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                            .layoutPriority(1)
                        Group {
                            if presence == .needsYou {
                                Text("team.status.needs_you")
                                    .foregroundStyle(VeilTheme.warning)
                            } else if let tasks, let label = tasks.progressLabel {
                                Text(verbatim: label)
                                    .foregroundStyle(tasks.attention > 0 ? VeilTheme.warning : VeilTheme.chatAccent)
                            } else if let member {
                                Text(verbatim: member.duty.isEmpty ? VeilLabels.selectionModel(member.selection, in: host.shell.providers[member.selection.instanceID]) : member.duty)
                            } else {
                                Text("team.member_count \(chat.memberIds.count + 1)")
                            }
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text("team.chat.show_details"))
                if let thread = host.shell.threads[chat.id] {
                    ThreadActionsMenu(thread: thread)
                }
            }
        } trailing: {
            ChromeButton("magnifyingglass", help: "menu.find", action: window.openFind)
            ChromeButton("sidebar.right", help: showsDetails ? "team.panel.hide" : "team.panel.show",
                         active: showsDetails, action: toggleDetails)
                .accessibilityAddTraits(showsDetails ? .isSelected : [])
                .accessibilityIdentifier("team.panel.toggle")
        }
    }
}
