import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// The left column: a top bar under the traffic lights, the icon rail and the
/// thread list. Resizable at its trailing edge.
struct LeftPane: View {
    @Environment(WindowModel.self) private var window
    @Environment(\.windowChrome) private var chrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let columns: WorkspaceColumns

    private var inDirectory: Bool { window.route.isChats || window.route == .members }

    var body: some View {
        @Bindable var window = window
        let showsList = window.showsSidebarList
        VStack(spacing: 0) {
            if showsList {
                HStack(spacing: 2) {
                    Color.clear.frame(width: max(0, chrome.leadingInset - 8), height: 1)
                    InspectorButton(icon: .leftPanel, help: "sidebar.toggle") { window.sidebarVisible = false }
                    Spacer(minLength: 0)
                    InspectorButton(icon: .back, help: "nav.back") { window.goBack() }.disabled(!window.canGoBack)
                    InspectorButton(icon: .forward, help: "nav.forward") { window.goForward() }.disabled(!window.canGoForward)
                }
                .padding(.horizontal, 8)
                .frame(height: chrome.barHeight)
                .background(WindowDragArea())
                .background(VeilTheme.sidebar)
            } else {
                WindowDragArea()
                    .frame(height: chrome.barHeight)
                    .background(inDirectory ? VeilTheme.chatSidebar : VeilTheme.background)
            }

            HStack(alignment: .top, spacing: 0) {
                Rail(selection: window.route.isConversation ? .defaultConversationRoute : window.route,
                     showsSeparator: showsList)
                    .equatable()
                    .zIndex(1)
                RetainedPane(width: showsList ? columns.sidebarWidth : nil) {
                    SidebarList().equatable()
                }
            }
            .background(inDirectory ? VeilTheme.chatSidebar : VeilTheme.sidebar)
        }
        .frame(width: VeilTheme.Metrics.railWidth + (showsList ? columns.sidebarWidth : 0))
        .clipped()
        .overlay(alignment: .trailing) {
            if showsList {
                ResizeHandle(
                    width: $window.sidebarWidth,
                    range: columns.sidebarRange,
                    resetsTo: VeilTheme.Metrics.sidebarDefaultWidth
                )
                .offset(x: 3)
            } else {
                Rectangle()
                    .fill(VeilTheme.separator)
                    .frame(width: 1)
                    .padding(.top, chrome.barHeight)
                    .allowsHitTesting(false)
            }
        }
        // The pane glides whenever the list shows or hides, whether a toggle or a
        // change of route moved it. A toggle also reflows the conversation beside
        // it, which MainView animates from the same state.
        .animation(WindowChrome.paneAnimation(reduceMotion: reduceMotion), value: showsList)
    }
}

// MARK: - Rail

enum NavigationSymbol {
    static let home = "house"
    static let threads = "square.stack.3d.up"
    static let chats = "bubble.left.and.bubble.right"
    static let members = "person.2"
    static let board = "rectangle.3.group"
    static let scheduled = "alarm"
    static let usage = "chart.bar"
    static let settings = "gearshape"
}

