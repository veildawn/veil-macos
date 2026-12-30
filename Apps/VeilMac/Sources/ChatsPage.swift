import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// When the user last looked at each chat (MA-50). Kept on this Mac only:
/// whether a chat has news is for this user, on this device.
@MainActor @Observable
final class TeamSeen {
    static let shared = TeamSeen()
    private static let storageKey = "team.lastSeen"
    @ObservationIgnored private var seen: [String: Double]
    private let defaults = UserDefaults.standard

    private init() {
        seen = defaults.dictionary(forKey: Self.storageKey) as? [String: Double] ?? [:]
    }

    // A row observes only its own receipt. The rail can read all receipts
    // with one subscription, even when every conversation is up to date.
    subscript(_ chatID: String) -> Int64 {
        access(keyPath: \.[chatID])
        return Self.milliseconds(seen[chatID])
    }

    var snapshot: (String) -> Int64 {
        access(keyPath: \.snapshot)
        return { [seen] in Self.milliseconds(seen[$0]) }
    }

    private static func milliseconds(_ seconds: Double?) -> Int64 {
        Int64(((seconds ?? 0) * 1000).rounded())
    }

    func markSeen(_ chatID: String, through completion: Int64) {
        guard completion > self[chatID] else { return }
        withMutation(keyPath: \.snapshot) {
            withMutation(keyPath: \.[chatID]) {
                seen[chatID] = Double(completion) / 1000
            }
        }
        defaults.set(seen, forKey: Self.storageKey)
    }
}

/// MA-50. Only conversations live here. A task displaces the inspector so it
/// never competes with the message column at the minimum window width.
struct ChatsPage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let chatID: String?
    @State private var notes = TeamNoteSessions()
    @State private var memberEditor: MemberEditorTarget?
    @State private var sheet: TeamSheet?
    @State private var resetting: VPTeamChat?
    @State private var deletingChat: VPTeamChat?
    @State private var choosing = false

    private func openTask(_ threadID: String) {
        guard let thread = host.shell[thread: threadID] else { return }
        if !thread.parentThreadID.isEmpty {
            window.chatTasks[thread.parentThreadID] = threadID
        } else if let task = host.shell.task(forThread: threadID), task.hasSource, !task.source.chatID.isEmpty {
            window.chatTasks[task.source.chatID] = threadID
        } else if let chatID = host.team.model.selectedChat(id: chatID)?.id {
            window.chatTasks[chatID] = threadID
        }
    }

    var body: some View {
        let chat = host.team.model.selectedChat(id: chatID)
        VStack(spacing: 0) {
            if let chat {
                workspace(chat)
            } else {
                TeamWelcomePage(title: "team.chats", symbol: NavigationSymbol.chats) {
                    ChatWelcome(startDirect: { choosing = true }, startGroup: { sheet = .newGroup })
                }
            }
        }
        .background(VeilTheme.background)
        .onChange(of: chat?.id, initial: true) {
            if let chat { window.lastChatID = chat.id }
        }
        .sheet(isPresented: $choosing) { NewChatPicker() }
        .sheet(item: $memberEditor) { MemberEditor(target: $0, members: host.team.members) }
        .sheet(item: $sheet) { TeamSheetView(target: $0) }
        .confirmationDialog("team.reset.title", isPresented: Binding(get: { resetting != nil }, set: { if !$0 { resetting = nil } }),
                            titleVisibility: .visible) {
            Button("team.reset.confirm") {
                guard let chat = resetting else { return }
                Task { _ = await host.reset(chatID: chat.id) }
            }
        } message: {
            Text("team.reset.message")
        }
        .confirmationDialog("team.chat.delete.title", isPresented: Binding(get: { deletingChat != nil }, set: { if !$0 { deletingChat = nil } }),
                            titleVisibility: .visible) {
            Button("team.chat.delete.confirm", role: .destructive) {
                guard let deleted = deletingChat else { return }
                Task {
                    if await host.delete(chatID: deleted.id), chat?.id == deleted.id { window.go(.chats(chatID: nil)) }
                }
            }
        } message: {
            Text("team.chat.delete.message")
        }
    }

    private func workspace(_ chat: VPTeamChat) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let taskID = host.shell.visibleTask(window.chatTasks[chat.id], in: chat.id)
            let split = taskID != nil
            let preferredListWidth = min(280, max(226, width * 0.226))
            let panelVisible = window.chatPanels[chat.id] ?? defaultPanelVisible(chat, width: width)
            let detailsWidth = !split && panelVisible ? min(360, max(300, width * 0.288)) : 0
            // Keep the conversation readable when the inspector opens in a compact window.
            let hideList = split ? width < 1050 : detailsWidth > 0 && width - detailsWidth - preferredListWidth < 365
            let listWidth = hideList ? 0 : preferredListWidth
            let available = width - listWidth - detailsWidth
            let columns = WorkspaceColumns(width: split ? available / 2 : available, sidebar: nil, inspector: .hidden)
            HStack(spacing: 0) {
                if listWidth > 0 {
                    TeamSidebar(selectedChatID: chat.id, startChat: { choosing = true }, showSheet: { sheet = $0 },
                                resetChat: { resetting = $0 }, deleteChat: { deletingChat = $0 })
                        .frame(width: listWidth)
                }
                if let taskID {
                    HSplitView {
                        conversation(chat, columns: columns, panelVisible: panelVisible, showsNavigation: hideList)
                            .frame(minWidth: 365)
                        TeamTaskPane(threadID: taskID, columns: columns, selectTask: openTask, close: { window.chatTasks[chat.id] = nil })
                            .frame(minWidth: 360, idealWidth: 490, maxWidth: 720)
                    }
                } else {
                    conversation(chat, columns: columns, panelVisible: panelVisible, showsNavigation: hideList)
                    if detailsWidth > 0 {
                        TeamRightPanel(chat: chat, notes: notes, editMember: { memberEditor = .edit($0) },
                                       showSettings: { sheet = .groupSettings(chat) },
                                       editRule: { sheet = .rule(chat: chat, target: $0) }, openTask: openTask,
                                       closePanel: { window.chatPanels[chat.id] = false })
                            .frame(width: detailsWidth)
                            .overlay(alignment: .leading) { Divider() }
                    }
                }
            }
        }
    }

    private func defaultPanelVisible(_ chat: VPTeamChat, width: CGFloat) -> Bool {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "VeilTeamTab") != nil { return true }
        #endif
        return width >= 1050 && (
            !host.shell.tasks(forChat: chat.id).isEmpty ||
            host.shell.hasTaskThreads(forChat: chat.id)
        )
    }

    private func conversation(_ chat: VPTeamChat, columns: WorkspaceColumns, panelVisible: Bool, showsNavigation: Bool) -> some View {
        let taskID = host.shell.visibleTask(window.chatTasks[chat.id], in: chat.id)
        return VStack(spacing: 0) {
            ChatHeader(chat: chat, showsNavigation: showsNavigation, showsDetails: panelVisible && taskID == nil) {
                if taskID != nil {
                    window.chatTasks[chat.id] = nil
                    window.chatPanels[chat.id] = true
                } else {
                    window.chatPanels[chat.id] = !panelVisible
                }
            }
            if host.isConnected, host.shell.hasSnapshot, !host.shell[containsThread: chat.id] {
                Button("thread.action.reopen") {
                    Task { await host.setLifecycle(thread: chat.id, lifecycle: .active, recordUndo: false) }
                }
            }
            ThreadPages(selection: chat.id) { store in
                if let item = store.threadID == chat.id ? chat : host.team.chat(id: store.threadID) {
                    ThreadPage(store: store, columns: columns, chat: item, openTask: openTask)
                }
            }
        }
    }
}

