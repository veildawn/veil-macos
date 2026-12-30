import AppKit
import Foundation
import Observation
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// What the main area shows.
enum Route: Hashable, Sendable, WindowNavigationRoute {
    case home
    case compose(projectID: String?, fromHome: Bool = false)
    case thread(String)
    case board
    case scheduled
    case agents
    case usage
    case library(AgentLibrarySection)
    /// MA-50. Both destinations are gated by the host’s team.v1 capability.
    case chats(chatID: String?)
    case members

    var threadID: String? {
        if case let .thread(id) = self { id } else { nil }
    }

    var newThreadProjectID: String? {
        if case let .compose(projectID, _) = self { projectID } else { nil }
    }

    var isConversation: Bool {
        switch self {
        case .compose, .thread: true
        case .home, .board, .scheduled, .agents, .usage, .library, .chats, .members: false
        }
    }

    var isChats: Bool {
        if case .chats = self { true } else { false }
    }

    var hasComposer: Bool { isConversation }

    static func threadRoute(_ id: String) -> Route { .thread(id) }
    static var defaultConversationRoute: Route { .compose(projectID: nil) }
    static var initialRoute: Route { .home }

    var persistedToken: String {
        switch self {
        case .home: "home"
        case let .compose(pid, fromHome): fromHome ? "homeDraft" : "newThread:\(pid ?? "")"
        case let .thread(id): "thread:\(id)"
        case .board: "board"
        case .scheduled: "scheduled"
        case .agents: "agents"
        case .usage: "usage"
        case let .library(section): "library:\(section.rawValue)"
        case let .chats(cid): "chats:\(cid ?? "")"
        case .members: "members"
        }
    }

    static func fromPersistedToken(_ token: String) -> Route? {
        if token == "home" { return .home }
        if token == "homeDraft" { return .compose(projectID: nil, fromHome: true) }
        if token == "board" { return .board }
        if token == "scheduled" { return .scheduled }
        if token == "agents" { return .agents }
        if token == "usage" { return .usage }
        if token == "members" { return .members }
        if token.hasPrefix("newThread:") {
            let pid = String(token.dropFirst("newThread:".count))
            return .compose(projectID: pid.isEmpty ? nil : pid)
        }
        if token.hasPrefix("thread:") {
            let id = String(token.dropFirst("thread:".count))
            return id.isEmpty ? nil : .thread(id)
        }
        if token.hasPrefix("library:"), let section = AgentLibrarySection(rawValue: String(token.dropFirst("library:".count))) {
            return .library(section)
        }
        if token.hasPrefix("chats:") {
            let cid = String(token.dropFirst("chats:".count))
            return .chats(chatID: cid.isEmpty ? nil : cid)
        }
        return nil
    }
}

/// The open main windows, in creation order (MAC-01). Menu commands act on
/// the key window; notification clicks on the frontmost one.
@MainActor
enum WindowRegistry {
    private struct Entry { weak var model: WindowModel? }
    private struct LaunchDraftClaim {
        let key: String
        weak var model: WindowModel?
    }
    private static var entries: [Entry] = []
    private static var launchDraftClaims: [LaunchDraftClaim] = []
    private static let launchDraftWindowKeyPrefix = "\(LaunchDraftStorage.defaultKey).window."

    static func register(_ model: WindowModel) {
        entries.removeAll { $0.model == nil }
        if !entries.contains(where: { $0.model === model }) { entries.append(Entry(model: model)) }
    }

