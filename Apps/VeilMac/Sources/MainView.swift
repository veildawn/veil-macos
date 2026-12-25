import CoreSpotlight
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// The main window, laid out like the Codex desktop app: icon rail and thread
/// list on the left, the conversation in the middle, cards on the right. The
/// title bar is hidden; each column draws its own bar beside the traffic lights.
struct MainView: View {
    private static let launchDraftStorageSceneKey = "launch.draft.storage_key"

    @Environment(HostStore.self) private var host
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SceneStorage(MainView.launchDraftStorageSceneKey) private var launchDraftStorageKey = ""
    @State private var window = WindowModel()
    @State private var chrome = WindowChrome()
    @State private var showOnboarding = false
    @AppStorage("guide.version") private var seenVersion = ""

    var body: some View {
        presentedContent
            // The workspace and its overlays share this window's navigation state.
            .environment(window)
            // Menu commands act on the key window; a notification click on the
            // frontmost one. Other windows stay where they are (MAC-01).
            .onReceive(NotificationCenter.default.publisher(for: .veilShowHome)) { _ in
                guard WindowRegistry.key === window else { return }
                window.go(.home)
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilNewThread)) { _ in
                guard WindowRegistry.key === window else { return }
                window.beginNewThread(projectID: nil)
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilShowBoard)) { _ in
                guard WindowRegistry.key === window else { return }
                window.go(.board)
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilShowScheduled)) { _ in
                guard (WindowRegistry.key ?? WindowRegistry.frontmost) === window else { return }
                window.go(.scheduled)
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilToggleSidebar)) { _ in
                guard WindowRegistry.key === window, window.route.isConversation else { return }
                window.sidebarVisible.toggle()
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilTogglePanel)) { note in
                guard WindowRegistry.key === window, let pane = note.object as? RightPane else { return }
                withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) { window.togglePane(pane) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilToggleTerminal)) { _ in
                toggleTerminalFromNotification()
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilOpenThread)) { note in
                guard let id = note.object as? String, WindowRegistry.frontmost === window else { return }
                window.go(host.team.chat(id: id) == nil ? .thread(id) : .chats(chatID: id))
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilOpenTask)) { note in
                guard let taskID = note.object as? String, WindowRegistry.frontmost === window else { return }
                window.presentedTaskID = taskID
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilOpenPromptLink)) { note in
                guard let link = note.object as? PromptLink, WindowRegistry.frontmost === window else { return }
                handlePromptLink(link)
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilToggleSplit)) { _ in
                toggleSplitFromNotification()
            }
            .background(WindowAccessor(model: window))
            .onAppear {
                let resolvedKey = window.bindLaunchDraftStorage(preferredKey: launchDraftStorageKey)
                if launchDraftStorageKey != resolvedKey {
                    launchDraftStorageKey = resolvedKey
                }
                if UserDefaults.standard.double(forKey: "VeilResizeBenchmark") > 0,
                   let id = UserDefaults.standard.string(forKey: "VeilOpenThread") {
                    window.go(.thread(id))
                }
                ResizeBenchmark.startIfRequested()
                #if DEBUG
                // Development and screenshots: `-VeilOpenThread thr_…` opens a thread at launch,
                // `-VeilInspector review` opens the review panel, `-VeilRoute board|agents|usage|skills|mcp|chats|members` a page,
                // `-VeilSnapshot prefix` saves PNGs, `-VeilSidebarProbe dir` records the thread list moving.
                applyDebugLaunchDefaults()
                #endif
            }
            .onDisappear {
                window.releaseLaunchDraftStorage()
            }
    }

    private var workspaceLayout: some View {
        GeometryReader { geometry in
            let columns = columnsForThread(window.selectedThread, totalWidth: geometry.size.width)
            HStack(spacing: 0) {
                LeftPane(columns: columns)
                    .zIndex(1)
                ZStack {
                    // Keep the regular pane across rail and draft navigation. Chats and
                    // splits have their own hosts and can display the same thread.
                    if !window.route.isChats && window.splitThreadID == nil {
                        ThreadPages(selection: window.selectedThread) { store in
                            ThreadPage(store: store, columns: columnsForThread(store.threadID, totalWidth: geometry.size.width))
                        }
                    }
                    if window.route == .home || window.selectedThread != nil {
                        let home = window.route == .home
                        RetainedPane(width: home ? max(0, geometry.size.width - VeilTheme.Metrics.railWidth) : nil) {
                            HomePage(active: home)
                        }
                    }
                    routedPage(columns: columns, totalWidth: geometry.size.width)
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .background(VeilTheme.background)
            }
            // A toggle moves the conversation beside the list along with the pane.
            // A change of route only moves the pane, which LeftPane animates itself.
            .animation(WindowChrome.paneAnimation(reduceMotion: reduceMotion), value: window.sidebarVisible)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(VeilTheme.background)
        .background(WindowChromeReader(chrome: $chrome))
        .environment(\.windowChrome, chrome)
    }

    @ViewBuilder
    private func routedPage(columns: WorkspaceColumns, totalWidth: CGFloat) -> some View {
        switch window.route {
        case .home:
            EmptyView()
        case let .thread(id):
            if let splitID = window.splitThreadID, splitID != id {
                let leftWidth = VeilTheme.Metrics.railWidth + (window.showsSidebarList ? columns.sidebarWidth : 0)
                let availableWidth = max(480, totalWidth - leftWidth)
                let halfWidth = max(432, availableWidth / 2)
                let primaryCols = WorkspaceColumns(width: halfWidth, sidebar: nil, inspector: .hidden)
                let secondaryCols = WorkspaceColumns(width: halfWidth, sidebar: nil, inspector: .hidden)
                HSplitView {
                    ThreadPages(selection: id, excluding: splitID) { store in
                        ThreadPage(store: store, columns: primaryCols)
                    }
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Text(verbatim: host.shell.threads[splitID].map(VeilLabels.title) ?? splitID)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                            Spacer()
                            Button {
                                window.closeSplit()
                            } label: {
                                Label("split.close", systemImage: "xmark")
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(VeilTheme.background)
                        Divider()
                        ThreadPages(selection: splitID, excluding: id) { store in
                            ThreadPage(store: store, columns: secondaryCols)
                        }
                        .environment(\.isSecondarySplitPane, true)
                    }
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        case let .compose(projectID, fromHome):
            LaunchPage(initialProject: projectID, fromHome: fromHome).id(projectID ?? "")
        case .board:
            BoardPage()
        case .scheduled:
            ScheduledTasksPage()
        case .agents:
            AgentsPage()
        case .usage:
            UsagePage()
        case let .library(section):
            AgentLibraryPage(section: section).id(section)
        case let .chats(chatID):
            ChatsPage(chatID: chatID)
        case .members:
            MembersPage()
        }
    }

    private var presentedContent: some View {
        let showingGuide = showOnboarding && host.connection == .connected
        // A cached thread stays interactive while the host reconnects.
        let showingUnavailable = !host.isConnected && (!host.shell.hasSnapshot || window.selectedThread == nil)
        return workspaceLayout
            .overlay(alignment: .bottom) {
                UndoToastBar()
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: host.pendingLifecycleUndo?.id)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: host.pendingTaskAcceptUndo?.id)
            }
            .disabled(showingGuide || showingUnavailable)
            .accessibilityHidden(showingGuide || showingUnavailable)
            .overlay {
                if showingUnavailable {
                    HostUnavailableView()
                        .overlay(alignment: .bottomLeading) {
                            PersonalMenuButton()
                                .frame(width: VeilTheme.Metrics.railWidth)
                                .padding(.bottom, 12)
                        }
                } else if showingGuide {
                    ZStack {
                        Rectangle().fill(.black.opacity(0.26)).ignoresSafeArea().onTapGesture {}
                        OnboardingView {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { showOnboarding = false }
                            if window.route.hasComposer { window.focusComposer() }
                        }
                            .environment(host)
                            .environment(window)
                    }
                    .transition(.opacity)
                }
            }
            .sheet(isPresented: $window.showingWhatsNew) { WhatsNewSheet() }
            .sheet(isPresented: $window.showingHistoryImport) { HistoryImportSheet { window.go(.thread($0)) }.environment(host) }
            .sheet(isPresented: $window.showingCommands, onDismiss: {
                window.handleCommandsDismissed()
            }) {
                CommandPalette().environment(window).environment(host)
            }
            .sheet(item: $window.providerSetup) { sheet in
                Group {
                    switch sheet {
                    case let .login(provider, target, plan):
                        AccountLoginSheet(provider: provider, target: target, plan: plan)
                    case let .environment(provider):
                        AgentEnvironmentSheet(provider: provider, setup: host.setupStore(for: provider.id))
                    case let .modelProviders(provider):
                        ModelProvidersSheet(provider: provider)
                    }
                }
                .environment(host)
            }
            .sheet(item: $window.scheduledTaskEditor) { target in
                ScheduledTaskSheet(target: target)
                    .environment(host)
                    .environment(window)
            }
            .sheet(item: $window.renamingThread) { target in
                RenameThreadSheet(thread: target.thread)
                    .environment(host)
            }
            .sheet(item: $window.convertingThreadToTask) { target in
                ConvertThreadToTaskSheet(thread: target.thread)
                    .environment(host)
                    .environment(window)
            }
            .sheet(isPresented: Binding(
                get: { window.presentedTaskID != nil },
                set: { if !$0 { window.presentedTaskID = nil } }
            )) {
                if let taskID = window.presentedTaskID {
                    TaskDetailView(
                        taskID: taskID,
                        presentation: .sheet,
                        onClose: { window.presentedTaskID = nil },
                        onOpenTask: { window.presentedTaskID = $0 }
                    )
                    .frame(minWidth: 560, minHeight: 520)
                    .environment(host)
                    .environment(window)
                }
            }
            // The guide opens once, in the first window, the first time the host answers.
            .onChange(of: host.shell.hasSnapshot) {
                if host.shell.hasSnapshot, !Onboarding.isDone, host.claimOnboarding() { showOnboarding = true }
                if host.shell.hasSnapshot, WindowRegistry.preferredOwner === window, seenVersion != WhatsNewSheet.version {
                    if !seenVersion.isEmpty && Onboarding.isDone && AppUpdates.shared.source != nil {
                        window.showingWhatsNew = true
                    }
                    seenVersion = WhatsNewSheet.version
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .veilShowOnboarding)) { _ in
                guard WindowRegistry.preferredOwner === window else { return }
                showOnboarding = true
            }
            .onChange(of: host.shell.threads.count) {
                SpotlightIndexer.index(threads: Array(host.shell.threads.values), projects: host.shell.projects)
            }
            .onChange(of: host.shell.projects.count) {
                SpotlightIndexer.index(threads: Array(host.shell.threads.values), projects: host.shell.projects)
            }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                switch SpotlightIndexer.target(from: activity) {
                case let .thread(threadID):
                    window.go(.thread(threadID))
                case let .project(projectID):
                    window.beginNewThread(projectID: projectID)
                case nil:
                    break
                }
            }
            .alert(
                Text("alert.error.title"),
                isPresented: Binding(
                    get: { host.presentedError != nil && WindowRegistry.preferredOwner === window },
                    set: { if !$0 { host.presentedError = nil } }
                )
            ) {
                if host.presentedError?.code == VPErrorCode.workspaceFolderDenied || host.presentedError?.code == VPErrorCode.workspaceFolderTimeout {
                    Button("workspace.permissions.open_settings") {
                        WorkspacePrivacy.openSettings()
                        host.presentedError = nil
                    }
                }
                Button("alert.ok") { host.presentedError = nil }
            } message: {
                Text(verbatim: host.presentedError.map(ErrorText.describe) ?? "")
            }
    }

    private func toggleTerminalFromNotification() {
        guard WindowRegistry.key === window, let threadID = window.selectedThread else { return }
        let showingTerminal = window.rightPane(for: threadID) == .tools
            && window.inspectorDeck(for: threadID).activeTab?.isTerminal == true
        withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
            if showingTerminal {
                window.setRightPane(nil, for: threadID)
            } else {
                window.presentTerminal(for: threadID)
            }
        }
    }

    private func toggleSplitFromNotification() {
        guard WindowRegistry.key === window, let current = window.selectedThread else { return }
        let plan = AttentionOverlayPlan.build(shell: host.shell.model, activeThreadID: current)
        let fallback = plan.compactItems(limit: 1).first?.threadID
            ?? host.shell.threads.values
                .filter { $0.id != current }
                .sorted { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
                .first?.id
        withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
            window.toggleSplit(fallbackThreadID: fallback)
        }
    }

    #if DEBUG
    private func applyDebugLaunchDefaults() {
        if let id = UserDefaults.standard.string(forKey: "VeilOpenThread") { window.go(.thread(id)) }
        if let value = UserDefaults.standard.string(forKey: "VeilInspector"),
           let threadID = window.selectedThread {
            if value == "overview" {
                window.setRightPane(.overview, for: threadID)
            } else if value == "review" {
                window.openTool(.changes, for: threadID)
            } else if value == "newTab" || value == "launcher" {
                window.openNewTab(for: threadID)
            } else if let tool = Inspector(rawValue: value) {
                if tool == .browser {
                    window.presentBrowser(surfaceID: nil, for: threadID)
                } else if tool == .terminal {
                    window.presentTerminal(for: threadID)
                } else {
                    let openFile = tool == .files ? UserDefaults.standard.string(forKey: "VeilOpenFile") : nil
                    let line = UserDefaults.standard.integer(forKey: "VeilOpenLine")
                    window.openTool(tool, for: threadID, filePath: openFile, fileLine: line > 0 ? line : nil)
                }
            }
        }
        switch UserDefaults.standard.string(forKey: "VeilRoute") {
        case "home": window.go(.home)
        case "newThread": window.openLaunchDraft(.thread)
        case "newTask": window.openLaunchDraft(.task)
        case "board": window.go(.board)
        case "scheduled", "tasks": window.go(.scheduled)
        case "usage": window.go(.usage)
        case "agents":
            // Keep older screenshot commands using -VeilRoute agents -VeilLibrary … working.
            let section = UserDefaults.standard.string(forKey: "VeilLibrary").flatMap(AgentLibrarySection.init(rawValue:))
            window.go(section.map(Route.library) ?? .agents)
        case "skills": window.go(.library(.skills))
        case "mcp": window.go(.library(.mcp))
        case "members": window.go(.members)
        case "team", "chats": window.go(.chats(chatID: UserDefaults.standard.string(forKey: "VeilTeamChat")))
        case "onboarding": showOnboarding = true
        default: break
        }
        DebugSnapshot.startIfRequested()
        DebugSidebarProbe.startIfRequested()
    }
    #endif

    private func columnsForThread(_ id: String?, totalWidth: CGFloat) -> WorkspaceColumns {
        let inspector: WorkspaceColumns.Inspector
        if let id, window.splitThreadID == nil, window.rightPane(for: id) == .tools {
            inspector = window.isInspectorExpanded(for: id) ? .fullWidth : .expanded(preferredWidth: window.reviewWidth(for: id))
        } else {
            inspector = .hidden
        }
        let list = id == nil ? window.showsSidebarList : window.sidebarVisible
        return WorkspaceColumns(width: list ? totalWidth : max(0, totalWidth - VeilTheme.Metrics.railWidth),
                                sidebar: list ? window.sidebarWidth : nil, inspector: inspector)
    }

    private func handlePromptLink(_ link: PromptLink) {
        switch link {
        case let .openThread(id):
            window.go(.thread(id))
        case let .newThread(projectQuery, _, _, _, _, _):
            let matchedProject = projectQuery.flatMap {
                VPProject.resolvePromptProject($0, in: host.shell.projects)?.id
            }
            window.pendingPromptLink = link
            window.go(.compose(projectID: matchedProject))
        }
    }
}