struct Rail: View, Equatable {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    // All thread IDs share the same rail selection. Keep badge scans out of
    // navigation within that destination.
    let selection: Route
    let showsSeparator: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selection == rhs.selection && lhs.showsSeparator == rhs.showsSeparator
    }

    var body: some View {
        let needsYouDot = host.shell.counts.needsYou > 0 || host.shell.threads.values.contains { $0.pendingRequests > 0 }
        let awaitingReviewDot = host.shell.awaitingReviewCount > 0
        VStack(spacing: 6) {
            // MAC-10: Home, Threads, Chats, Members, Board, Scheduled | divider | Agents, Usage, Skills, MCP | Settings, Personal menu
            RailButton(icon: .home,
                       help: "rail.home",
                       selected: selection == .home,
                       badge: needsYouDot) {
                window.go(.home)
            }
            .accessibilityIdentifier("rail.home")

            RailButton(icon: .threads,
                       help: "rail.threads",
                       selected: selection.isConversation) {
                window.showConversations()
            }
            .accessibilityIdentifier("rail.threads")

            if host.isConnected {
                let pendingChat = BoardColumn.activeChats(host.shell.threads.values, project: "")
                    .first { $0.pendingRequests > 0 && host.team.model.chatsByID[$0.id] != nil }
                RailButton(icon: .chats, help: "team.chats", selected: selection.isChats,
                           badge: pendingChat != nil || host.team.model.chatsByID.values.contains { chat in
                               !chat.muted && host.shell.threads[chat.id].map {
                                   TeamPlan.hasUnread($0, lastSeenAtMs: TeamSeen.shared.lastSeen(chat.id))
                               } == true
                           }) {
                    window.go(.chats(chatID: pendingChat?.id ?? window.lastChatID))
                }
                .accessibilityIdentifier("rail.chats")
                RailButton(icon: .members, help: "team.section.members", selected: selection == .members) {
                    window.go(.members)
                }
                .accessibilityIdentifier("rail.members")
            }

            RailButton(icon: .board,
                       help: "rail.board",
                       selected: selection == .board,
                       badge: awaitingReviewDot) {
                window.go(.board)
            }
            .accessibilityIdentifier("rail.board")

            RailButton(
                icon: .scheduled,
                help: "rail.scheduled",
                selected: selection == .scheduled,
                badge: host.schedules.activeRunningCount > 0
            ) {
                window.go(.scheduled)
            }
            .accessibilityIdentifier("rail.scheduled")

            Divider()
                .frame(width: 22)
                .padding(.vertical, 2)

            RailButton(icon: .agents, help: "rail.agents", selected: selection == .agents, badge: agentsNeedAttention) {
                window.go(.agents)
            }
            RailButton(icon: .usage, help: "usage.title", selected: selection == .usage) {
                window.go(.usage)
            }
            .accessibilityIdentifier("rail.usage")
            ForEach(AgentLibrarySection.allCases, id: \.self) { section in
                RailButton(icon: .library(section), help: section.title, selected: selection == .library(section)) {
                    window.go(.library(section))
                }
                .accessibilityIdentifier("rail.\(section.rawValue)")
            }
            Spacer(minLength: 12)
            SettingsLink {
                RailIcon.settings.view()
                    .frame(width: 36, height: 36)
                    .foregroundStyle(VeilTheme.secondaryText)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle(cornerRadius: 8))
            .help(Text("rail.settings"))
            .accessibilityLabel(Text("rail.settings"))
            PersonalMenuButton()
        }
        .padding(.top, 8)
        .padding(.bottom, 12)
        .frame(width: VeilTheme.Metrics.railWidth)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .overlay(alignment: .trailing) {
            if showsSeparator {
                Rectangle()
                    .fill(VeilTheme.separator)
                    .frame(width: 1)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
        }
    }

    private var agentsNeedAttention: Bool {
        host.shell.hasSnapshot && host.shell.providers.values.filter { !$0.isSynthetic }.allSatisfy { ![.ready, .updateAvailable, .cannotAutoUpdate].contains($0.state) }
    }
}

struct RailButton: View {
    let icon: RailIcon
    let help: LocalizedStringKey
    let selected: Bool
    var badge = false
    let action: () -> Void

    private var chatDestination: Bool {
        switch icon {
        case .chats, .members: true
        default: false
        }
    }