    /// Assigns an isolated persistence slot for a window's creation draft (MAC-20).
    /// Restored scenes keep their persisted key when unoccupied; the first active
    /// window without a stored key claims the legacy default key; additional windows
    /// receive fresh unique keys so they start blank and never share storage.
    static func claimLaunchDraftKey(
        for model: WindowModel,
        preferredKey: String?,
        defaults: UserDefaults = .standard
    ) -> String {
        launchDraftClaims.removeAll { $0.model == nil }

        if let existing = launchDraftClaims.first(where: { $0.model === model }) {
            return existing.key
        }

        let candidate = preferredKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !candidate.isEmpty,
           !launchDraftClaims.contains(where: { $0.key == candidate && $0.model !== model }) {
            launchDraftClaims.append(LaunchDraftClaim(key: candidate, model: model))
            return candidate
        }

        if launchDraftClaims.isEmpty {
            let key = LaunchDraftStorage.defaultKey
            launchDraftClaims.append(LaunchDraftClaim(key: key, model: model))
            return key
        }

        var key: String
        repeat {
            key = "\(launchDraftWindowKeyPrefix)\(UUID().uuidString.lowercased())"
        } while launchDraftClaims.contains(where: { $0.key == key }) || defaults.object(forKey: key) != nil
        launchDraftClaims.append(LaunchDraftClaim(key: key, model: model))
        return key
    }

    static func releaseLaunchDraftKey(for model: WindowModel) {
        launchDraftClaims.removeAll { $0.model == nil || $0.model === model }
    }

    /// The window keyboard input and menu commands belong to.
    static var key: WindowModel? { all().first { $0.nsWindow?.isKeyWindow == true } }

    /// Side-effect-free owner for global alerts and onboarding across multi-window sessions.
    static var preferredOwner: WindowModel? {
        key ?? all().first { $0.nsWindow?.isVisible == true } ?? all().first
    }

    /// The window a notification click belongs to: the key window, else the
    /// frontmost visible one, brought forward.
    static var frontmost: WindowModel? {
        if let key { return key }
        guard let model = all().first(where: { $0.nsWindow?.isVisible == true || $0.nsWindow?.isMiniaturized == true }) else { return nil }
        model.nsWindow?.deminiaturize(nil)
        model.nsWindow?.makeKeyAndOrderFront(nil)
        return model
    }

    static func showingThread(_ id: String) -> WindowModel? {
        all().first { model in
            model.selectedThread == id || model.splitThreadID == id || model.route == .chats(chatID: id)
                || model.chatTasks.values.contains(id)
        }
    }

    static func closeThreads(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for model in all() {
            model.closeThreads(ids)
        }
    }

    static func closeProject(_ projectID: String, threadIDs: Set<String> = []) {
        for model in all() {
            model.closeProject(projectID, threadIDs: threadIDs)
        }
    }

    private static func all() -> [WindowModel] {
        entries.removeAll { $0.model == nil }
        return entries.compactMap(\.model)
    }
}

/// MAC-01. The overview cards and the tools sidebar are mutually exclusive.
typealias RightPane = ThreadRightPane

typealias Inspector = InspectorTool

/// Per-window navigation and layout state. Layout choices are device
/// preferences and persist locally (OPS-01).
@MainActor @Observable
final class WindowModel {
    @ObservationIgnored let fileDrafts = FileEditDraftStore()

    /// Per-thread timeline disclosures and scroll position remembered across tab switches.
    struct ThreadViewMemory {
        var expandedTurns: Set<String> = []
        var expandedActivityGroups: Set<String> = []
        var atBottom: Bool = true
        var anchor: TimelineAnchor?
        var scrollFraction: CGFloat = 1
        let historyMeasurements: TimelineHistoryMeasurements
        let details: TimelineDetails
    }

    struct PendingBrowserURL: Equatable {
        let id = UUID()
        let threadID: String
        let url: String
    }

    struct ThreadSheetTarget: Identifiable, Equatable {
        let thread: VPThreadSummary
        var id: String { thread.id }
    }