/// Leading title shared by the pages opened from the icon rail.
struct GlobalPageTitle: View {
    let image: Image
    let title: LocalizedStringKey

    var body: some View {
        HStack(spacing: 7) {
            image.font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText).accessibilityHidden(true)
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(VeilTheme.primaryText)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

enum ErrorText {
    static func describe(_ error: VPVeilError) -> String {
        ([VeilLabels.error(error)] + error.recovery.compactMap(VeilLabels.recovery)).joined(separator: "\n")
    }
}

/// Explains what is wrong and offers the next step (principle 7, ONB-14).
struct HostUnavailableView: View {
    @Environment(HostStore.self) private var host
    @State private var registrationError: String?
    @State private var restartingHost = false
    @State private var confirmRestart = false
    @State private var archivingDatabase = false
    @State private var archiveError: String?

    private var incompatibleHost: Bool {
        host.connectionError?.code == VPErrorCode.protocolUnsupportedVersion
    }

    private var isIncompatibleDatabase: Bool {
        host.connectionError?.code == VPErrorCode.hostDatabaseIncompatible
    }

    var body: some View {
        ZStack {
            Rectangle().fill(VeilTheme.background)
            if host.connection == .connecting && host.connectionError == nil {
                ProgressView("host.connecting")
            } else if isIncompatibleDatabase {
                ContentUnavailableView {
                    Label("host.database_incompatible.title", systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    if let failure = host.connectionError {
                        Text(verbatim: ErrorText.describe(failure))
                    }
                    Text("host.database_incompatible.detail")
                    if let archiveError { Text(verbatim: archiveError).foregroundStyle(VeilTheme.danger) }
                } actions: {
                    Button("host.database_incompatible.archive") {
                        guard !archivingDatabase else { return }
                        archivingDatabase = true
                        archiveError = nil
                        Task { @MainActor in
                            defer { archivingDatabase = false }
                            do {
                                _ = try await host.archiveIncompatibleDatabase()
                            } catch let error as VPRemoteError {
                                archiveError = ErrorText.describe(error.error)
                            } catch {
                                archiveError = String(localized: "host.database_incompatible.archive_failed")
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(archivingDatabase)
                    Button("host.database_incompatible.quit") {
                        NSApp.terminate(nil)
                    }
                }
            } else {
                ContentUnavailableView {
                    if incompatibleHost {
                        Label("host.version.title", systemImage: "arrow.triangle.2.circlepath")
                    } else {
                        Label("host.unreachable.title", systemImage: "bolt.horizontal.circle")
                    }
                } description: {
                    if incompatibleHost {
                        Text("host.version.detail")
                    } else if let failure = host.connectionError, failure.code != VPErrorCode.connectionClosed {
                        Text(verbatim: ErrorText.describe(failure))
                    } else { Text("host.unreachable.message") }
                    if let registrationError { Text(verbatim: registrationError).foregroundStyle(VeilTheme.danger) }
                } actions: {
                    Button("host.retry") { host.retryNow() }
                    if incompatibleHost && HostLauncher.startup.canRestartLoginItem {
                        Button("host.version.restart") { confirmRestart = true }
                            .disabled(restartingHost)
                            .confirmationDialog("host.version.warning", isPresented: $confirmRestart, titleVisibility: .visible) {
                                Button("host.version.restart", role: .destructive) {
                                    guard !restartingHost else { return }
                                    restartingHost = true
                                    registrationError = nil
                                    Task {
                                        defer { restartingHost = false }
                                        do {
                                            try await HostLauncher.startup.restartIncompatibleLoginItem()
                                        } catch {
                                            registrationError = String(localized: "host.start_failed")
                                        }
                                        host.retryNow()
                                    }
                                }
                                Button("action.cancel", role: .cancel) {}
                            }
                    }
                }
            }
        }
        .background(WindowDragArea())
    }
}
