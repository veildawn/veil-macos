import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

@MainActor @Observable
private final class ChatListSearch {
    struct Sections {
        var groups = true
        var directs = true
    }

    var query = "" {
        didSet {
            if oldValue.trimmingCharacters(in: .whitespacesAndNewlines) != needle {
                highlightedID = nil
                sections = Sections()
            }
        }
    }
    var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var highlightedID: String?
    var sections = Sections()
}

/// A conversation list, independent of the global member directory.
struct TeamSidebar: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let selectedChatID: String?
    var startChat: () -> Void
    var showSheet: (TeamSheet) -> Void
    var resetChat: (VPTeamChat) -> Void
    var deleteChat: (VPTeamChat) -> Void

    private enum Target: Hashable { case top }
    @State private var search = ChatListSearch()
    @State private var expanded = ChatListSearch.Sections()

    private var directory: TeamPlan.ChatDirectory {
        let team = host.team.model
        return host.shell.chatDirectory(in: team).matching(search.needle, in: team)
    }

    var body: some View {
        @Bindable var search = search
        let filter = search.needle
        let rows = directory
        let open = filter.isEmpty ? $expanded : $search.sections
        VStack(alignment: .leading, spacing: 0) {
            TopBar { EmptyView() } trailing: { EmptyView() }
            DirectoryHeader(title: "team.chats", search: "team.search.chats", add: "team.chats.start",
                            addIcon: "plus.bubble", query: $search.query,
                            move: { navigate($0, rows: rows, filter: filter) },
                            submit: { _ = navigate(0, rows: rows, filter: filter) }) {
                if host.team.model.membersByID.isEmpty { window.go(.members) } else { startChat() }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        section("team.section.groups", ids: rows.groups, isOpen: open.groups)
                        section("team.section.direct", ids: rows.directs, isOpen: open.directs, separated: !rows.groups.isEmpty)
                        if rows.groups.isEmpty && rows.directs.isEmpty && !filter.isEmpty {
                            Text("team.search.empty").font(.callout).foregroundStyle(VeilTheme.chatInk).padding()
                        }
                    }
                    .id(Target.top)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 12)
                    .modifier(SidebarSelectionReveal(proxy: proxy, selectedID: {
                        filter.isEmpty ? selectedChatID : search.highlightedID
                    }) { id in
                        if open.groups.wrappedValue, let index = rows.groups.firstIndex(of: id) { return .result(index) }
                        guard open.directs.wrappedValue else { return nil }
                        let offset = open.groups.wrappedValue ? rows.groups.count : 0
                        return rows.directs.firstIndex(of: id).map { .result(offset + $0) }
                    })
                }
                .onChange(of: selectedChatID) { _, id in
                    if !filter.isEmpty, let id { proxy.scrollTo(id) }
                    if search.highlightedID != id { search.highlightedID = nil }
                }
                .onChange(of: filter) { _, text in
                    if text.isEmpty, let id = selectedChatID {
                        proxy.scrollTo(id)
                    } else if search.highlightedID == nil {
                        // A direct scroll here can be undone by SwiftUI preserving
                        // the old visible chat when the results shrink.
                        Task { @MainActor in
                            guard search.needle == text, search.highlightedID == nil else { return }
                            proxy.scrollTo(Target.top, anchor: .top)
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
        .background(VeilTheme.chatSidebar)
        .overlay(alignment: .trailing) { Divider() }
    }

    // A key can arrive before the last edit has reached the list body.
    // Use the same group-first order that is visible in the search results.
    private func navigate(_ step: Int, rows: TeamPlan.ChatDirectory, filter: String) -> KeyPress.Result {
        guard !search.needle.isEmpty, !window.hasMarkedText else { return .ignored }
        let current = filter == search.needle ? rows : directory
        let ids = (search.sections.groups ? current.groups : []) + (search.sections.directs ? current.directs : [])
        guard !ids.isEmpty else { return .ignored }
        let index = search.highlightedID.flatMap { ids.firstIndex(of: $0) }
        let next = index.map { min(ids.count - 1, max(0, $0 + step)) } ?? (step < 0 ? ids.count - 1 : 0)
        let id = ids[next]
        if step == 0 {
            guard host.team.chat(id: id) != nil else { return .ignored }
            window.go(.chats(chatID: id))
        }
        search.highlightedID = id
        return .handled
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, ids: [String], isOpen: Binding<Bool>, separated: Bool = false) -> some View {
        if !ids.isEmpty {
            Button {
                isOpen.wrappedValue.toggle()
                if !isOpen.wrappedValue, let id = search.highlightedID, ids.contains(id) { search.highlightedID = nil }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isOpen.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .medium)).frame(width: 10)
                    Text(title).font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(VeilTheme.chatInk)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, separated ? 12 : 0)
            if isOpen.wrappedValue {
                // Keep headers out of the height estimate. One child per ID
                // lets a jump to the last chat skip all preceding row bodies.
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(ids, id: \.self) { id in
                        ZStack {
                            ChatDirectoryButton(id: id, selected: id == selectedChatID, highlighted: id == search.highlightedID,
                                                showSheet: showSheet, resetChat: resetChat, deleteChat: deleteChat)
                        }
                    }
                }
            }
        }
    }
}