    var providerSetup: ProviderSetupSheet?
    var scheduledTaskEditor: ScheduledTaskEditorTarget?
    var pendingPromptLink: PromptLink?
    var pendingBrowserURL: PendingBrowserURL?
    /// Per-window shared creation draft across the launch page, Board and Members (MAC-20).
    var launchDraft: LaunchDraft {
        didSet { persistLaunchDraftIfNeeded() }
    }
    var homeLaunchConfirmation: LaunchOutcome?
    /// Presented task detail sheet/popover from Home, Chat, or Command Palette (MA-72).
    var presentedTaskID: String?
    /// Active thread rename sheet (THR-18).
    var renamingThread: ThreadSheetTarget?
    /// Active "Convert Thread to Task" sheet (THR-19).
    var convertingThreadToTask: ThreadSheetTarget?
    /// Target item ID to scroll to when opening a thread (round start or chat source message, MA-64, MA-93).
    var pendingScrollItemID: String?
    /// Optional member filter set when jumping from Members -> "View All Tasks" on Board (MA-96).
    var boardMemberFilterID: String?
    /// Transient, per-window presentation. Never persist a Home jump as a board preference.
    var boardActivity: BoardActivity?
    var boardTaskID: String?
    @ObservationIgnored var threadViewStates: [String: ThreadViewMemory] = [:]
    var showingCommands = false
    var showingWhatsNew = false
    var showingHistoryImport = false
    /// Return to the same conversation and profile when switching rail destinations.
    var lastChatID: String?
    // Navigation state belongs to this window; never persist message contents here.
    var chatPanels: [String: Bool] = [:]
    var chatTasks: [String: String] = [:]
    var selectedMemberID: String?
    // Every retained conversation lays out its toolbar and inspector for
    // the split. Primary navigation only affects that layout when it also
    // closes the split, including on Back, Forward or thread removal.
    private var navigation = WindowNavigation<Route>(route: .home) {
        didSet {
            updateSelection(navigation.selectedThread)
            if displayedSplit != navigation.splitThreadID { displayedSplit = navigation.splitThreadID }
        }
    }
    // Every mounted sidebar row needs its own selection bit. A move between
    // two threads should only wake the previous and next rows, even if Back,
    // Forward or closing a project caused it. Keep no registry of row IDs.
    @ObservationIgnored private let selectionChanges = ObservationRegistrar()
    @ObservationIgnored private var displayedThreadID: String?

    subscript(selected id: String) -> Bool {
        selectionChanges.access(self, keyPath: \.[selected: id])
        return displayedThreadID == id
    }

    private func updateSelection(_ id: String?) {
        let previous = displayedThreadID
        guard previous != id else { return }
        if let previous { selectionChanges.willSet(self, keyPath: \.[selected: previous]) }
        if let id { selectionChanges.willSet(self, keyPath: \.[selected: id]) }
        withMutation(keyPath: \.selectedThread) { displayedThreadID = id }
        if let id { selectionChanges.didSet(self, keyPath: \.[selected: id]) }
        if let previous { selectionChanges.didSet(self, keyPath: \.[selected: previous]) }
    }

    private var displayedSplit: String?
    var splitThreadID: String? {
        get { displayedSplit }
        set { if newValue != displayedSplit { navigation.splitThreadID = newValue } }
    }
    var route: Route { navigation.route }
    var back: [Route] { navigation.back }
    var forward: [Route] { navigation.forward }
    /// Bumped to ask the visible composer for keyboard focus.
    private(set) var focusRequest = 0
    private var pendingComposerFocusAfterCommandsDismiss = false
    /// Bumped by `⌘F` to open the in-thread timeline find bar.
    private(set) var findRequest = 0
    /// Per-thread unified right-sidebar tab deck, remembered across thread switches.
    var inspectorDecks: [String: InspectorTabDeck] = [:]
    private var rightPanes = ThreadRightPanes()
    @ObservationIgnored private var progressSelections: [String: ThreadProgressSelection] = [:]
    @ObservationIgnored private var initialInspectorTabIDs: [String: UUID] = [:]
    private var browserPresentation = BrowserPresentationTracker()
    @ObservationIgnored private var devicePresentation = MobilePresentationTracker()
    var pendingDevices = [String: VPMobileDevice]()
    /// The window this model belongs to; captured once the view is in it.
    let surfaceWindows = SurfaceWindows()
    @ObservationIgnored weak var nsWindow: NSWindow?