    var body: some View {
        Button(action: action) {
            icon.view(selected: selected)
                .frame(width: 36, height: 36)
                .foregroundStyle(selected ? (chatDestination ? VeilTheme.chatAccent : VeilTheme.primaryText) : VeilTheme.secondaryText)
                .background(selected ? (chatDestination ? VeilTheme.chatSelected : VeilTheme.rowSelected) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if badge { Circle().fill(VeilTheme.badge).frame(width: 7, height: 7).offset(x: -3, y: 3) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 8))
        .help(Text(help))
        .accessibilityLabel(Text(help))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Thread list

struct SidebarList: View, Equatable {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @State private var searching = false
    @State private var query = ""
    @State private var hits = [String: VPThreadSearchMatch]()
    @State private var matchedQuery = ""
    @State private var deletingProject: VPProject?
    @State private var renamingProject: ProjectSheetItem?
    @FocusState private var searchFocused: Bool
    @AppStorage("sidebar.filter") private var filterRaw = SidebarFilter.all.rawValue
    @AppStorage("sidebar.expanded.projects") private var expandedRaw = ""
    @AppStorage("sidebar.expanded.needsYou") private var needsYouExpanded = true
    private static let pageSize = 15
    /// Recent is a glance at the latest threads; keep it short (projects keep the larger page).
    private static let recentPageSize = 4
    @State private var projectLimits: [String: Int] = [:]
    @State private var recentLimit = Self.recentPageSize
    @AppStorage("sidebar.expanded.recent") private var recentExpanded = true

    private var filter: SidebarFilter { SidebarFilter(rawValue: filterRaw) ?? .all }

    // No inputs. Without this, its @AppStorage rebuilds the whole list every time the left pane updates.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { true }

    var body: some View {
        let plan = sidebarPlan
        VStack(alignment: .leading, spacing: 0) {
            header
            if searching {
                TextField(host.isConnected ? String(localized: "sidebar.search.all") : String(localized: "sidebar.search.placeholder"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                    .focused($searchFocused)
                    .onAppear { searchFocused = true }
                    .onExitCommand { closeSearch() }
                    .task(id: "\(host.isConnected)|\(query)") {
                        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard host.isConnected, !key.isEmpty, key.utf8.count <= 512 else {
                            hits = [:]
                            matchedQuery = ""
                            return
                        }
                        do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
                        let response: VPThreadSearchResponse? = await host.call(.threadSearch, VPThreadSearchRequest.with { $0.query = key })
                        guard !Task.isCancelled else { return }
                        hits = Dictionary((response?.matches ?? []).map { ($0.thread.id, $0) }, uniquingKeysWith: { a, _ in a })
                        matchedQuery = key
                    }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if filter != .all || !query.trimmingCharacters(in: .whitespaces).isEmpty {
                        filteredThreads(plan)
                    } else {
                        GettingStarted()
                        if !host.schedules.allTasks.isEmpty {
                            SidebarActionRow(
                                icon: .alarm,
                                title: "scheduled.title",
                                selected: false,
                                badge: host.schedules.activeCount
                            ) {
                                window.go(.scheduled)
                            }
                        }
                        needsYouSection(plan)
                        recentSection(plan)
                        projectsSection(plan)
                        SidebarClosedThreadsSection()
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.automatic)
            .modifier(SidebarThreadDrops { urls, threadID in
                host.enqueueDroppedURLs(urls, for: threadID)
                window.go(.thread(threadID))
            })
            if updatesAvailable > 0 {
                Divider()
                Button { window.go(.agents) } label: {
                    HStack(spacing: 8) {
                        InspectorGlyph(.update)
                            .foregroundStyle(VeilTheme.accent)
                        Text("sidebar.agents_update \(updatesAvailable)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 0)
                        InspectorGlyph(.forward, size: 14)
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .accessibilityIdentifier("sidebar.updates")
            }
        }
        .onChange(of: recentExpanded) { _, expanded in
            if !expanded { recentLimit = Self.recentPageSize }
        }
        .onChange(of: searching && !window.showsSidebarList) { _, hidden in
            if hidden { closeSearch() }
        }
        .alert(
            "sidebar.project.delete.title",
            isPresented: Binding(get: { deletingProject != nil }, set: { if !$0 { deletingProject = nil } }),
            presenting: deletingProject
        ) { project in
            Button("sidebar.project.delete", role: .destructive) {
                deletingProject = nil
                Task { await deleteProject(project) }
            }
            Button("setup.confirm.cancel", role: .cancel) {
                deletingProject = nil
            }
        } message: { project in
            let label = project.displayName(in: host.shell.projects)
            if project.rootPath.isEmpty {
                Text("sidebar.project.delete.message \(label)")
            } else {
                Text("sidebar.project.delete.message \(label)") + Text(verbatim: "\n\(project.rootPath)")
            }
        }
        .sheet(item: $renamingProject) { item in
            RenameProjectSheet(project: item.project).environment(host)
        }
    }

    /// Installs Veil can update by itself, counted by unique driver (ONB-05, story S12).
    private var updatesAvailable: Int {
        Set(host.shell.providers.values.filter { (!$0.availableVersion.isEmpty || $0.state == .updateAvailable) && !$0.isSynthetic }.map(\.driver)).count
    }

    private var header: some View {
        HStack(spacing: 2) {
            NewThreadRow()
            Button { window.showingHistoryImport = true } label: {
                ThreadHeaderIcon.importHistory
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .buttonStyle(HoverHighlightStyle())
            .help(Text("history.import.menu"))
            .accessibilityLabel(Text("history.import.menu"))
            .disabled(!host.isConnected)
            .accessibilityIdentifier("sidebar.importHistory")
            Menu {
                Picker(selection: $filterRaw) {
                    Text("sidebar.filter.all").tag(SidebarFilter.all.rawValue)
                    Text("sidebar.filter.needs_you").tag(SidebarFilter.needsYou.rawValue)
                    Text("sidebar.filter.running").tag(SidebarFilter.running.rawValue)
                } label: { EmptyView() }
                .pickerStyle(.inline)
            } label: {
                ThreadHeaderIcon.filter
                    .foregroundStyle(filter == .all ? VeilTheme.secondaryText : VeilTheme.accent)
                    .background(filter == .all ? Color.clear : VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .menuStyle(.button)
            .buttonStyle(HoverHighlightStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help(Text("sidebar.filter"))
            .accessibilityLabel(Text("sidebar.filter"))
            .accessibilityIdentifier("sidebar.filter")
            Button {
                if searching { closeSearch() } else { searching = true }
            } label: {
                ThreadHeaderIcon.search
                    .foregroundStyle(searching ? VeilTheme.primaryText : VeilTheme.secondaryText)
                    .background(searching ? VeilTheme.rowSelected : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(HoverHighlightStyle())
            .help(Text("sidebar.search"))
            .accessibilityLabel(Text("sidebar.search"))
            .accessibilityIdentifier("sidebar.search")
        }
        .padding(.horizontal, 8)
        .frame(height: 48)
    }

    // MARK: Sections

    @ViewBuilder private func filteredThreads(_ plan: SidebarPlan) -> some View {
        if filter != .all {
            SectionHeader(title: filter == .running ? "sidebar.filter.running" : "sidebar.filter.needs_you") {
                Text(verbatim: String(plan.visible.count))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
        if plan.visible.isEmpty {
            Text("sidebar.recent.no_match").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 10).padding(.vertical, 4)
        }
        ForEach(plan.visible, id: \.id) { thread in
            SidebarThreadRow(threadID: thread.id, indent: 0, fallback: thread)
            if let match = currentHits[thread.id], !match.excerpt.isEmpty {
                Button {
                    if host.shell.threads[thread.id] == nil {
                        _ = host.threadStore(for: thread.id, fallback: thread)
                    }
                    window.go(.thread(thread.id))
                } label: {
                    Text(verbatim: HiddenControlVisuals.visualize(match.excerpt))
                        .font(.caption).lineLimit(2).multilineTextAlignment(.leading)
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 36).padding(.trailing, 10).padding(.bottom, 5)
                }.buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private func needsYouSection(_ plan: SidebarPlan) -> some View {
        if !plan.waiting.isEmpty {
            SidebarActionRow(icon: .bell, title: "sidebar.needs_you", selected: false,
                             badge: Int(host.shell.counts.needsYou), disclosure: needsYouExpanded) {
                needsYouExpanded.toggle()
            }
            if needsYouExpanded {
                ForEach(plan.waiting, id: \.id) { thread in SidebarThreadRow(threadID: thread.id, indent: 16) }
            }
        }
    }

    @ViewBuilder private func projectsSection(_ plan: SidebarPlan) -> some View {
        SectionHeader(title: "sidebar.projects") {
            Button(action: addProject) {
                InspectorGlyph(.plus, size: 14).frame(width: 22, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())
            .foregroundStyle(VeilTheme.secondaryText)
            .help(Text("sidebar.add_project"))
        }
        let projects = VPProject.sidebarProjects(host.shell.projects)
        let expandedIDs = expandedProjects
        if projects.isEmpty {
            Text("sidebar.projects.empty").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText).padding(.horizontal, 10).padding(.vertical, 4)
        }
        ForEach(projects, id: \.project.id) { entry in
            let project = entry.project
            let projectRows = plan.projects[project.id] ?? .init()
            let expanded = expandedIDs.contains(project.id)
            SidebarProjectRow(project: project, label: entry.label, expanded: expanded, count: projectRows.count,
                              toggle: { toggle(project.id) },
                              onRename: { renamingProject = ProjectSheetItem(project: project) },
                              onDelete: { deletingProject = project })
            if expanded {
                if projectRows.rows.isEmpty {
                    Text("sidebar.project.no_threads").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                        .padding(.leading, 38).padding(.vertical, 4)
                }
                ForEach(projectRows.rows, id: \.id) { thread in SidebarThreadRow(threadID: thread.id, indent: 16) }
                if projectRows.rows.count < projectRows.count {
                    showMoreButton(indent: 16) {
                        projectLimits[project.id, default: Self.pageSize] += Self.pageSize
                    }
                }
            }
        }
    }

    @ViewBuilder private func recentSection(_ plan: SidebarPlan) -> some View {
        if plan.showsRecentSection {
            SectionHeader(title: "sidebar.recent", expanded: $recentExpanded) {
                if !recentExpanded, plan.recentCount > 0 {
                    Text(verbatim: "\(plan.recentCount)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
            }
            .accessibilityIdentifier("sidebar.recent")
            if recentExpanded {
                if plan.recent.isEmpty {
                    Text("sidebar.recent.empty")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
                let disambiguatedTitles = crossProjectDuplicateTitles(in: plan.recent)
                ForEach(plan.recent, id: \.id) { thread in
                    SidebarThreadRow(
                        threadID: thread.id,
                        indent: 0,
                        showProjectSubtitle: disambiguatedTitles.contains(VeilLabels.title(thread))
                    )
                }
                if plan.recent.count < plan.recentCount {
                    showMoreButton(indent: 0) { recentLimit += Self.recentPageSize }
                }
            }
        }
    }

    private func showMoreButton(indent: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("sidebar.show_more")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 36 + indent)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
    }

    private func crossProjectDuplicateTitles(in threads: [VPThreadSummary]) -> Set<String> {
        var firstProjectByTitle: [String: String] = [:]
        var duplicates: Set<String> = []
        for thread in threads {
            let title = VeilLabels.title(thread)
            if let firstProject = firstProjectByTitle[title] {
                if firstProject != thread.projectID {
                    duplicates.insert(title)
                }
            } else {
                firstProjectByTitle[title] = thread.projectID
            }
        }
        return duplicates
    }

    // MARK: Helpers

    private var currentHits: [String: VPThreadSearchMatch] {
        searching && !matchedQuery.isEmpty && matchedQuery == query.trimmingCharacters(in: .whitespacesAndNewlines) ? hits : [:]
    }

    private var sidebarPlan: SidebarPlan {
        var rows = host.shell.threads
        for (id, hit) in currentHits where rows[id] == nil { rows[id] = hit.thread }
        return SidebarPlan(threads: Array(rows.values), projects: Array(host.shell.projects.values),
                    query: query, filter: filter, expandedProjects: expandedProjects, searchMatches: Set(currentHits.keys),
                    recentLimit: recentExpanded ? recentLimit : 0, projectLimit: Self.pageSize,
                    projectLimits: projectLimits, selectedThread: window.selectedThread) { VeilLabels.title($0) }
    }

    private var expandedProjects: Set<String> { Set(expandedRaw.split(separator: ",").map(String.init)) }

    private func toggle(_ id: String) {
        var set = expandedProjects
        if set.remove(id) != nil {
            projectLimits[id] = nil
        } else {
            set.insert(id)
        }
        expandedRaw = set.sorted().joined(separator: ",")
    }

    private func closeSearch() {
        searching = false
        query = ""
    }

    private func addProject() {
        Task {
            if let id = await ProjectPicker.choose(host: host) {
                if !expandedProjects.contains(id) { toggle(id) }
                window.beginNewThread(projectID: id)
            }
        }
    }

    private func deleteProject(_ project: VPProject) async {
        guard await host.deleteProject(id: project.id) else { return }
        var set = expandedProjects
        if set.remove(project.id) != nil {
            expandedRaw = set.sorted().joined(separator: ",")
        }
    }
}

/// Reads navigation and the launch draft here, so typing a new thread leaves the list alone.
private struct NewThreadRow: View {
    @Environment(WindowModel.self) private var window

    var body: some View {
        SidebarActionRow(icon: .compose, title: "sidebar.new_thread",
                         selected: window.route.isConversation && window.selectedThread == nil
                            && window.launchDraft.effectiveIntent == .thread) {
            window.beginNewThread(projectID: nil)
        }
        .accessibilityIdentifier("sidebar.newThread")
    }
}

/// Lets the user pick a folder and registers it as a project (HOST-02).
@MainActor
enum ProjectPicker {
    static func choose(host: HostStore) async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "new.project.choose")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return await host.addProject(path: url.path)
    }
}

struct SectionHeader<Accessory: View>: View {
    let title: LocalizedStringKey
    var expanded: Binding<Bool>?
    @ViewBuilder let accessory: Accessory

    init(
        title: LocalizedStringKey,
        expanded: Binding<Bool>? = nil,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.title = title
        self.expanded = expanded
        self.accessory = accessory()
    }

    var body: some View {
        Group {
            if let expanded {
                Button {
                    expanded.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Text(title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .accessibilityAddTraits(.isHeader)
                        InspectorGlyph(.forward, size: 14)
                            .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .accessibilityHidden(true)
                        Spacer(minLength: 0)
                        accessory
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle(cornerRadius: VeilTheme.Metrics.rowRadius))
            } else {
                HStack {
                    Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(VeilTheme.secondaryText)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    accessory
                }
                .frame(height: 24)
                .padding(.leading, 10)
                .padding(.trailing, 4)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 2)
    }
}

struct SidebarActionRow: View {
    let icon: InspectorGlyph.Symbol
    let title: LocalizedStringKey
    let selected: Bool
    var badge = 0
    var disclosure: Bool?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                InspectorGlyph(icon).frame(width: 18).foregroundStyle(VeilTheme.secondaryText)
                Text(title).font(.system(size: 13)).foregroundStyle(VeilTheme.primaryText).lineLimit(1)
                if let disclosure {
                    InspectorGlyph(.forward, size: 14)
                        .rotationEffect(.degrees(disclosure ? 90 : 0))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                Spacer(minLength: 0)
                if badge > 0 { CountBadge(count: badge) }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(selected ? VeilTheme.rowSelected : (hovering ? VeilTheme.rowHover : Color.clear),
                        in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct SidebarProjectRow: View {
    @Environment(WindowModel.self) private var window
    let project: VPProject
    let label: String
    let expanded: Bool
    let count: Int
    let toggle: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        let tooltip = project.rootPath.isEmpty ? label : project.rootPath
        let accessibilityText = project.rootPath.isEmpty ? label : "\(label), \(project.rootPath)"
        Button(action: toggle) {
            HStack(spacing: 8) {
                InspectorGlyph(.folder, filled: expanded)
                    .frame(width: 18)
                    .foregroundStyle(VeilTheme.secondaryText)
                Text(verbatim: label).font(.system(size: 13)).foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if hovering {
                    Button { window.beginNewThread(projectID: project.id) } label: {
                        InspectorGlyph(.compose, size: 14).frame(width: 20, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(VeilTheme.secondaryText)
                    .help(Text("sidebar.project.new_thread"))
                } else if !expanded, count > 0 {
                    Text(verbatim: "\(count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(VeilTheme.tertiaryText)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(hovering ? VeilTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(Text(verbatim: tooltip))
        .accessibilityLabel(Text(verbatim: accessibilityText))
        .contextMenu {
            Button("sidebar.project.new_thread") { window.beginNewThread(projectID: project.id) }
            Button("sidebar.project.rename", action: onRename)
            Button("sidebar.project.reveal") { Finder.reveal(project.rootPath) }
            Divider()
            Button("sidebar.project.delete", role: .destructive, action: onDelete)
        }
    }
}

/// The right-hand status mark of a row: work in progress, attention, or a count.
struct ThreadIndicator: View {
    let thread: VPThreadSummary

    var body: some View {
        if thread.pendingRequests > 0 {
            CountBadge(count: Int(thread.pendingRequests))
        } else {
            switch thread.status {
            case .starting, .running:
                ProgressView().controlSize(.mini).scaleEffect(0.8)
            case .queued, .preparing:
                InspectorGlyph(.clock, size: 12).foregroundStyle(VeilTheme.tertiaryText)
            case .failed, .limited:
                Circle().fill(VeilTheme.danger).frame(width: 6, height: 6)
            case .cannotRun, .interrupted, .waitingApproval, .waitingAnswer, .waitingGate:
                Circle().fill(VeilTheme.warning).frame(width: 6, height: 6)
            case .waitingHandback:
                Circle().fill(VeilTheme.badge).frame(width: 6, height: 6)
            default:
                EmptyView()
            }
        }
    }
}

struct CountBadge: View {
    let count: Int

    var body: some View {
        Text(verbatim: "\(count)")
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 17, minHeight: 17)
            .background(VeilTheme.badge, in: Capsule())
    }
}

/// Pin, done, later, task controls and archive, shared by the row menu and the top bar (THR-18, THR-19, THR-22).
struct ThreadActions: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    var showWorkspace: (() -> Void)? = nil
    /// A team chat cannot be forked, scheduled or promoted; the chats page manages it.
    private var chat: Bool { TeamPlan.isChat(thread) }
    private var isTaskThread: Bool { !thread.taskID.isEmpty }
    private var activeTask: VPTaskSummary? { isTaskThread ? host.shell.tasks[thread.taskID] : nil }
    private var isTaskTerminal: Bool {
        guard isTaskThread else { return false }
        if let activeTask { return activeTask.stage == .done || activeTask.stage == .cancelled }
        return thread.lifecycle == .done || thread.lifecycle == .archived
    }

    var body: some View {
        if thread.pinned {
            Button("thread.action.unpin", systemImage: "pin.slash") {
                Task { await host.setLifecycle(thread: thread.id, pinned: false, fallbackSummary: thread) }
            }
            .keyboardShortcut("p", modifiers: [])
        } else {
            Button("thread.action.pin", systemImage: "pin") {
                Task { await host.setLifecycle(thread: thread.id, pinned: true, fallbackSummary: thread) }
            }
            .keyboardShortcut("p", modifiers: [])
        }
        if !chat {
            Button("thread.action.rename", systemImage: "pencil") {
                window.renamingThread = .init(thread: thread)
            }
            .keyboardShortcut("r", modifiers: [])
        }
        if thread.canTrackAsTask {
            Button("thread.action.convert_to_task", systemImage: "checklist") {
                window.convertingThreadToTask = .init(thread: thread)
            }
        }
        if isTaskThread {
            Divider()
            Button("task.action.details", systemImage: "doc.text") { window.presentedTaskID = thread.taskID }
            if !isTaskTerminal {
                Button("task.action.cancel", systemImage: "xmark.circle") { Task { _ = await host.cancelTask(id: thread.taskID) } }
            }
            Button("task.action.untrack", systemImage: "bookmark.slash") { Task { _ = await host.untrackTask(id: thread.taskID) } }
            if isTaskTerminal {
                Button("task.action.archive", systemImage: "archivebox") { Task { _ = await host.archiveTask(id: thread.taskID) } }
            }
        } else {
            if thread.lifecycle != .active {
                Button("thread.action.reopen", systemImage: "arrow.uturn.backward") {
                    Task { await host.setLifecycle(thread: thread.id, lifecycle: .active, fallbackSummary: thread) }
                }
            }
            if !chat, thread.lifecycle != .done {
                Button("thread.action.done", systemImage: "checkmark.circle") { Task { await host.setLifecycle(thread: thread.id, lifecycle: .done, fallbackSummary: thread) } }
            }
            if !chat, thread.lifecycle != .later {
                Button("thread.action.later", systemImage: "clock") { Task { await host.setLifecycle(thread: thread.id, lifecycle: .later, fallbackSummary: thread) } }
            }
        }
        if !chat && host.canFork(thread) {
            Button("thread.action.fork", systemImage: "arrow.triangle.branch") {
                Task {
                    if let newID = await host.forkThread(sourceThreadID: thread.id), !newID.isEmpty {
                        window.go(.thread(newID))
                    }
                }
            }
        }
        if !chat {
            Button("thread.action.schedule", systemImage: "calendar.badge.clock") {
                window.scheduledTaskEditor = .create(
                    threadID: thread.id,
                    projectID: thread.projectID.isEmpty ? nil : thread.projectID,
                    presetName: thread.title
                )
            }
        }
        if thread.canPromoteWorkspace {
            Button("thread.action.promote", systemImage: "arrow.up.right.square") { Task { await host.promote(thread: thread.id) } }
        }
        Divider()
        if let showWorkspace {
            Button("panel.workspace", systemImage: "folder", action: showWorkspace)
                .accessibilityIdentifier("thread.workspace")
        } else if !thread.workspacePath.isEmpty {
            Button("topbar.reveal_workspace", systemImage: "folder") { Finder.reveal(thread.workspacePath) }
        }
        Button("topbar.copy_id", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(thread.id, forType: .string)
        }
        if !chat, !isTaskThread, thread.lifecycle != .archived {
            Divider()
            Button("thread.action.archive", systemImage: "archivebox") {
                Task { await host.setLifecycle(thread: thread.id, lifecycle: .archived, fallbackSummary: thread) }
            }
            .keyboardShortcut("a", modifiers: [])
        }
    }
}

enum Finder {
    /// Shows a local path in Finder, if it exists on this Mac.
    static func reveal(_ path: String) {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Opens a directory in the system's Terminal. This is explicitly external:
    /// it is not presented as Veil's host-owned integrated terminal (WS-06).
    static func openInTerminal(_ path: String) {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", "Terminal", path]
        try? process.run()
    }
}

private enum ThreadHeaderIcon: View {
    case importHistory, filter, search

    var body: some View {
        Path { path in
            switch self {
            case .importHistory:
                path.move(to: CGPoint(x: 4, y: 4.5))
                path.addQuadCurve(to: CGPoint(x: 6.5, y: 2), control: CGPoint(x: 4, y: 2))
                path.addLine(to: CGPoint(x: 12.5, y: 2))
                path.addQuadCurve(to: CGPoint(x: 15, y: 4.5), control: CGPoint(x: 15, y: 2))
                path.addLine(to: CGPoint(x: 15, y: 9.5))
                path.addQuadCurve(to: CGPoint(x: 12.5, y: 12), control: CGPoint(x: 15, y: 12))
                path.addLine(to: CGPoint(x: 12.5, y: 14.5))
                path.addLine(to: CGPoint(x: 9.5, y: 12))
                path.addLine(to: CGPoint(x: 6.5, y: 12))
                path.addQuadCurve(to: CGPoint(x: 4, y: 9.5), control: CGPoint(x: 4, y: 12))

                path.move(to: CGPoint(x: 1, y: 7))
                path.addLine(to: CGPoint(x: 10, y: 7))
                path.move(to: CGPoint(x: 7.5, y: 4.5))
                path.addLine(to: CGPoint(x: 10, y: 7))
                path.addLine(to: CGPoint(x: 7.5, y: 9.5))
            case .filter:
                path.move(to: CGPoint(x: 1.5, y: 4))
                path.addLine(to: CGPoint(x: 14.5, y: 4))
                path.move(to: CGPoint(x: 4, y: 8))
                path.addLine(to: CGPoint(x: 12, y: 8))
                path.move(to: CGPoint(x: 6.5, y: 12))
                path.addLine(to: CGPoint(x: 9.5, y: 12))
            case .search:
                path.addEllipse(in: CGRect(x: 1.5, y: 1.5, width: 10.5, height: 10.5))
                path.move(to: CGPoint(x: 10.5, y: 10.5))
                path.addLine(to: CGPoint(x: 14.5, y: 14.5))
            }
        }
        .stroke(style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
        .frame(width: 16, height: 16)
        .frame(width: 28, height: 26)
        .contentShape(Rectangle())
    }
}