private struct ChatDirectoryButton: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let id: String
    let selected: Bool
    let highlighted: Bool
    let showSheet: (TeamSheet) -> Void
    let resetChat: (VPTeamChat) -> Void
    let deleteChat: (VPTeamChat) -> Void

    var body: some View {
        if let chat = host.team.chat(id: id) {
            let row = host.shell.chatRow(chat) { TeamSeen.shared[$0] }
            Button { window.go(.chats(chatID: id)) } label: {
                ChatListLabel(row: row, selected: selected).equatable()
            }
            .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
            .overlay {
                if highlighted {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(VeilTheme.chatAccent, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityIdentifier("team.chat.\(id)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu { actions(row) }
        }
    }

    @ViewBuilder private func actions(_ row: TeamPlan.ChatRow) -> some View {
        if let thread = row.thread {
            Button(thread.pinned ? "team.action.unpin" : "team.action.pin") {
                Task { await host.setLifecycle(thread: thread.id, pinned: !thread.pinned, fallbackSummary: thread) }
            }
        }
        Button(row.chat.muted ? "team.action.unmute" : "team.action.mute") {
            var next = row.chat
            next.muted.toggle()
            Task { _ = await host.update(chat: next) }
        }
        Divider()
        if row.chat.kind == .group {
            Button("team.action.group_settings") { showSheet(.groupSettings(row.chat)) }
        }
        Button("team.action.reset") { resetChat(row.chat) }
        Divider()
        Button("team.action.delete_chat", role: .destructive) { deleteChat(row.chat) }
    }
}

private struct ChatListLabel: View, Equatable {
    @Environment(HostStore.self) private var host
    let row: TeamPlan.ChatRow
    let selected: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selected == rhs.selected && lhs.row == rhs.row
    }

    private var member: VPTeamMember? { host.team.member(id: row.chat.memberID) }
    /// The host keeps each chat's latest message, so a row reads no timeline.
    private var current: TeamPlan.Preview? { TeamPlan.preview(of: row.chat) }

    private var subtitle: String {
        if row.presence != .needsYou, let label = row.taskActivity.progressLabel,
           row.taskActivity.attention > 0 || row.taskActivity.active > 0 {
            return label
        }
        switch row.presence {
        case .needsYou: return String(localized: "team.status.needs_you")
        case .working where !selected: return String(localized: "team.status.working")
        case .idle, .working: break
        }
        if let current {
            let name = current.memberID.map { host.team.name(ofMember: $0) } ?? String(localized: "team.chat.you")
            return name.isEmpty ? current.text : String(localized: "team.chat.preview \(name) \(current.text)")
        }
        return member?.duty ?? String(localized: "team.member_count \(row.chat.memberIds.count + 1)")
    }

    var body: some View {
        HStack(spacing: 10) {
            avatar.frame(width: 39)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(verbatim: member?.name ?? row.chat.title)
                        .font(.system(size: 13.5, weight: row.unread ? .semibold : .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    if row.pinned { Image(systemName: "pin.fill").font(.caption2) }
                    if row.chat.muted { Image(systemName: "bell.slash").font(.caption2) }
                    Spacer(minLength: 2)
                    ChatStamp(ms: current?.atMs ?? row.activityMs, compact: true)
                        .fixedSize()
                }
                HStack(spacing: 5) {
                    Text(verbatim: subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(row.presence == .needsYou || row.taskActivity.attention > 0 ? VeilTheme.warning :
                            row.taskActivity.active > 0 || (!selected && row.presence == .working) ? VeilTheme.chatAccent : row.unread ? VeilTheme.primaryText : VeilTheme.chatInk)
                    Spacer(minLength: 0)
                    if row.unread && !selected {
                        Circle().fill(row.chat.muted ? VeilTheme.chatInk : VeilTheme.chatAccent)
                            .frame(width: 9, height: 9).accessibilityLabel(Text("team.unread"))
                    }
                }
            }
            .lineLimit(1)
            .foregroundStyle(VeilTheme.chatInk)
        }
        .padding(.leading, 7)
        .padding(.trailing, 11)
        .frame(height: 54)
        .background(selected ? VeilTheme.chatSelected : .clear, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }

    @ViewBuilder private var avatar: some View {
        if let member {
            MemberAvatarView(member.author, size: 32, active: row.presence == .working)
        } else {
            ChatGroupAvatar(chat: row.chat, size: 39, activeID: row.presence == .working ? row.thread?.memberID : nil)
        }
    }
}

struct ChatGroupAvatar: View {
    @Environment(HostStore.self) private var host
    let chat: VPTeamChat
    let size: CGFloat
    var activeID: String? = nil

    var body: some View {
        let roster = Array(chat.memberIds.lazy.compactMap { host.team.member(id: $0) }.prefix(2))
        if roster.isEmpty {
            GroupAvatar(size: size)
        } else {
            let diameter = roster.count == 1 ? size : size * 0.7
            HStack(spacing: -size * 0.4) {
                ForEach(roster, id: \.id) { member in
                    MemberAvatarView(member.author, size: diameter * 0.82, active: activeID == member.id)
                        .frame(width: diameter, height: diameter)
                        .background(VeilTheme.background, in: Circle())
                }
            }
        }
    }
}

struct GroupAvatar: View {
    let size: CGFloat
    var body: some View {
        Image(systemName: "number")
            .font(.system(size: size * 0.39, weight: .regular))
            .foregroundStyle(VeilTheme.chatInk)
            .frame(width: size, height: size)
            .background(VeilTheme.chatReceived, in: Circle())
            .accessibilityHidden(true)
    }
}

struct ChatStamp: View {
    let ms: Int64
    var compact = false

    var body: some View {
        if ms > 0 {
            let date = Date(timeIntervalSince1970: Double(ms) / 1000)
            Text(verbatim: stamp(date))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(VeilTheme.chatInk)
                .help(Text(date, format: .dateTime.month().day().hour().minute()))
        }
    }

    private func stamp(_ date: Date) -> String {
        if !compact || Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDate(date, equalTo: Date(), toGranularity: .weekOfYear) { return date.formatted(.dateTime.weekday(.abbreviated)) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

struct DirectoryHeader: View {
    @Environment(WindowModel.self) private var window
    let title: LocalizedStringKey
    let search: LocalizedStringKey
    let add: LocalizedStringKey
    let addIcon: String
    @Binding var query: String
    var move: ((Int) -> KeyPress.Result)?
    var submit: (() -> Void)?
    let action: () -> Void
    @State private var searching = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                circleButton("magnifyingglass", search, active: searching) {
                    searching.toggle()
                    if !searching { query = "" }
                }
                circleButton(addIcon, add, action: action)
            }
            .frame(height: 56)
            if searching {
                DirectorySearch(text: $query, title: search)
                    .padding(.bottom, 10)
                    .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                        guard let move, !window.hasMarkedText,
                              key.modifiers.intersection([.option, .command, .shift, .control]).isEmpty else { return .ignored }
                        return move(key.key == .upArrow ? -1 : 1)
                    }
                    .onSubmit { if !window.hasMarkedText { submit?() } }
                    .onExitCommand {
                        guard !window.hasMarkedText else { return }
                        query = ""
                        searching = false
                    }
            }
        }
        .padding(.horizontal, 15)
    }

    private func circleButton(_ symbol: String, _ label: LocalizedStringKey, active: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(active ? VeilTheme.chatAccent : VeilTheme.chatInk)
                .frame(width: 33, height: 33)
                .background(active ? VeilTheme.chatSelected : VeilTheme.background, in: Circle())
                .overlay(Circle().strokeBorder(VeilTheme.border))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(Text(label))
        .accessibilityLabel(Text(label))
    }
}

struct DirectorySearch: View {
    @Binding var text: String
    let title: LocalizedStringKey
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(VeilTheme.chatInk)
            TextField(title, text: $text).textFieldStyle(.plain).focused($focused)
            if !text.isEmpty {
                Button { text = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("picker.search.clear"))
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(VeilTheme.chatReceived, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onAppear { focused = true }
    }
}