    var sidebarVisible: Bool { didSet { defaults.set(sidebarVisible, forKey: Keys.sidebar) } }
    /// Whether the thread/project sidebar list is currently shown.
    /// Global pages (board, agents, usage, library) hide it and keep only the icon rail.
    var showsSidebarList: Bool { route.isConversation && sidebarVisible }
    var rightPane: RightPane? { rightPanes.pane(for: selectedThread) }
    var isInspectorExpanded: Bool { rightPanes.isExpanded(for: selectedThread) }
    var sidebarWidth: Double {
        didSet {
            // A drag sets this on every mouse move. Hold it like the route below.
            Self.pendingSidebarWidth = sidebarWidth
            Self.sidebarWidthWrite?.cancel()
            Self.sidebarWidthWrite = Task {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard !Task.isCancelled else { return }
                Self.sidebarWidthWrite = nil
                Self.flushSidebarWidth()
            }
        }
    }
    private var reviewWidths: [String: Double] = [:]
    private let initialReviewWidth: Double

    func reviewWidth(for id: String) -> Double { reviewWidths[id] ?? initialReviewWidth }

    func setReviewWidth(_ width: Double, for id: String) {
        reviewWidths[id] = width
        defaults.set(width, forKey: Keys.reviewWidth)
    }

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private(set) var launchDraftStorageKey: String?
    @ObservationIgnored private var lastSavedLaunchDraftSnapshot: LaunchDraftSnapshot?
    @ObservationIgnored private var isRestoringLaunchDraft = false
    @ObservationIgnored private var hasPendingPreBindLaunchDraft = false
    private enum Keys {
        static let sidebar = "layout.sidebar.visible"
        static let width = "layout.sidebar.width"
        static let reviewWidth = "layout.review.width"
        static let startupRoute = "startup.route"
        static let lastRoute = "startup.last_route"
    }

    // A defaults write invalidates AppStorage across the app. Coalesce rapid
    // navigation across all windows, keeping the latest destination available
    // immediately to new windows and flushing it on quit.
    private static var pendingLastRoute: String?
    private static var lastRouteWrite: Task<Void, Never>?

    private func rememberRoute() {
        Self.pendingLastRoute = route.persistedToken
        Self.lastRouteWrite?.cancel()
        Self.lastRouteWrite = Task {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled else { return }
            Self.lastRouteWrite = nil
            Self.flushLastRoute()
        }
    }

