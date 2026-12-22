import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ChatPresentation: Equatable {
    var author: MessageAuthor?
    var prompt: String?
    var group = false
    var grouping = ChatGrouping()
    var chatID: String? = nil
    var authorMemberID: String? = nil
}

/// The thread row owns rendering, selection, copy, edit and retry. Chat adds
/// speaker identity and task actions without narrowing the message column.
struct ChatMessageRow<Content: View>: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let store: ThreadStore
    let chat: ChatPresentation
    let item: VPItem
    let reply: () -> Void
    var edit: ((VPItem) -> Void)?
    @ViewBuilder let content: Content
    @State private var showingConvertToTask = false

    private var sent: Bool { item.kind == .userMessage }
    private var canAct: Bool { item.status != .inProgress && !item.text.isEmpty }

    var body: some View {
        VStack(alignment: sent ? .trailing : .leading, spacing: 6) {
            if let author = chat.author, !chat.grouping.continues {
                HStack(spacing: 8) {
                    MessageAuthorView(author, active: item.status == .inProgress)
                    ChatStamp(ms: item.createdAtMs)
                }
            }
            if let prompt = chat.prompt, !prompt.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("team.chat.you").fontWeight(.semibold)
                    Text(verbatim: prompt).lineLimit(2)
                }
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.leading, 9)
                .overlay(alignment: .leading) {
                    Rectangle().fill(VeilTheme.secondaryText.opacity(0.45)).frame(width: 2)
                }
            }
            content.environment(\.timelineMessageAccessory, canAct ? AnyView(accessory) : nil)
            ChatSourceTaskBadges(messageItemID: item.id, alignTrailing: sent)
        }
        .contentShape(Rectangle())
        .popover(isPresented: $showingConvertToTask) {
            if let chatID = chat.chatID, let teamChat = host.team.chat(id: chatID) {
                let members = (teamChat.kind == .group ? teamChat.memberIds : [teamChat.memberID]).compactMap { host.team.member(id: $0) }
                ChatToTaskPopover(
                    chat: teamChat,
                    messageItemID: item.id,
                    messageText: item.text,
                    authorMemberID: sent ? nil : chat.authorMemberID,
                    members: members.isEmpty ? host.team.members : members
                )
            }
        }
        .contextMenu { if canAct { menuActions } }
        .accessibilityActions { if canAct { menuActions } }
    }

    @ViewBuilder private var menuActions: some View {
        Button("team.chat.reply", action: reply)
        if chat.chatID != nil {
            Button("chat.action.convert_to_task") { showingConvertToTask = true }
        }
        Button(VeilLabels.string("message.copy")) { VeilClipboard.copy(InlineThreadReference.clipboardText(item.text, ids: item.threadRefs)) }
        if sent, let edit { Button(VeilLabels.string("message.edit_resend")) { edit(item) } }
        ForEach(["👍", "❤️", "😂"], id: \.self) { emoji in
            Button("team.chat.insert \(emoji)") { insert(emoji) }
        }
    }

    private func insert(_ emoji: String) {
        host.draft(for: store.threadID).text += emoji
        window.focusComposer()
    }

    private var accessory: some View {
        HStack(spacing: 2) {
            if sent {
                if !chat.grouping.hasNext { ChatStamp(ms: item.createdAtMs) }
                Button(action: reply) { Image(systemName: "arrowshape.turn.up.left") }
                    .help(Text("team.chat.reply"))
                    .accessibilityLabel(Text("team.chat.reply"))
            }
            Button { showingConvertToTask = true } label: { Image(systemName: "checklist") }
                .help(Text("chat.action.convert_to_task"))
                .accessibilityLabel(Text("chat.action.convert_to_task"))
        }
        .font(.system(size: 11.5, weight: .medium))
        .buttonStyle(MessageFooterIconButtonStyle())
    }
}
