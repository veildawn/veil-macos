import AppKit
import SwiftUI
import Observation
import VeilClientRuntime
import VeilProtocol
import VeilUI
import VeilTransport

struct ThreadPageContent: View, Equatable {
    @Environment(HostStore.self) var host
    @Environment(WindowModel.self) var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSecondarySplitPane) private var isSecondarySplitPane
    let store: ThreadStore
    let columns: WorkspaceColumns
    let toolDensity: TimelineToolDensity
    let thread: VPThreadSummary?
    let provider: VPProviderInstance?
    let project: VPProject?
    /// Set on the chats page: this thread is a chat between the user and members.
    var chat: ThreadChatConfig? = nil
    /// The chats page opens a task's thread beside the chat (MA-53).
    var openTask: ((String) -> Void)? = nil
    @State var orchestration: VPOrchestratorState?
    @State private var missingWorkspacePath: String?
    @State var viewport = ConversationViewport()
    @State private var scrollToBottomToken = 0
    @State private var requestHeight: CGFloat = 0
    @State private var expandedPlanID: String?
    @State var dockHeight: CGFloat = 0
    @State private var expandedTurns: Set<String> = []
    @State private var expandedActivityGroups: Set<String> = []
    @State private var find = TimelineFindController()
    @State private var progressTarget: String?
    @State private var progressTargetMissing = false
    @State private var progressShowsPlan = false
    @State private var findObserverID: UUID?
    @State var preparingRollback = false
    @State var rollbackTargetTurnID: String?
    @State var rollbackRestoreFiles = true
    @State var postRollbackAction: PostRollbackAction?
    @State private var focusDiffPath: String?
    @State private var focusDiffTurnID: String?
    @State private var chatTerminalTasksByMessage: [String: [VPTaskSummary]] = [:]

    enum PostRollbackAction {
        case edit(ComposerContents)
        case retry(ComposerContents, memberID: String, requestedRoute: VPModelSelection?)
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.columns == rhs.columns && lhs.toolDensity == rhs.toolDensity
            && lhs.thread == rhs.thread && lhs.provider == rhs.provider
            && lhs.project == rhs.project && lhs.chat == rhs.chat
    }

    private var running: Bool { store.activeTurn != nil }
    var canStop: Bool { running || store.hasQueuedTurns || (thread?.pendingDelegations ?? 0) > 0 }
    var awaitingUser: Bool {
        !store.openRequests.isEmpty || (thread.map { [.waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback].contains($0.status) } ?? false)
    }
    private var planThreadStatus: VPThreadStatus? {
        if awaitingUser {
            if let status = thread?.status, [.waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback].contains(status) {
                return status
            }
            return .waitingApproval
        }
        if running || thread?.waitingForDelegations == true {
            if let status = thread?.status, [.running, .starting, .preparing].contains(status) {
                return status
            }
            return .running
        }
        return thread?.status
    }
    /// A prompt still queued, or cancelled before it started, has not taken over the plan.
    private var currentTurnID: String? {
        store.turns.values.filter { $0.startedAtMs > 0 }.max { $0.ordinal < $1.ordinal }?.id
    }
    /// Finished file edits, commands, and tool calls so far; the review refreshes when this changes.
    private var settledEdits: Int { store.timeline.settledWorkCount }
    private var chatTerminalTasksLoadKey: String {
        guard let chatID = chat?.chatID else { return "" }
        let ids = host.shell.tasks(forChat: chatID).map(\.id).sorted().joined(separator: ",")
        return "\(chatID)|\(host.taskRevision)|\(host.isConnected)|\(ids)"
    }

    var body: some View {
        @Bindable var draft = host.draft(for: store.threadID)
        let _ = viewport.bind(
            host: host, store: store, window: window,
            thread: thread, project: project, reduceMotion: reduceMotion
        )
        let isGit = thread?.isGit(project: project) == true
        let threadRightPane = window.rightPane(for: store.threadID)
        let showsOverview = threadRightPane == .overview && thread != nil && chat == nil
        let showsProgress = threadRightPane == .orchestration && thread?.supportsProgressPanel == true && chat == nil
        let showsInspector = threadRightPane == .tools && thread != nil && window.splitThreadID == nil && chat == nil
        let hidesConversation = columns.hidesConversation && showsInspector
        HStack(alignment: .top, spacing: 0) {
            if !hidesConversation {
                VStack(spacing: 0) {
                    if chat == nil {
                        TopBar(conversation: true) {
                            HStack(spacing: 7) {
                                if let thread {
                                    ThreadWorkModeButton(thread: thread, selected: showsProgress) {
                                        toggle(.orchestration)
                                    }
                                    ThreadTitleMenu(thread: thread, project: project, missingPath: $missingWorkspacePath).id(thread.id)
                                }
                            }
                        } trailing: {
                            if let thread {
                                ThreadOverviewButton(thread: thread, active: showsOverview) {
                                    toggle(.overview)
                                }
                                .accessibilityAddTraits(showsOverview ? .isSelected : [])
                                .accessibilityIdentifier("thread.overview")
                                if !showsInspector && window.splitThreadID == nil {
                                    InspectorButton(icon: .rightPanel, help: "menu.toggle_panel") {
                                        toggle(.tools)
                                    }
                                    .accessibilityIdentifier("thread.tools")
                                }
                            }
                            if isSecondarySplitPane && window.selectedThread != nil && window.splitThreadID == store.threadID {
                                ChromeButton("xmark", help: "split.close") { window.closeSplit() }
                                    .accessibilityIdentifier("thread.split.close")
                            }
                        }
                        TaskThreadBar(thread: thread, onOpenChanges: {
                            window.setRightPane(.tools, for: store.threadID)
                        })
                        ScheduledTaskThreadBar(threadID: store.threadID)
                    }

                    ConversationWithOverview(showsOverview: showsOverview || showsProgress,
                                             kind: showsProgress ? .orchestration : .overview) { size in
                        let inset = WorkspaceColumns.conversationInset(for: size.width)
                        let activePlan = store.failed == nil && !(showsProgress && progressShowsPlan) ? store.timeline.latestPlan : nil
                        let stageState: ConversationStageState =
                            store.failed != nil ? .failed : (store.snapshotGeneration > 0 ? .ready : .loading)
                        ConversationStage(state: stageState, dockHeight: dockHeight) {
                            timeline(viewportSize: size, inset: inset)
                                .animation(nil, value: size.width)
                        } failure: {
                            if let failed = store.failed {
                                ContentUnavailableView {
                                    Label("conversation.unavailable", systemImage: "exclamationmark.triangle")
                                } description: {
                                    Text(verbatim: ErrorText.describe(failed))
                                } actions: {
                                    Button("host.retry") { host.retryThread(store) }.disabled(!host.isConnected)
                                }
                            }
                        } dock: {
                            bottomDock(availableHeight: size.height, inset: inset, draft: draft, dockedPlan: activePlan)
                                .modifier(ThreadDockAvailability(failed: store.failed != nil))
                                .onGeometryChange(for: CGFloat.self) { ($0.size.height * 2).rounded() / 2 } action: { dockHeight = $0 }
                                // Measure the actual controls inside the height limit.
                                // Keep the find bar and last message clear of the dock.
                                .frame(maxHeight: max(0, size.height - 104), alignment: .bottom)
                        }
                    } overview: {
                        if showsProgress, let thread {
                            ThreadProgressView(thread: thread, draft: draft, canDraft: canPrepareResend,
                                               selection: window.progressSelection(for: thread.id),
                                               showsPlan: $progressShowsPlan,
                                               target: $progressTarget, missingCommand: $progressTargetMissing,
                                               command: { store.model.items[$0]?.command.command },
                                               close: { toggle(.orchestration) })
                                .id(thread.id)
                        } else if let thread {
                            RightPanel(thread: thread, items: store.timeline.sources, project: project, missingPath: missingWorkspacePath)
                        }
                    }
                    .transaction(value: threadRightPane) { viewport.trackPanelTransition(&$0) }
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
            if showsInspector, let thread {
                InspectorPanel(
                    thread: thread,
                    turns: Array(store.turns.values),
                    isGit: isGit,
                    settledEdits: settledEdits,
                    reportedChanges: isGit ? [] : ReportedFileChange.collect(store.timeline.fileItems),
                    nativeChildren: store.nativeSubagents,
                    browserSpace: store.browserSpace,
                    isFullWidth: hidesConversation,
                    onToggleSidebar: { toggle(.tools) },
                    reviewComments: $draft.reviewComments,
                    focusFilePath: $focusDiffPath,
                    focusTurnID: $focusDiffTurnID
                )
                // Give each thread a fresh store before child viewers start watching.
                .id(thread.id)
                .frame(width: hidesConversation ? nil : columns.inspectorWidth)
                .frame(maxWidth: hidesConversation ? .infinity : nil, maxHeight: .infinity)
                .overlay(alignment: .leading) {
                    if !hidesConversation {
                        Rectangle().fill(VeilTheme.separator).frame(width: 1).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .leading) {
                    if !hidesConversation {
                        ResizeHandle(width: Binding(get: { window.reviewWidth(for: store.threadID) },
                                                    set: { window.setReviewWidth($0, for: store.threadID) }),
                                     range: columns.inspectorRange, growsLeading: true)
                            .offset(x: -3)
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .environment(\.chatTerminalTasksByMessage, chatTerminalTasksByMessage)
        .background {
            ActiveThreadOverlay {
                let activity = chat == nil && !isSecondarySplitPane && window.splitThreadID == nil
                    ? store.mobilePresentation : nil
                Color.clear
                    .onChange(of: store.browserSpace, initial: true) { _, space in
                        applyBrowserPresentation(space)
                    }
                    .task(id: activity) {
                        if let activity { await applyDevicePresentation(activity) }
                    }
            }
        }
        .onDisappear {
            saveViewState(for: store.threadID)
            viewport.cancelPendingPrepend()
            viewport.navigationEpoch &+= 1
            detachFindObserver()
        }
        .onChange(of: hidesConversation) { _, hidden in
            if hidden {
                viewport.hiddenScrollAnchor = viewport.readingAnchor
            }
        }
        .onChange(of: chat?.chatID) { _, _ in chatTerminalTasksByMessage = [:] }
        .task(id: chatTerminalTasksLoadKey) { await loadChatTerminalTasks() }
        .sheet(isPresented: Binding(get: { rollbackTargetTurnID != nil }, set: { if !$0 { rollbackTargetTurnID = nil; postRollbackAction = nil } })) {
            rollbackSheet
        }
    }

    private func loadChatTerminalTasks() async {
        guard let chatID = chat?.chatID, host.isConnected else { return }
        let resp = await host.listTasks(VPTaskListRequest.with { $0.onlyTerminal = true; $0.limit = 200 })
        guard !Task.isCancelled, let resp else { return }
        let grouped = Dictionary(grouping: resp.tasks.filter {
            TeamPlan.matchesChat($0, chatID: chatID) && $0.hasSource && !$0.source.messageItemID.isEmpty
        }) { $0.source.messageItemID }
        if chatTerminalTasksByMessage != grouped { chatTerminalTasksByMessage = grouped }
    }

    private func applyDevicePresentation(_ activity: MobilePresentation) async {
        // A boot command can arrive before the simulator has joined the running inventory.
        for attempt in 0..<12 {
            if attempt > 0 {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
            guard window.shouldPresentDevice(activity) else { return }
            let device = await store.resolveMobileDevice(activity)
            guard !Task.isCancelled, store.mobilePresentation == activity else { return }
            if let device {
                withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
                    window.presentDevice(device, for: activity)
                }
                return
            }
            if case .sharedID = activity.query.selector { return }
        }
    }

    private func applyBrowserPresentation(_ space: VPBrowserSpace?) {
        guard !isSecondarySplitPane else { return }
        switch window.consumeBrowserPresentation(space: space, hostStartedAtMs: store.hostStartedAtMs, for: store.threadID) {
        case .none:
            break
        case let .present(targetSurface, pageIDs):
            if UserDefaults.standard.bool(forKey: BrowserPreferences.floatAgentPagesKey),
               let targetSurface, let thread, let space, host.surfaceClient != nil {
                window.surfaceWindows.browser(targetSurface, space: space, thread: thread, host: host, owner: window, requested: true)
                return
            }
            withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
                window.presentBrowser(surfaceID: targetSurface, pages: pageIDs, for: store.threadID)
            }
        case .hideIfShowingBrowser:
            window.surfaceWindows.finishPresentation(store.threadID)
            if window.rightPane(for: store.threadID) == .tools, window.isShowingBrowser(for: store.threadID) {
                withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
                    window.setRightPane(nil, for: store.threadID)
                }
            }
        }
    }

    private func toggle(_ pane: RightPane) {
        withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
            window.togglePane(pane, for: store.threadID, activeTurnID: store.activeTurn?.id)
        }
    }

    private func openFileDiff(_ path: String, turnID: String) {
        focusDiffTurnID = turnID.isEmpty ? nil : turnID
        focusDiffPath = path
        withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
            window.openTool(.changes, for: store.threadID)
        }
    }

    private func openTurnDiff(_ turnID: String) {
        focusDiffPath = nil
        focusDiffTurnID = turnID
        withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
            window.openTool(.changes, for: store.threadID)
        }
    }

    private func isActivityExpanded(_ rowID: String) -> Bool {
        let detailed = toolDensity == .detailed || store.timeline.isHistoryStep(rowID)
        return detailed != expandedActivityGroups.contains(rowID)
    }

    private func toggleActivityExpanded(_ rowID: String) {
        if !expandedActivityGroups.insert(rowID).inserted {
            expandedActivityGroups.remove(rowID)
        }
    }

    private var historyMeasurements: TimelineHistoryMeasurements {
        window.threadViewStates[store.threadID]?.historyMeasurements ?? viewport.historyMeasurements
    }

    private func saveViewState(for threadID: String) {
        guard viewport.restoredThreadID == threadID else { return }
        let anchor = viewport.pendingRestore ?? viewport.readingAnchor ?? viewport.hiddenScrollAnchor
        window.threadViewStates[threadID] = WindowModel.ThreadViewMemory(
            expandedTurns: expandedTurns,
            expandedActivityGroups: expandedActivityGroups,
            atBottom: viewport.atBottom,
            anchor: anchor,
            scrollFraction: viewport.follow.tracker.scrollFraction,
            historyMeasurements: historyMeasurements,
            details: window.threadViewStates[threadID]?.details ?? viewport.details
        )
        if window.threadViewStates.count > 64,
           let oldest = window.threadViewStates.keys.first(where: { $0 != threadID }) {
            window.threadViewStates.removeValue(forKey: oldest)
        }
    }

    private func restoreViewState(for threadID: String, proxy: ScrollViewProxy) {
        viewport.pendingRestore = nil
        if let saved = window.threadViewStates[threadID] {
            expandedTurns = saved.expandedTurns
            expandedActivityGroups = saved.expandedActivityGroups
            viewport.follow.reset(following: saved.atBottom)
            if !saved.atBottom, let anchor = saved.anchor {
                viewport.cancelPendingPrepend()
                viewport.pendingRestore = anchor
            } else {
                viewport.jumpToBottom(proxy: proxy, animated: false)
            }
        } else {
            expandedTurns = []
            expandedActivityGroups = []
            viewport.follow.reset(following: true)
            viewport.jumpToBottom(proxy: proxy, animated: false)
        }
    }

    private func prepareHistory(proxy: ScrollViewProxy) async {
        guard store.snapshotGeneration > 0 else { return }
        let epoch = viewport.navigationEpoch
        if let anchor = viewport.pendingRestore {
            while store.timeline.scrollRowID(for: anchor.id) == nil, store.hasMoreBefore {
                guard !Task.isCancelled, viewport.navigationEpoch == epoch else { return }
                if !(await store.loadEarlier(quietly: true, shouldApply: {
                    viewport.historyVisible && viewport.navigationEpoch == epoch && viewport.pendingRestore == anchor
                })) { break }
            }
            await Task.yield()
            guard !Task.isCancelled, viewport.navigationEpoch == epoch, viewport.pendingRestore == anchor else { return }
            if let target = store.timeline.readingRowID(for: anchor.id, expandedTurns: expandedTurns) {
                await viewport.settle(.init(id: target, offset: anchor.offset), proxy: proxy, epoch: epoch)
            }
            if !Task.isCancelled, viewport.navigationEpoch == epoch { viewport.pendingRestore = nil }
        }
        viewport.loadEarlierIfNeeded(store: store)
    }

    private func revealMatchedRow(_ rowID: String, proxy: ScrollViewProxy) {
        if let foldTurnID = store.timeline.foldTurnID(for: rowID) {
            expandedTurns.insert(foldTurnID)
        }
        if store.timeline.row(containing: rowID)?.isActivity == true {
            if toolDensity == .detailed || store.timeline.isHistoryStep(rowID) {
                expandedActivityGroups.remove(rowID)
            } else {
                expandedActivityGroups.insert(rowID)
            }
        }
        viewport.revealMatch(rowID, find: find, proxy: proxy, bottomInset: dockHeight)
    }

    private func attachFindObserver() {
        guard findObserverID == nil else { return }
        findObserverID = store.addTimelineObserver { change in
            let root = store.thread?.workspacePath.isEmpty == false ? store.thread?.workspacePath : nil
            switch change {
            case let .patched(rows):
                find.applyPatchedRows(rows, workspaceRoot: root)
            case let .rebuilt(presentation):
                find.applyRebuiltPresentation(presentation, workspaceRoot: root)
            }
        }
    }

    private func detachFindObserver() {
        if let id = findObserverID {
            store.removeTimelineObserver(id)
            findObserverID = nil
        }
    }

    // MARK: Timeline

    private func timelineScroll(viewportWidth: CGFloat, inset: CGFloat, proxy: ScrollViewProxy) -> some View {
        let imported = store.timeline.rows.first?.turnID.isEmpty == true
        // Keep adjacent work steps close while preserving the space between messages.
        let compactSteps = !imported
        let rowSpacing: CGFloat = imported ? 18 : 6
        let approvals = Set(store.openRequests.compactMap { request -> String? in
            guard request.kind == .commandApproval || request.kind == .fileChangeApproval,
                  !request.itemID.isEmpty else { return nil }
            return request.itemID
        })
        let activeTurn = store.activeTurn?.id
        let workingTurn = chat == nil ? store.activeTurn : nil
        viewport.trackWorkingRow(workingTurn == nil ? nil : store.timeline.workingAnchorRowID)
        let awaitingUser = awaitingUser
        let workspaceRoot = thread?.workspacePath.isEmpty == false ? thread?.workspacePath : nil
        let isGit = thread?.isGit(project: project) == true
        let canRetry = !preparingRollback && canPrepareResend
        let rollbackTurns = canRetry ? eligibleRollbackTurns() : []
        let scheduleRevision = host.schedules.revision
        let prompts = chatPrompts
        // Search targets individual notices. Only collapse a delivered batch in normal reading.
        let deliveries = thread?.supportsProgressPanel == true && !find.isOpen ? store.timeline.deliveryGroups : nil
        let timeLeads = ThreadPageContent.timeLeads(store.timeline.rows, turns: store.turns, chat: chat) {
            deliveries?.hidden.contains($0) == true || store.timeline.isRowHidden($0, expandedTurns: expandedTurns)
        }
        let receipts = store.timeline.questionReceipts(store.resolvedQuestions, expandedTurns: expandedTurns)
        let groups = chatGroups(expandedTurns: expandedTurns, separators: timeLeads, prompts: prompts)
        return ScrollView {
                VStack(alignment: .leading, spacing: rowSpacing) {
                    TimelineRowStack(store.timeline, expandedTurns: expandedTurns, spacing: rowSpacing,
                                     omitting: deliveries?.hidden ?? [], measurements: historyMeasurements,
                                     preserveLayout: viewport.preserveRowLayout, bottomID: TimelineAnchor.bottomID) { row in
                        if let gap = timeLeads[row.id] { ChatTimeSeparator(gap: gap) }
                        if store.timeline.workingAnchorRowID == row.id, let workingTurn {
                            WorkingHeaderRowView(startedAtMs: workingTurn.startedAtMs)
                                .id("working-header")
                        }
                        if let fold = store.timeline.turnFoldsByAnchor[row.id] {
                            TurnFoldRowView(
                                fold,
                                expanded: expandedTurns.contains(fold.turnID),
                                onOpenTurnDiff: isGit ? { openTurnDiff($0) } : nil
                            ) {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                                    if !expandedTurns.insert(fold.turnID).inserted {
                                        expandedTurns.remove(fold.turnID)
                                    }
                                }
                            }
                            .equatable()
                            .id(fold.id)
                            .trackTimelineRow(fold.id, in: viewport.positions)
                            if !expandedTurns.contains(fold.turnID) {
                                ForEach(store.timeline.foldedActivityRows[fold.anchorRowID] ?? [], id: \.id) { row in
                                    if case let .activity(group) = row.unobservedValue {
                                        WorkResultCards(items: group.resultCardItems,
                                                        filesSummarized: isGit && (fold.changeStats?.files ?? 0) > 0,
                                                        workspaceRoot: workspaceRoot,
                                                        openFileDiff: isGit ? { openFileDiff($0, turnID: row.turnID) } : nil, openLog: {
                                            expandedTurns.insert(fold.turnID)
                                            if !isActivityExpanded(row.id) { toggleActivityExpanded(row.id) }
                                        })
                                    }
                                }
                            }
                        }
                        if let batch = deliveries?.batches[row.id] {
                            ThreadDeliverySummary(items: batch)
                                .id(row.id)
                                .trackTimelineRow(row.id, in: viewport.positions)
                        } else if let task = chat == nil ? nil : returnedTask(row) {
                            // A task came back, a member was asked, a note was written (MA-53 … MA-55).
                            chatLinkRow(task, open: openTask)
                                .id(row.id)
                                .trackTimelineRow(row.id, in: viewport.positions, isMessage: row.isUserMessage)
                        } else if !store.timeline.isRowHidden(row.id, expandedTurns: expandedTurns) {
                            let rowTurnActive = row.tracksTurnActive && !awaitingUser && !row.turnID.isEmpty && row.turnID == activeTurn
                            let canRollback = rollbackTurns.contains(row.turnID)
                            let canFork = canForkRow(row)
                            let terminal = row.turnID != activeTurn && store.timeline.terminalAssistantItemIDs.contains(row.id)
                            let canEdit = row.isUserMessage && canRetry && canEditMessage(itemID: row.id, turnID: row.turnID, canRollback: canRollback)
                            ConversationRow(
                                store: store,
                                row: row,
                                turnActive: rowTurnActive,
                                isLiveTrailing: row.id == store.timeline.liveTrailingActivityRowID,
                                workspaceRoot: workspaceRoot,
                                canFork: canFork,
                                isTerminalAssistant: terminal,
                                isActivityExpanded: isActivityExpanded(row.id),
                                isGit: isGit,
                                canRollback: canRollback,
                                canEdit: canEdit,
                                retryOptions: terminal && canRetry ? retryOptions(row.turnID, canRollback: canRollback) : nil,
                                canQuote: hasComposer,
                                chat: chatPresentation(for: row, prompts: prompts, grouping: groups[row.id] ?? .init()),
                                scheduleRevision: row.isActivity ? scheduleRevision : 0,
                                planThreadStatus: row.id == store.timeline.latestPlan?.id ? planThreadStatus : nil,
                                onToggleActivityExpanded: { toggleActivityExpanded(row.id) },
                                onInspectActivity: {
                                    // A turn finishing should not close a detail the reader just opened.
                                    if row.turnID == store.activeTurn?.id { expandedTurns.insert(row.turnID) }
                                },
                                openFileDiff: isGit ? { openFileDiff($0, turnID: row.turnID) } : nil,
                                openTurnDiff: isGit ? { openTurnDiff($0) } : nil,
                                onRollbackTurn: { turnID in
                                    postRollbackAction = nil
                                    rollbackRestoreFiles = isGit
                                    rollbackTargetTurnID = turnID
                                },
                                editResend: { requestEditResend($0) },
                                onRetryTurn: { turnID, route in requestRetryTurn(turnID, route: route) }
                            )
                            .equatable()
                            .environment(\.veilFooterActivity, rowTurnActive)
                            .padding(.vertical, compactSteps && !row.isActivity ? 3 : 0)
                            .contextMenu {
                                if canFork, let ordinal = row.messageOrdinal {
                                    Button("thread.action.fork_from_here") {
                                        Task {
                                            if let newID = await host.forkThread(sourceThreadID: store.threadID, upToOrdinal: ordinal),
                                               !newID.isEmpty {
                                                window.go(.thread(newID))
                                            }
                                        }
                                    }
                                }
                                if chat == nil, row.isUserMessage, canRollback, store.turns[row.turnID]?.inputItemID == row.id {
                                    Button("thread.action.rollback_before", role: .destructive) {
                                        postRollbackAction = nil
                                        rollbackRestoreFiles = thread?.isGit(project: project) == true
                                        rollbackTargetTurnID = row.turnID
                                    }
                                }
                            }
                            .id(row.id)
                            .trackTimelineRow(row, in: viewport.positions)
                        }
                        ForEach(receipts[row.id] ?? [], id: \.id) { request in
                            ResolvedQuestionReceiptView(request)
                        }
                    } trailing: {
                        // Keep the bottom destination in the same layout
                        // as the final reply, including after a fold.
                        if store.timeline.workingAnchorRowID == nil, let workingTurn {
                            WorkingHeaderRowView(startedAtMs: workingTurn.startedAtMs)
                                .id("working-header")
                        }
                        ConversationWorkFooter(
                            store: store, thread: thread, workspaceRoot: workspaceRoot,
                            awaitingUser: awaitingUser, offline: host.networkOffline
                        )
                        if let thread, !thread.pipelineTemplate.isEmpty {
                            PipelineResults(thread: thread).id(thread.id)
                        }
                        if !store.recentDecisions.isEmpty {
                            DecisionReceiptsView(store.recentDecisions)
                        }
                        // Keep the last row above the floating dock.
                        Color.clear.frame(height: dockHeight + 6).id(TimelineAnchor.bottomID)
                    }
                }
                // The split layout already knows the viewport. Avoid probing
                // every message at other widths when a thumbnail changes.
                .frame(width: min(VeilTheme.Metrics.conversationMaxWidth, max(0, viewportWidth - 2 * inset)))
                .padding(.horizontal, inset)
                .timelineFindPadding(isOpen: find.isOpen, top: 20) {
                    viewport.preserveRowLayout ? viewport.scrollView : nil
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .environment(\.timelineApprovalItemIDs, approvals)
                .environment(\.timelineDetails, window.threadViewStates[store.threadID]?.details ?? viewport.details)
                .modifier(ChatReadMarker(chatID: chat?.chatID, store: store))
                .veilTimelineScroller(onAttach: { [weak viewport] in viewport?.attach($0) },
                                      onLiveScroll: { [weak viewport] event in
                    viewport?.syncLiveScroll(event, proxy: proxy)
                })
                .trackTimelineDocument(viewport.positions) { metrics in
                    viewport.syncMetrics(metrics, proxy: proxy)
                    viewport.loadEarlierIfNeeded(store: store)
                }
            }
    }

    private func timeline(viewportSize: CGSize, inset: CGFloat) -> some View {
        let messages = store.timeline.userMessages
        let workspaceRoot = thread?.workspacePath.isEmpty == false ? thread?.workspacePath : nil
        return ScrollViewReader { proxy in
            timelineScroll(viewportWidth: viewportSize.width, inset: inset, proxy: proxy)
            .transaction { viewport.configureScrolling(&$0) }
            .transaction(value: viewportSize.width) { _ in viewport.trackWidthChange() }
            .background {
                // Retained pages can become visible again without a geometry change.
                ActiveThreadOverlay {
                    Color.clear
                        .onDisappear { viewport.historyVisible = false }
                        .task(id: store.snapshotGeneration) {
                            guard !Task.isCancelled else { return }
                            viewport.historyVisible = true
                            if viewport.restoredThreadID != store.threadID {
                                viewport.restoredThreadID = store.threadID
                                restoreViewState(for: store.threadID, proxy: proxy)
                            }
                            await prepareHistory(proxy: proxy)
                        }
                }
            }
            .modifier(TimelinePosition(memory: window.threadViewStates[store.threadID], follow: viewport.follow))
            .onChange(of: viewportSize) {
                // The final line can move as the panel animates and text wraps.
                guard viewport.follow.followsSizeChanges else { return }
                let epoch = viewport.navigationEpoch
                let threadID = store.threadID
                DispatchQueue.main.async {
                    guard viewport.restoredThreadID == threadID, viewport.navigationEpoch == epoch,
                          viewport.follow.followsSizeChanges else { return }
                    proxy.scrollTo(TimelineAnchor.bottomID, anchor: .bottom)
                }
            }
            .modifier(TimelineCommandCatalog(thread: thread, provider: provider, messages: messages, isChat: chat != nil))
            .environment(\.timelineFindQuery, find.highlightedQuery)
            .environment(\.veilToolDensity, toolDensity)
            .environment(\.veilMarkdownMedia, MarkdownMediaContext(
                workspaceRoot: workspaceRoot,
                blobRoot: host.socketPath == LocalEndpoint.socketPath()
                    ? URL(fileURLWithPath: LocalEndpoint.dataDirectory).appendingPathComponent("blobs") : nil
            ))
            .environment(\.veilImageQuote, imageQuoteAction)
            .environment(\.veilOpenFileLink, viewport.openFileLinkAction)
            .environment(\.veilOpenWebURL, viewport.openWebURLAction)
            .environment(\.veilOpenBrowser, viewport.openBrowserAction)
            .scrollIndicators(.automatic)
            .contentMargins(.bottom, dockHeight + 8, for: .scrollIndicators)
            // Follow new output only when the reader is already at the bottom;
            // agent activity never moves someone's reading position (§5.10).
            .onChange(of: store.timelineRevision) {
                viewport.perform(viewport.follow.handleContentSignal(), proxy: proxy)
            }
            .onChange(of: scrollToBottomToken) {
                viewport.jumpToBottom(proxy: proxy, animated: false)
            }
            .onDisappear { store.observePrepends(for: viewport, nil) }
            .onAppear {
                viewport.observePrepends(in: store, expandedTurns: $expandedTurns, proxy: proxy)
                if viewport.restoredThreadID == store.threadID {
                    if viewport.atBottom {
                        viewport.jumpToBottom(proxy: proxy, animated: false)
                    } else if let anchor = viewport.hiddenScrollAnchor {
                        viewport.follow.pauseFollowing()
                        let epoch = viewport.navigationEpoch
                        Task { await viewport.settle(anchor, proxy: proxy, epoch: epoch) }
                    }
                } else {
                    viewport.restoredThreadID = store.threadID
                    restoreViewState(for: store.threadID, proxy: proxy)
                }
            }
            .modifier(ThreadFindPresentation(onFind: {
                attachFindObserver()
                find.open(presentation: store.timeline, workspaceRoot: workspaceRoot)
            }) {
                if find.isOpen {
                    TimelineFindOverlay(
                        find: find, store: store, viewport: viewport, proxy: proxy,
                        expandedTurns: expandedTurns, focusRequest: window.findRequest,
                        workspaceRoot: workspaceRoot,
                        revealRow: { revealMatchedRow($0, proxy: proxy) },
                        onClose: {
                            detachFindObserver()
                            viewport.closeFind(find, proxy: proxy)
                            window.focusComposer()
                        }
                    )
                    .padding(.top, 10)
                    .padding(.horizontal, inset)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            })
            .overlay(alignment: .leading) {
                if messages.count > 1 {
                    TurnScrubber(timeline: store.timeline, positions: viewport.positions) { id in
                        viewport.jumpToRow(id, anchor: .top, proxy: proxy)
                    }
                    // Keep the drag target off selectable text in narrow splits.
                    .frame(width: min(24, inset))
                    .padding(.leading, max(0, inset - 26))
                    .padding(.bottom, dockHeight)
                }
            }
            .overlay(alignment: .bottom) { bottomOverlays(proxy: proxy) }
            .modifier(PendingItemScrollModifier(store: store, viewport: viewport, proxy: proxy))
            .task(id: progressTarget) {
                guard let target = progressTarget else { return }
                let epoch = viewport.navigationEpoch
                defer { if progressTarget == target { progressTarget = nil } }
                while store.timeline.scrollRowID(for: target) == nil, store.hasMoreBefore {
                    guard !Task.isCancelled, epoch == viewport.navigationEpoch else { return }
                    if !(await store.loadEarlier(shouldApply: {
                        epoch == viewport.navigationEpoch && progressTarget == target
                    })) { break }
                }
                guard !Task.isCancelled, epoch == viewport.navigationEpoch else { return }
                guard let row = store.timeline.scrollRowID(for: target) else {
                    progressTargetMissing = true
                    return
                }
                let details = window.threadViewStates[store.threadID]?.details ?? viewport.details
                details.revealCommand(target, in: row)
                revealMatchedRow(row, proxy: proxy)
            }
        }
    }

    // MARK: Requests, status and composer

    private func bottomDock(availableHeight: CGFloat, inset: CGFloat, draft: ThreadDraftModel, dockedPlan: VPItem?) -> some View {
        @Bindable var draft = draft
        let errorThread = thread.flatMap {
            $0.hasStatusError && [.failed, .cannotRun, .limited, .interrupted].contains($0.status) ? $0 : nil
        }
        let hasRequests = !store.openRequests.isEmpty || !host.requestDrafts.withdrawnNotices(for: store.threadID).isEmpty
        let showsDeliveryStatus = host.connection != .connected || draft.pending != nil || !draft.saved.isEmpty || draft.saveFailed
        let maxRequestHeight = min(availableHeight / 2, requestHeight > 0 ? requestHeight : .infinity)
        let activeQuestionOpen: Bool = {
            guard let activeID = host.requestDrafts.activeRequestID(for: store.threadID, among: store.openRequests),
                  let active = store.openRequests.first(where: { $0.id == activeID }),
                  active.kind == .question else { return false }
            return !host.requestDrafts.draft(for: active.id).isCollapsed
        }()
        return VStack(spacing: 12) {
            if errorThread != nil || hasRequests || showsDeliveryStatus || showsExecutionQueue {
                // Keep the same answer fields mounted as the window resizes.
                // Long requests scroll independently of both editor and timeline.
                ScrollView {
                    VStack(spacing: 12) {
                        if let errorThread {
                            let dismiss: (() -> Void)? = errorThread.status == .interrupted && errorThread.statusError.code == VPErrorCode.turnInterruptedByRestart
                                ? { Task { await host.dismissRestartInterruption(thread: store.threadID) } }
                                : nil
                            let needsSetup = errorThread.statusError.recovery.contains(where: {
                                if case .runSetup = $0.kind { true } else { false }
                            })
                            let lastTurn = latestOwnTurn
                            let failedTurnID = lastTurn?.status == .failed && lastTurn?.rolledBack == false ? lastTurn?.id : nil
                            let canRetryFailed = errorThread.status == .failed
                                && canPrepareResend
                                && !preparingRollback
                                && errorThread.restartTurnID.isEmpty
                                && !needsSetup
                                && failedTurnID.flatMap { retryOptions($0) }?.canRetrySame == true
                            let retryFailed: (() -> Void)? = if canRetryFailed, let failedTurnID {
                                { requestRetryTurn(failedTurnID, route: nil) }
                            } else {
                                nil
                            }
                            StatusBanner(thread: errorThread, openAgents: { window.go(.agents) }, onRetry: retryFailed, onDismiss: dismiss)
                                .disabled(host.connection != .connected)
                        }
                        if hasRequests {
                            if host.requestDrafts.activeApproval(in: store.threadID, among: store.openRequests) {
                                ApprovalGuide()
                            }
                            RequestDockView(
                                threadID: store.threadID,
                                requests: store.openRequests,
                                draftStore: host.requestDrafts,
                                respond: { id, decision in await host.respond(request: id, decision: decision) }
                            )
                            .disabled(host.connection != .connected)
                            .environment(\.veilOpenBrowser, viewport.openBrowserAction)
                            .environment(\.veilBrowserVisible, window.rightPane(for: store.threadID) == .tools && window.splitThreadID == nil && window.isShowingBrowser(for: store.threadID))
                        }
                        if showsDeliveryStatus {
                            ConversationDeliveryStatus(draft: draft, store: store, retry: submit)
                        }
                        if showsExecutionQueue {
                            QueuedTurnsStrip(
                                items: queuedDisplayItems,
                                waitingForReset: thread?.status == .limited,
                                canSteer: canSteerActiveTurn,
                                onMove: { turnID, move in
                                    Task { await host.reorderQueuedTurn(thread: store.threadID, turnID: turnID, move: move) }
                                },
                                onSteer: { turnID in
                                    Task { _ = await host.cancelQueuedTurn(thread: store.threadID, turnID: turnID, steer: true) }
                                },
                                onCancel: { turnID in
                                    Task { _ = await host.cancelQueuedTurn(thread: store.threadID, turnID: turnID, steer: false) }
                                }
                            )
                            .disabled(host.connection != .connected)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { ($0.size.height * 2).rounded() / 2 } action: { requestHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(minHeight: min(104, maxRequestHeight), maxHeight: maxRequestHeight)
            }
            if let thread, !thread.pipelineTemplate.isEmpty {
                PipelineControls(thread: thread)
            } else if let thread, let parent = host.shell[thread: thread.parentThreadID], !parent.pipelineTemplate.isEmpty {
                Button("pipeline.return") { window.go(.thread(parent.id)) }.padding()
            } else if let thread {
                VStack(spacing: 0) {
                    if let dockedPlan {
                        PlanPanel(item: dockedPlan, threadStatus: planThreadStatus, currentTurnID: currentTurnID,
                                  maxHeight: 320, expandedPlanID: $expandedPlanID)
                            .padding(.bottom, 10)
                    }
                    TaskComposerBanner(thread: thread) {
                        guard !thread.taskID.isEmpty else { return }
                        Task {
                            if await host.reopenTask(id: thread.taskID) != nil {
                                send()
                            }
                        }
                    }
                    ComposerCard(draft: $draft.text, attachments: $draft.attachments, threadRefs: $draft.threadRefs, roleID: $draft.roleID, roles: chat == nil ? OrchestrationRecommendations.selectable(orchestration) : [], route: $draft.route, reviewComments: $draft.reviewComments,
                                 browserPageRefs: $draft.browserPageRefs, browserAnnotations: $draft.browserAnnotations,
                                 workspace: thread.workspacePath.isEmpty ? nil : thread.workspacePath, fileThreadID: thread.id, projectID: thread.projectID.isEmpty ? nil : thread.projectID,
                                 chat: chat,
                                 placeholder: chat?.placeholder ?? String(localized: "composer.placeholder.agent \(provider.map(VeilLabels.instance) ?? VeilLabels.driver(thread.driver))"),
                                 provider: provider, mode: thread.runtimeMode, selection: thread.selection, inThread: true, running: running, limited: thread.status == .limited,
                                 canSteer: canSteerActiveTurn && !pendingModelSwitch, pendingModelSwitch: pendingModelSwitch,
                                 activeProvider: store.activeTurn.flatMap { host.shell.providers[$0.selection.instanceID] }, canStop: canStop && host.connection == .connected,
                                 enabled: canStartMessage,
                                 changeMode: { mode in Task { await host.setSelection(thread: thread.id, runtimeMode: mode) } },
                                 changeSelection: { selection in choose(selection, for: thread) },
                                 send: { send() }, sendQueued: { send(queue: true) }, stop: stop) {
                        if thread.hasContextUsage {
                            ContextUsageButton(usage: thread.contextUsage)
                        }
                        if let chat {
                            ChatDispatchTaskButton(chat: chat, draft: draft, enabled: canStartMessage)
                        }
                    }
                        .opacity(activeQuestionOpen ? 0.65 : 1)
                        .zIndex(1)
                }
            }
        }
        .task(id: "\(store.threadID)|\(host.isConnected)|\(host.orchestrationRevision)") {
            guard thread?.parentThreadID.isEmpty != false else { orchestration = nil; return }
            let result = await host.orchestration(thread: store.threadID)
            if !Task.isCancelled { orchestration = result }
        }
        .frame(maxWidth: VeilTheme.Metrics.conversationMaxWidth)
        .padding(.bottom, 20)
        .background {
            // Soften text as it passes under the top edge, including when a
            // request is open. Keep the gaps between controls free of text.
            VStack(spacing: 0) {
                LinearGradient(colors: [VeilTheme.background.opacity(0), VeilTheme.background],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 44)
                VeilTheme.background
            }
            .padding(.top, -24)
            .allowsHitTesting(false)
        }
        .padding(.horizontal, inset)
        .frame(maxWidth: .infinity)
    }

    private var imageQuoteAction: ImageQuoteAction? {
        guard hasComposer else { return nil }
        let threadID = store.threadID
        let secondary = isSecondarySplitPane
        return ImageQuoteAction(threadID: threadID) { [host, window] url in
            host.quoteImage(url, in: threadID)
            if !secondary { window.focusComposer() }
        }
    }

    var hasComposer: Bool {
        guard let thread, thread.pipelineTemplate.isEmpty else { return false }
        if let parent = host.shell[thread: thread.parentThreadID], !parent.pipelineTemplate.isEmpty { return false }
        return true
    }

    var canStartMessage: Bool {
        host.connection == .connected && !host.changingDelivery && !preparingRollback && host.draft(for: store.threadID).pending == nil
    }

    private func send(queue: Bool = false) {
        guard canStartMessage else { return }
        let draft = host.draft(for: store.threadID)
        let automatic = !queue && host.defaultDelivery == .steer && draft.roleID.isEmpty && draft.route == nil
            && canSteerActiveTurn && !pendingModelSwitch
        let mode: VPDelivery = automatic ? .automatic : .queue
        let memberID = chat?.mentionedMemberID(in: draft.text) ?? ""
        if let message = draft.beginSend(threadID: store.threadID, delivery: mode, memberID: memberID) {
            submit(message)
        }
    }

    func submit(_ message: OutgoingMessage) {
        let draft = host.draft(for: store.threadID)
        scrollToBottomToken &+= 1
        Task { await host.send(message, from: draft) }
    }

    private func stop() { Task { await host.interrupt(thread: store.threadID) } }

    /// Another agent takes the thread over from the next message (MA-21); a
    /// permission mode it lacks changes with it, as the picker said (MA-25).
    private func choose(_ selection: VPModelSelection, for thread: VPThreadSummary) {
        let runtimeMode = host.shell.providers[selection.instanceID].flatMap {
            ModelPickerSwitchDiff.modeChange(from: thread.selection.instanceID, to: $0, mode: thread.runtimeMode, inThread: true)
        }
        Task { await host.setSelection(thread: thread.id, selection: selection, runtimeMode: runtimeMode) }
    }
}

struct ThreadActionsMenu: View {
    @Environment(HostStore.self) private var host
    let thread: VPThreadSummary

    var body: some View {
        Menu { ThreadActions(thread: thread) } label: {
            Image(systemName: "ellipsis").font(.system(size: 13)).frame(width: 28, height: 26).contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(HoverHighlightStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(VeilTheme.secondaryText)
        .help(Text("topbar.actions"))
        .accessibilityLabel(Text("topbar.actions"))
        .disabled(host.connection != .connected)
        .accessibilityIdentifier("thread.actions")
    }
}

/// Read streaming items here so a token only invalidates the footer and its
/// activity row, without rebuilding the surrounding conversation.
private struct ConversationWorkFooter: View {
    let store: ThreadStore
    let thread: VPThreadSummary?
    let workspaceRoot: String?
    let awaitingUser: Bool
    let offline: Bool

    var body: some View {
        if let footer = store.timeline.workFooter(
            thread: thread, turn: store.activeTurn, workspaceRoot: workspaceRoot,
            awaitingUser: awaitingUser, offline: offline, activeSubagentCount: activeSubagentCount
        ) {
            BottomLiveStatusView(footer.status) { id in
                Task { await store.loadFullText(itemID: id) }
            }
            if footer.offline { BottomLiveStatusView(.offline) }
        }
    }

    private var activeSubagentCount: Int {
        guard let activeTurn = store.activeTurn?.id else { return 0 }
        return store.nativeSubagents.filter {
            $0.status == .inProgress && ($0.turnID.isEmpty || $0.turnID == activeTurn)
        }.count
    }
}