    static func flushLastRoute() {
        lastRouteWrite?.cancel()
        lastRouteWrite = nil
        guard let token = pendingLastRoute else { return }
        pendingLastRoute = nil
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Keys.lastRoute) != token {
            defaults.set(token, forKey: Keys.lastRoute)
        }
    }

    private static var pendingSidebarWidth: Double?
    private static var sidebarWidthWrite: Task<Void, Never>?

    static func flushSidebarWidth() {
        sidebarWidthWrite?.cancel()
        sidebarWidthWrite = nil
        guard let width = pendingSidebarWidth else { return }
        pendingSidebarWidth = nil
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Keys.width) as? Double != width {
            defaults.set(width, forKey: Keys.width)
        }
    }

    init() {
        launchDraft = LaunchDraft()
        sidebarVisible = defaults.object(forKey: Keys.sidebar) as? Bool ?? true
        // A window opened during a drag takes the width being dragged to.
        sidebarWidth = Self.pendingSidebarWidth
            ?? defaults.object(forKey: Keys.width) as? Double
            ?? Double(VeilTheme.Metrics.sidebarDefaultWidth)
        initialReviewWidth = defaults.object(forKey: Keys.reviewWidth) as? Double ?? 560
        let pref = defaults.string(forKey: Keys.startupRoute) ?? "home"
        if pref == "last", let saved = Self.pendingLastRoute ?? defaults.string(forKey: Keys.lastRoute),
           let restored = Route.fromPersistedToken(saved) {
            navigation = WindowNavigation<Route>(route: restored)
        } else {
            navigation = WindowNavigation<Route>(route: .home)
        }
        displayedThreadID = navigation.selectedThread
    }

    /// Binds this window to its isolated launch draft storage key once the scene appears.
    /// Called from view appearance (never `init`) so transient SwiftUI view constructions
    /// do not claim slots or read/overwrite another window's draft.
    @discardableResult
    func bindLaunchDraftStorage(preferredKey: String) -> String {
        if let existingKey = launchDraftStorageKey {
            let resolvedKey = WindowRegistry.claimLaunchDraftKey(
                for: self,
                preferredKey: existingKey,
                defaults: defaults
            )
            if resolvedKey != existingKey {
                launchDraftStorageKey = resolvedKey
                let snapshot = launchDraft.snapshot
                lastSavedLaunchDraftSnapshot = snapshot
                LaunchDraftStorage.save(launchDraft, to: defaults, key: resolvedKey)
            }
            return resolvedKey
        }

        let resolvedKey = WindowRegistry.claimLaunchDraftKey(
            for: self,
            preferredKey: preferredKey,
            defaults: defaults
        )
        launchDraftStorageKey = resolvedKey

        if defaults.data(forKey: resolvedKey) != nil {
            var restored = LaunchDraftStorage.load(from: defaults, key: resolvedKey)
            let originalSnapshot = restored.snapshot
            if hasPendingPreBindLaunchDraft, restored.assignee == nil, let reconciledAssignee = launchDraft.assignee {
                restored.assignee = reconciledAssignee
                restored.runtimeMode = launchDraft.runtimeMode
            }
            isRestoringLaunchDraft = true
            launchDraft = restored
            isRestoringLaunchDraft = false
            hasPendingPreBindLaunchDraft = false
            lastSavedLaunchDraftSnapshot = restored.snapshot
            if restored.snapshot != originalSnapshot {
                LaunchDraftStorage.save(restored, to: defaults, key: resolvedKey)
            }
        } else if hasPendingPreBindLaunchDraft {
            hasPendingPreBindLaunchDraft = false
            lastSavedLaunchDraftSnapshot = launchDraft.snapshot
            LaunchDraftStorage.save(launchDraft, to: defaults, key: resolvedKey)
        } else {
            lastSavedLaunchDraftSnapshot = nil
        }

        return resolvedKey
    }

    func releaseLaunchDraftStorage() {
        WindowRegistry.releaseLaunchDraftKey(for: self)
    }

    private func persistLaunchDraftIfNeeded() {
        guard !isRestoringLaunchDraft else { return }
        let snapshot = launchDraft.snapshot
        guard let key = launchDraftStorageKey else {
            if snapshot != LaunchDraft().snapshot {
                hasPendingPreBindLaunchDraft = true
            }
            return
        }
        guard snapshot != lastSavedLaunchDraftSnapshot else { return }
        lastSavedLaunchDraftSnapshot = snapshot
        LaunchDraftStorage.save(launchDraft, to: defaults, key: key)
    }

    func openBoard(activity: BoardActivity? = nil, memberID: String? = nil) {
        boardActivity = activity
        boardMemberFilterID = memberID
        go(.board)
    }

    func rightPane(for threadID: String) -> RightPane? {
        rightPanes.pane(for: threadID)
    }

    func isInspectorExpanded(for threadID: String) -> Bool {
        rightPanes.isExpanded(for: threadID)
    }

    func progressSelection(for threadID: String) -> ThreadProgressSelection {
        if let saved = progressSelections[threadID] { return saved }
        // Only keep selections from this window's bounded set of open panes.
        progressSelections = progressSelections.filter { rightPanes.pane(for: $0.key) == .orchestration }
        let selection = ThreadProgressSelection()
        progressSelections[threadID] = selection
        return selection
    }

    func setRightPane(_ pane: RightPane?, for threadID: String) {
        rightPanes.setPane(pane, for: threadID)
    }

    func togglePane(_ pane: RightPane, for threadID: String, activeTurnID: String?) {
        if pane == .tools, rightPane(for: threadID) == .tools,
           inspectorDeck(for: threadID).activeTab?.content == .tool(.devices) {
            dismissDevicePresentation(for: threadID, activeTurnID: activeTurnID)
        }
        rightPanes.togglePane(pane, for: threadID)
    }

    func toggleExpandInspector(for threadID: String? = nil) {
        guard let target = threadID ?? selectedThread else { return }
        rightPanes.toggleExpanded(for: target)
    }

    func revealConversation() {
        if let id = selectedThread {
            rightPanes.collapseInspector(for: id)
        }
    }

    func consumeBrowserPresentation(space: VPBrowserSpace?, hostStartedAtMs: Int64, for threadID: String) -> BrowserPresentationDecision {
        browserPresentation.decide(for: threadID, space: space, hostStartedAtMs: hostStartedAtMs)
    }

    private func initialTabID(for threadID: String) -> UUID {
        if let existing = initialInspectorTabIDs[threadID] {
            return existing
        }
        let created = UUID()
        initialInspectorTabIDs[threadID] = created
        return created
    }

    func inspectorDeck(for threadID: String) -> InspectorTabDeck {
        inspectorDecks[threadID] ?? InspectorTabDeck(initialTabID: initialTabID(for: threadID))
    }

    func updateInspectorDeck(for threadID: String, _ mutate: (inout InspectorTabDeck) -> Void) {
        let base = inspectorDecks[threadID] ?? InspectorTabDeck(initialTabID: initialTabID(for: threadID))
        var updated = base
        mutate(&updated)
        guard updated != base else { return }
        inspectorDecks[threadID] = updated
        if inspectorDecks.count > 64,
           let oldest = inspectorDecks.keys.first(where: { $0 != threadID }) {
            inspectorDecks.removeValue(forKey: oldest)
            initialInspectorTabIDs.removeValue(forKey: oldest)
        }
    }

    func openTool(_ tool: InspectorTool, for threadID: String, fileQuery: String? = nil, filePath: String? = nil, fileLine: Int? = nil, fileEndLine: Int? = nil) {
        updateInspectorDeck(for: threadID) { deck in
            deck.openTool(tool, replacingTabID: deck.activeTab?.isNewTab == true ? deck.activeTab?.id : nil, fileQuery: fileQuery, filePath: filePath, fileLine: fileLine, fileEndLine: fileEndLine)
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func openNewTab(for threadID: String) {
        updateInspectorDeck(for: threadID) { deck in
            deck.openNewTab()
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func shouldPresentDevice(_ activity: MobilePresentation) -> Bool {
        devicePresentation.shouldPresent(activity)
    }

    func dismissDevicePresentation(for threadID: String, activeTurnID: String?) {
        pendingDevices.removeValue(forKey: threadID)
        if let activeTurnID {
            devicePresentation.dismiss(threadID: threadID, turnID: activeTurnID)
        }
    }

    func presentDevice(_ device: VPMobileDevice, for activity: MobilePresentation) {
        let threadID = activity.query.threadID
        guard shouldPresentDevice(activity), !device.id.isEmpty,
              device.kind == .simulator || device.kind == .emulator else { return }
        devicePresentation.didPresent(activity)
        let target = SurfaceWindows.Target.device(threadID, device.id)
        if surfaceWindows.contains(target) {
            surfaceWindows.show(target)
            return
        }
        pendingDevices[threadID] = device
        // Keep the conversation visible when following a different tool.
        // Respect an explicit expansion of the device viewer itself.
        if inspectorDeck(for: threadID).activeTab?.content != .tool(.devices) {
            rightPanes.collapseInspector(for: threadID)
        }
        openTool(.devices, for: threadID)
    }

    func presentBrowser(surfaceID: String?, pages: [String]? = nil, for threadID: String) {
        updateInspectorDeck(for: threadID) { deck in
            let replacing = deck.activeTab?.isNewTab == true ? deck.activeTab?.id : nil
            deck.requestBrowserFocus(surfaceID: surfaceID, replacingTabID: replacing)
            if let pages, !pages.isEmpty {
                deck.syncBrowserPages(surfaceIDs: pages, pendingOpenSurfaces: [], closingSurfaces: [])
            }
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func openBrowserURL(_ url: String, for threadID: String) {
        rightPanes.setPane(.tools, for: threadID)
        pendingBrowserURL = PendingBrowserURL(threadID: threadID, url: url)
    }

    func presentTerminal(_ id: String, for threadID: String) {
        updateInspectorDeck(for: threadID) { deck in
            let placeholder = deck.openTerminalPlaceholder()
            _ = deck.completeTerminalOpen(inTabID: placeholder, terminalID: id)
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func presentTerminal(for threadID: String) {
        updateInspectorDeck(for: threadID) { deck in
            let replacing = deck.activeTab?.isNewTab == true ? deck.activeTab?.id : nil
            deck.requestTerminalFocus(replacingTabID: replacing)
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func isShowingBrowser(for threadID: String) -> Bool {
        inspectorDeck(for: threadID).activeTab?.isBrowser == true
    }

    func toggleSplit(fallbackThreadID: String?) {
        guard let current = selectedThread else { return }
        if splitThreadID != nil {
            splitThreadID = nil
        } else if let fallbackThreadID, fallbackThreadID != current {
            rightPanes.collapseInspector(for: current)
            splitThreadID = fallbackThreadID
        }
    }

    func closeSplit() {
        splitThreadID = nil
    }

    var selectedThread: String? {
        access(keyPath: \.selectedThread)
        return displayedThreadID
    }
    var canGoBack: Bool { navigation.canGoBack }
    var canGoForward: Bool { navigation.canGoForward }

    func go(_ next: Route) {
        // A no-op mutating call still invalidates observers of navigation.
        if next != route, navigation.go(next) {
            rememberRoute()
            if next.hasComposer || next.isChats { focusComposer() }
        }
    }

    /// Home, task commands and the walkthrough open the same editor. Keep the
    /// origin separate from the editable intent so a task retains its source.
    func openLaunchDraft(_ intent: LaunchIntent? = nil) {
        if let intent { launchDraft.prepareForLaunch(intent) }
        if case .compose = route {
            focusComposer()
        } else {
            go(.compose(projectID: nil, fromHome: true))
        }
    }

    func beginNewThread(projectID: String? = nil) {
        let resume = launchDraft.hasContent
        // Like New Thread on Home, keep the draft but turn off task tracking.
        var draft = launchDraft
        draft.prepareForLaunch(.thread)
        if !resume, let projectID, !projectID.isEmpty {
            draft.selectProject(projectID)
        }
        launchDraft = draft

        if case .compose = route, resume || projectID == nil || route.newThreadProjectID == projectID {
            focusComposer()
        } else {
            go(.compose(projectID: resume ? nil : projectID))
        }
    }

    func goBack() {
        if navigation.goBack() { rememberRoute() }
    }

    func goForward() {
        if navigation.goForward() { rememberRoute() }
    }

    /// Leaves any global page for the most recent conversation view.
    func showConversations() {
        if navigation.showConversations() {
            // A dispatched task leaves its settings behind in the empty editor.
            if case .compose = route, !launchDraft.hasContent, launchDraft.effectiveIntent == .task {
                launchDraft.prepareForLaunch(.thread)
            }
            rememberRoute()
            focusComposer()
        }
    }

    func closeThreads(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let previousRoute = route
        let changed = navigation.closeThreads(ids)
        discardThreadState(for: ids)
        if changed, route != previousRoute {
            focusComposer()
        }
    }

    func closeProject(_ projectID: String, threadIDs: Set<String> = []) {
        let previousRoute = route
        let changed = navigation.closeProject(projectID, threadIDs: threadIDs)
        discardThreadState(for: threadIDs)
        if changed, route != previousRoute {
            focusComposer()
        }
    }

    private func discardThreadState(for ids: Set<String>) {
        surfaceWindows.discard(ids)
        rightPanes.discard(ids)
        browserPresentation.discard(ids)
        devicePresentation.discard(ids)
        for id in ids {
            pendingDevices.removeValue(forKey: id)
            reviewWidths.removeValue(forKey: id)
            threadViewStates.removeValue(forKey: id)
            inspectorDecks.removeValue(forKey: id)
            progressSelections.removeValue(forKey: id)
            initialInspectorTabIDs.removeValue(forKey: id)
        }
    }

    func focusComposer() { focusRequest += 1 }
    func scheduleComposerFocusAfterCommandsDismiss() {
        pendingComposerFocusAfterCommandsDismiss = true
    }

    func handleCommandsDismissed() {
        let shouldFocus = pendingComposerFocusAfterCommandsDismiss
        pendingComposerFocusAfterCommandsDismiss = false
        guard shouldFocus, presentedTaskID == nil, route.hasComposer else { return }
        focusComposer()
    }
    func openFind() {
        revealConversation()
        findRequest += 1
    }
}