extension WindowModel {
    func openChat(with member: VPTeamMember, host: HostStore) async {
        if let chat = host.team.model.directChat(memberID: member.id) {
            go(.chats(chatID: chat.id))
        } else if let result = await host.openDirectChat(memberID: member.id) {
            go(.chats(chatID: result.threadID))
        }
    }
}

private struct NewChatPicker: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @State private var makingGroup = false
    @State private var query = ""
    @State private var opening = false

    var body: some View {
        if makingGroup {
            GroupEditor(chat: nil)
        } else {
            directory
        }
    }

    private var directory: some View {
        VStack(spacing: 14) {
            HStack {
                Text("team.chats.start").font(.title3.weight(.semibold))
                Spacer()
                ChromeButton("xmark", help: "orchestration.cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            DirectorySearch(text: $query, title: "team.search.members")
            Button { makingGroup = true } label: {
                Label("team.action.new_group", systemImage: "person.2.badge.plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(VeilTheme.chatAccent)
            Divider()
            let matches = host.team.members.filter { $0.matches(query) }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(matches, id: \.id) { member in
                        Button {
                            opening = true
                            Task {
                                await window.openChat(with: member, host: host)
                                dismiss()
                            }
                        } label: {
                            MemberLine(member: member, status: host.memberStatus(member))
                        }
                        .buttonStyle(HoverHighlightStyle(cornerRadius: 6))
                    }
                }
            }
            .overlay {
                if matches.isEmpty {
                    TeamPanelEmpty(artwork: .memberSearchEmpty, message: "team.search.empty")
                }
            }
        }
        .padding(20)
        .frame(width: 390, height: 450)
        .disabled(opening)
    }
}
