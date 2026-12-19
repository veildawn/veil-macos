import AppKit
import Observation
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

@MainActor @Observable
final class VisibleMessages {
    private(set) var ids: Set<String> = []

    func insert(_ id: String) {
        if !ids.contains(id) {
            ids.insert(id)
        }
    }

    func remove(_ id: String) {
        if ids.contains(id) {
            ids.remove(id)
        }
    }
}

extension View {
    func trackTimelineOffset(_ id: String, viewport: ConversationViewport, messages: VisibleMessages? = nil) -> some View {
        onGeometryChange(for: CGFloat?.self) { geometry in
            guard let bounds = geometry.bounds(of: .scrollView),
                  bounds.intersects(CGRect(origin: .zero, size: geometry.size)) else { return nil }
            return -bounds.minY.rounded()
        } action: { offset in
            viewport.measure(id, offset: offset)
            if offset != nil { messages?.insert(id) }
            else { messages?.remove(id) }
        }
        .onDisappear {
            viewport.unmount(id)
            messages?.remove(id)
        }
    }

    @ViewBuilder
    func initialTimelinePosition(_ memory: WindowModel.ThreadViewMemory?, following: Bool) -> some View {
        if #available(macOS 15, *) {
            // Start near the saved row before ScrollViewReader refines its
            // position. Keep the tail anchored during background prepends.
            let y = memory?.atBottom == false ? memory?.scrollFraction ?? 0 : 1
            defaultScrollAnchor(UnitPoint(x: 0.5, y: y), for: .initialOffset)
                .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
        } else {
            self
        }
    }
}

struct TimelineAnchor: Equatable {
    var id: String
    var offset: CGFloat
}

/// Non-observable scroll, visibility, and action coordinator for `ThreadPageContent`.
/// Keeping scroll range, visible row tracking, and environment action tokens out of
/// SwiftUI `@State` prevents scroll/layout feedback loops and preserves `.equatable()`
/// barriers across all descendant `InlineText` and `ActivityGroupView` subtrees.
@MainActor
final class ConversationViewport {
    let historyMeasurements = TimelineHistoryMeasurements()
    let details = TimelineDetails()
    var scrollTracker = AutoScrollTracker(following: true)
    var atBottom: Bool { scrollTracker.isFollowing }
    var scrollRange: CGFloat { scrollTracker.scrollRange }
    private var visibleOffsets: [String: CGFloat] = [:]
    // Child disappearance can precede the page's onDisappear. Keep the
    // last measured reading position independently of the mounted views.
    private var lastAnchor: TimelineAnchor?
    private var anchorUpdateScheduled = false
    var readingAnchor: TimelineAnchor? { currentAnchor ?? lastAnchor }
    private var currentAnchor: TimelineAnchor? {
        visibleOffsets.min(by: { $0.value < $1.value }).map { TimelineAnchor(id: $0.key, offset: $0.value) }
    }
    var hiddenScrollAnchor: TimelineAnchor?
    weak var scrollView: NSScrollView?

    func measure(_ id: String, offset: CGFloat?) {
        visibleOffsets[id] = offset
        // Commit only after all geometry and disappearance callbacks for
        // this pass. The last callback may belong to an offscreen lazy row.
        guard !anchorUpdateScheduled else { return }
        anchorUpdateScheduled = true
        DispatchQueue.main.async {
            self.anchorUpdateScheduled = false
            if let anchor = self.currentAnchor { self.lastAnchor = anchor }
        }
    }

    func unmount(_ id: String) { visibleOffsets.removeValue(forKey: id) }

    func clearMeasurements() {
        visibleOffsets.removeAll()
        lastAnchor = nil
    }

    func settle(_ anchor: TimelineAnchor, proxy: ScrollViewProxy, epoch: Int) async {
        // SwiftUI estimates a lazy stack's row heights on the first jump.
        // Reconcile the actual row offset as text and code are measured.
        var stable = 0
        for frame in 0..<24 {
            guard !Task.isCancelled, navigationEpoch == epoch else { return }
            if let y = visibleOffsets[anchor.id], let scrollView {
                let delta = y - anchor.offset
                if abs(delta) <= 1 {
                    stable += 1
                    if stable >= 4 { return }
                } else {
                    stable = 0
                    let clip = scrollView.contentView
                    let next = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: delta))
                    if abs(next.minY - clip.bounds.minY) > 0.5 {
                        clip.scroll(to: next.origin)
                        scrollView.reflectScrolledClipView(clip)
                    }
                }
            } else if frame % 4 == 0 {
                proxy.scrollTo(anchor.id, anchor: .top)
            }
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
    }
    var restoredThreadID: String?
    var pendingRestore: TimelineAnchor?
    private var prependPosition: (epoch: Int, distance: CGFloat)?

    func loadEarlier(store: ThreadStore, expandedTurns: Set<String>, proxy: ScrollViewProxy) async {
        guard prependPosition == nil else { return }
        scrollTracker.pauseFollowing()
        let epoch = navigationEpoch
        let anchor = readingAnchor
        prependPosition = (epoch, scrollTracker.distanceFromBottom)
        // SwiftUI can publish the new range before AppKit has resized its
        // document. Correct the offset as soon as the new range is usable.
        let observer = scrollView?.documentView.map { document in
            NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                                                   object: document, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restorePrependPosition() }
            }
        }
        defer {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            prependPosition = nil
        }
        let limit = store.timeline.rows.first?.turnID.isEmpty == true ? 300 : 100
        guard await store.loadEarlier(limit: limit, purpose: .reading, shouldApply: { self.navigationEpoch == epoch }),
              navigationEpoch == epoch, let anchor,
              let id = store.timeline.readingRowID(for: anchor.id, expandedTurns: expandedTurns) else { return }
        // Let row geometry reflect the new clip origin before refining it.
        do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        await settle(.init(id: id, offset: anchor.offset), proxy: proxy, epoch: epoch)
    }

    var navigationEpoch = 0
    private var panelTransitions = 0

    func trackPanelTransition(_ transaction: inout Transaction) {
        guard transaction.animation != nil else { return }
        panelTransitions += 1
        transaction.addAnimationCompletion(criteria: .removed) { self.panelTransitions -= 1 }
    }

    func handleMetrics(_ metrics: ScrollViewportMetrics) -> AutoScrollTracker.Action {
        let observesPhases: Bool
        if #available(macOS 15, *) { observesPhases = true } else { observesPhases = false }
        return scrollTracker.handleMetrics(metrics, isResizing: panelTransitions > 0,
                                           observesScrollPhases: observesPhases, now: ProcessInfo.processInfo.systemUptime)
    }

    func handleScrollPhase(interacting: Bool) -> AutoScrollTracker.Action {
        scrollTracker.handleScrollPhase(interacting: interacting, now: ProcessInfo.processInfo.systemUptime)
    }

    func handleContentSignal() -> AutoScrollTracker.Action {
        scrollTracker.handleContentSignal(now: ProcessInfo.processInfo.systemUptime)
    }

    func requestScrollToBottom(animated: Bool) -> AutoScrollTracker.Action {
        scrollTracker.requestScrollToBottom(animated: animated, now: ProcessInfo.processInfo.systemUptime)
    }

    func perform(_ action: AutoScrollTracker.Action, proxy: ScrollViewProxy, reduceMotion: Bool) {
        switch action {
        case .none:
            return
        case let .scrollToBottom(animated):
            if animated && !reduceMotion {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private func restorePrependPosition() {
        guard let position = prependPosition, position.epoch == navigationEpoch, let scrollView else { return }
        let clip = scrollView.contentView
        var bounds = clip.bounds
        bounds.origin.y = scrollRange - position.distance
        let origin = clip.constrainBoundsRect(bounds).origin
        if abs(origin.y - bounds.origin.y) <= 1, abs(origin.y - clip.bounds.minY) > 0.5 {
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    func syncMetrics(_ metrics: ScrollViewportMetrics, proxy: ScrollViewProxy, reduceMotion: Bool, showsScrollToBottom: inout Bool) {
        // Apply the height delta in the layout pass that inserts the page.
        // The saved row then only needs refinement if grouping also changed.
        let previousRange = scrollRange
        let action = handleMetrics(metrics)
        if metrics.scrollRange != previousRange { restorePrependPosition() }
        if pendingRestore != nil { scrollTracker.pauseFollowing() }
        else { perform(action, proxy: proxy, reduceMotion: reduceMotion) }
        let shouldShow = scrollTracker.shouldShowJumpToBottom
        if showsScrollToBottom != shouldShow { showsScrollToBottom = shouldShow }
    }

    func syncScrollPhase(interacting: Bool, proxy: ScrollViewProxy, reduceMotion: Bool, showsScrollToBottom: inout Bool) {
        perform(handleScrollPhase(interacting: interacting), proxy: proxy, reduceMotion: reduceMotion)
        let shouldShow = scrollTracker.shouldShowJumpToBottom
        if showsScrollToBottom != shouldShow { showsScrollToBottom = shouldShow }
    }

    private weak var host: HostStore?
    private var fileLookup: Task<Void, Never>?
    weak var store: ThreadStore?
    weak var window: WindowModel?
    var thread: VPThreadSummary?
    var project: VPProject?
    var reduceMotion = false

    private(set) lazy var openFileLinkAction = MarkdownFileLinkAction(id: ObjectIdentifier(self)) { [weak self] ref in
        self?.openFileLink(ref)
    }

    private(set) lazy var openWebURLAction = MarkdownWebLinkAction(id: ObjectIdentifier(self)) { [weak self] url in
        self?.openWebURL(url) ?? false
    }

    private(set) lazy var openBrowserAction = TimelineVoidAction(id: ObjectIdentifier(self)) { [weak self] in
        self?.openBrowser()
    }

    func bind(
        host: HostStore,
        store: ThreadStore,
        window: WindowModel,
        thread: VPThreadSummary?,
        project: VPProject?,
        reduceMotion: Bool
    ) {
        if self.store !== store { fileLookup?.cancel() }
        self.host = host
        self.store = store
        self.window = window
        self.thread = thread
        self.project = project
        self.reduceMotion = reduceMotion
    }

    func openBrowser() {
        guard let store, let window else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            window.presentBrowser(surfaceID: nil, for: store.threadID)
        }
    }

    private func openWebURL(_ url: URL) -> Bool {
        guard let store, let window, BrowserPreferences.shouldOpenInBuiltInBrowser(url) else { return false }
        window.openBrowserURL(url.absoluteString, for: store.threadID)
        return true
    }

    private func openFileLink(_ ref: MarkdownFileReference) {
        fileLookup?.cancel()
        guard let store, let window else { return }
        let workspaceRoot = thread?.workspacePath.isEmpty == false ? thread?.workspacePath : nil
        let isGit = thread?.isGit(project: project) == true
        let changedPaths = isGit ? store.timeline.fileItems.filter(\.isAppliedFileChange).flatMap(\.fileChanges).map(\.path) : []
        let query = MarkdownFileLinks.inspectorPath(ref.path, workspaceRoot: workspaceRoot)
        guard !query.isEmpty else { return }
        let isExplicit = ref.path.hasPrefix("/") || ref.path.hasPrefix("~/")
        let direct = isExplicit || query.hasPrefix("~") || query.split(separator: "/").contains {
            $0 == ".." || $0 == "." || $0.lowercased() == ".git"
        }
        // Do not probe arbitrary absolute paths on the Mac. The host is the
        // authority for missing, inaccessible and out-of-workspace files.
        let resolution = direct ? nil : MarkdownFileLinks.resolve(ref, workspaceRoot: workspaceRoot, changedPaths: changedPaths)
        if direct || resolution?.diffPath != nil || resolution?.filePath != nil || host == nil {
            let path = resolution?.diffPath ?? query
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                window.openTool(.files, for: store.threadID, filePath: path, fileLine: ref.line, fileEndLine: ref.endLine)
            }
        } else if let host {
            // Short names can refer to a nested file. Keep ambiguous or
            // truncated results visible for manual selection.
            let threadID = store.threadID
            fileLookup = Task { [weak self, weak window] in
                let request = VPFileFindRequest.with {
                    $0.threadID = threadID
                    $0.query = query
                    $0.limit = 200
                }
                let response: VPFileFindResponse? = try? await host.request(.fileFind, request)
                guard !Task.isCancelled, self?.store?.threadID == threadID, let window else { return }
                if response?.paths.isEmpty != false {
                    window.openTool(.files, for: threadID, filePath: query, fileLine: ref.line, fileEndLine: ref.endLine)
                } else if let paths = response?.paths, paths.count < Int(request.limit),
                   let path = MarkdownFileLinks.uniqueMatch(for: query, in: paths) {
                    window.openTool(.files, for: threadID, filePath: path, fileLine: ref.line, fileEndLine: ref.endLine)
                } else {
                    window.openTool(.files, for: threadID, fileQuery: query)
                }
            }
        }
    }
}

/// Pointer and keyboard navigation share the same user-message order.
struct TurnScrubber: View {
    let timeline: TimelinePresentation
    let visibleMessages: VisibleMessages
    let jump: (String) -> Void
    @State private var hovered: Int?
    @FocusState private var focused: Bool

    private var messages: [VPItem] { timeline.userMessages }

    var body: some View {
        GeometryReader { geometry in
            let scale = TimelineScale(count: messages.count, availableHeight: geometry.size.height)
            let visible = visibleMessages.ids
            let current = messages.firstIndex { visible.contains($0.id) }
            let active = hovered.flatMap { messages.indices.contains($0) ? $0 : nil }
            let selected = active.map { scale.mark(for: $0) }
            let top = (geometry.size.height - scale.height) / 2
            let highlighted = Set(messages.indices.compactMap { visible.contains(messages[$0].id) ? scale.mark(for: $0) : nil })
            Canvas { context, _ in
                for mark in 0..<scale.marks {
                    let hot = selected == mark
                    let lit = highlighted.contains(mark)
                    let rect = CGRect(x: 2, y: 7 + scale.y(for: mark), width: hot ? 24 : lit ? 12 : 8, height: 2)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1),
                                 with: .color(hot ? VeilTheme.primaryText : lit ? VeilTheme.tickActive : VeilTheme.tick))
                }
            }
            .frame(width: 24, height: scale.height + 16)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case let .active(point): hovered = scale.index(at: point.y - 8)
                case .ended: hovered = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { hovered = scale.index(at: $0.location.y - 8) }
                .onEnded { event in
                    let index = scale.index(at: event.location.y - 8)
                    if messages.indices.contains(index) { jump(messages[index].id) }
                })
            .focusable()
            .focused($focused)
            .onChange(of: focused) { hovered = focused ? (current ?? 0) : nil }
            .onKeyPress(.upArrow) { hovered = max(0, (active ?? current ?? 0) - 1); return .handled }
            .onKeyPress(.downArrow) { hovered = min(messages.count - 1, (active ?? current ?? 0) + 1); return .handled }
            .onKeyPress(.return) { if let active { jump(messages[active].id) }; return .handled }
            .onKeyPress(.escape) { hovered = nil; focused = false; return .handled }
            .accessibilityRepresentation {
                ForEach(messages, id: \.id) { message in
                    Button { jump(message.id) } label: { Text(verbatim: String(message.text.prefix(120))) }
                }
            }
            .offset(y: top - 8)

            if let active, let selected {
                let item = messages[active]
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: preview(item.text.isEmpty ? item.attachments.first?.fileName ?? "" : item.text))
                        .font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    if let answer = timeline.answerPreview(after: item.id) {
                        Text(verbatim: preview(answer)).font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText).lineLimit(3)
                    }
                }
                .frame(width: 282, alignment: .leading)
                .padding(12)
                .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(VeilTheme.separator))
                .shadow(color: .black.opacity(0.15), radius: 10, y: 5)
                .fixedSize()
                .position(x: 186, y: min(max(60, top + scale.y(for: selected)), max(60, geometry.size.height - 60)))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .frame(width: 24)
        .padding(.vertical, 18)
    }

    private func preview(_ text: String) -> String {
        let source = String(text.prefix(480)).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return (try? AttributedString(markdown: source)).map { String($0.characters) } ?? source
    }
}

struct StatusBanner: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @State private var resuming = false
    @State private var togglingResetResume = false
    let thread: VPThreadSummary
    let openAgents: () -> Void
    var onRetry: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(thread.status == .failed ? VeilTheme.danger : VeilTheme.warning)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: ErrorText.describe(thread.statusError))
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if thread.status == .limited, thread.limitResetAtMs > 0 {
                    let date = Date(timeIntervalSince1970: TimeInterval(thread.limitResetAtMs) / 1000)
                    let formatted = Calendar.current.isDateInToday(date)
                        ? date.formatted(date: .omitted, time: .shortened)
                        : date.formatted(date: .abbreviated, time: .shortened)
                    Text("thread.limit_reset_at \(formatted)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            Spacer(minLength: 8)
            if thread.status == .limited, host.isConnected {
                Button(thread.resumeOnReset ? "thread.cancel_resume_on_reset" : "thread.resume_on_reset") {
                    togglingResetResume = true
                    let id = thread.id, enabled = !thread.resumeOnReset
                    Task {
                        defer { togglingResetResume = false }
                        await host.perform { try await $0.resumeOnReset(thread: id, enabled: enabled) }
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(togglingResetResume)
            }
            if !thread.restartTurnID.isEmpty, host.isConnected {
                Button("thread.resume_interrupted") {
                    resuming = true
                    let id = thread.id, turn = thread.restartTurnID
                    Task {
                        defer { resuming = false }
                        await host.perform { try await $0.resume(thread: id, turn: turn) }
                    }
                }.buttonStyle(SecondaryCapsuleStyle()).disabled(resuming)
            }
            if thread.statusError.recovery.contains(where: { if case .runSetup = $0.kind { true } else { false } }) {
                if let target = TeamPlan.setupTarget(thread.statusError), let provider = host.shell.providers[target],
                   let step = SetupNextStep.of(provider, running: false) {
                    switch step {
                    case .configureProviders:
                        Button(step.title) { window.providerSetup = .modelProviders(provider) }
                            .buttonStyle(SecondaryCapsuleStyle())
                    case .logIn where !provider.capabilities.accountLoginTargets.isEmpty:
                        Menu(step.title) { AccountLoginButtons(provider: provider) }.fixedSize()
                    case .logIn, .setUp, .copyCommand, .update:
                        Button(step.title) {
                            Task {
                                guard let plan = await host.setupPlan(instance: provider.id) else { return }
                                window.providerSetup = .login(provider, "", plan)
                            }
                        }.buttonStyle(SecondaryCapsuleStyle())
                    default:
                        Button("banner.open_agents", action: openAgents).buttonStyle(SecondaryCapsuleStyle())
                    }
                } else {
                    Button("banner.open_agents", action: openAgents).buttonStyle(SecondaryCapsuleStyle())
                }
            }
            if thread.statusError.code == VPErrorCode.workspaceFolderDenied || thread.statusError.code == VPErrorCode.workspaceFolderTimeout {
                Button("workspace.permissions.open_settings") { WorkspacePrivacy.openSettings() }
                    .buttonStyle(SecondaryCapsuleStyle())
            }
            if let onRetry {
                Button("conversation.retry", action: onRetry)
                    .buttonStyle(SecondaryCapsuleStyle())
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .help(Text("action.close"))
                .accessibilityLabel(Text("action.close"))
            }
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

extension VPThreadStatus {
    var needsAttention: Bool {
        switch self {
        case .waitingApproval, .waitingAnswer, .waitingGate, .failed, .limited, .cannotRun, .interrupted, .waitingHandback: true
        default: false
        }
    }
}

/// Reading the observable value here confines streamed text to this row.
struct ConversationRow: View, Equatable {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.isSecondarySplitPane) private var isSecondarySplitPane
    @State private var pendingModeChange: ModeChangeConfirmation?
    let store: ThreadStore
    let row: TimelinePresentation.Row
    let turnActive: Bool
    let isLiveTrailing: Bool
    let workspaceRoot: String?
    let currentSelection: VPModelSelection
    let isTerminalAssistant: Bool
    let isActivityExpanded: Bool
    let isGit: Bool
    let canRollback: Bool
    let canRetry: Bool
    let canQuote: Bool
    /// Who said it, in a team chat (MA-50).
    var chat: ChatPresentation? = nil
    let scheduleRevision: Int
    var planThreadStatus: VPThreadStatus? = nil
    let onToggleActivityExpanded: () -> Void
    let onInspectActivity: () -> Void
    let openFileDiff: ((String) -> Void)?
    let openTurnDiff: ((String) -> Void)?
    let onRollbackTurn: ((String) -> Void)?
    let onEditResend: ((VPItem) -> Void)?
    let onRetryTurn: ((String, VPModelSelection?) -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.store === rhs.store,
              lhs.row === rhs.row,
              lhs.turnActive == rhs.turnActive,
              lhs.isLiveTrailing == rhs.isLiveTrailing,
              lhs.workspaceRoot == rhs.workspaceRoot,
              lhs.isTerminalAssistant == rhs.isTerminalAssistant,
              lhs.isActivityExpanded == rhs.isActivityExpanded,
              lhs.isGit == rhs.isGit,
              lhs.canRollback == rhs.canRollback,
              lhs.canQuote == rhs.canQuote,
              lhs.scheduleRevision == rhs.scheduleRevision,
              lhs.chat == rhs.chat,
              lhs.planThreadStatus == rhs.planThreadStatus else {
            return false
        }
        if lhs.isTerminalAssistant {
            return lhs.currentSelection == rhs.currentSelection && lhs.canRetry == rhs.canRetry
        }
        return true
    }

    private var quoteItems: ((VPItem) -> Void)? {
        guard canQuote else { return nil }
        return quote
    }

    private func quote(_ item: VPItem) {
        Task {
            let text = await store.ensureFullText(itemID: item.id) ?? item.text
            let draft = host.draft(for: store.threadID)
            draft.text = TeamPlan.quote(text, draft: draft.text)
            if !isSecondarySplitPane { window.focusComposer() }
        }
    }

    private func toggleActivity() {
        if !isActivityExpanded { onInspectActivity() }
        onToggleActivityExpanded()
    }

    var body: some View {
        let value = row.value
        VStack(alignment: .leading, spacing: 10) {
            if case let .activity(group) = value, chat != nil || group.turnID.isEmpty || isActivityExpanded {
                OperationCards(items: group.items)
            }
            if let chat, case let .assistant(item) = value {
                let metadata = isTerminalAssistant ? meta(for: item) : nil
                ChatMessageRow(chat: chat, item: item, store: store, metadata: metadata) {
                    AssistantMessageView(item, meta: metadata,
                                         onFork: isTerminalAssistant ? { fork(from: item) } : nil,
                                         onOpenTurnDiff: isTerminalAssistant ? openTurnDiff : nil,
                                         onRollbackTurn: (isTerminalAssistant && canRollback) ? onRollbackTurn : nil,
                                         retryActions: isTerminalAssistant && canRetry ? retryActions(for: item) : nil).footer
                }
            } else if let chat, case let .user(item) = value {
                ChatMessageRow(chat: chat, item: item, store: store, edit: canRollback ? onEditResend : nil) { EmptyView() }
            } else if case let .activity(group) = value, chat == nil,
                      !group.turnID.isEmpty, group.items.allSatisfy({ item in
                          item.isAppliedFileChange && item.fileChanges.contains {
                              !$0.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          }
                      }) {
                // WorkResultCards already renders each applied file, its stats
                // and both actions. Avoid a second disclosure above it.
                EmptyView()
            } else {
                TimelineRowView(
                    value,
                    turnActive: turnActive,
                    isLiveTrailing: isLiveTrailing && turnActive,
                    workspaceRoot: workspaceRoot,
                    threadTitle: { host.shell.threads[$0]?.title },
                    assistantMeta: isTerminalAssistant ? { meta(for: $0) } : nil,
                    openFileDiff: openFileDiff,
                    onOpenTurnDiff: isTerminalAssistant ? openTurnDiff : nil,
                    onRollbackTurn: (isTerminalAssistant && canRollback) ? onRollbackTurn : nil,
                    isActivityExpanded: isActivityExpanded,
                    onToggleActivityExpanded: toggleActivity,
                    loadFullText: { id in Task { await store.loadFullText(itemID: id) } },
                    onFork: isTerminalAssistant ? { fork(from: $0) } : nil,
                    onQuote: quoteItems,
                    onEditResend: canRollback ? onEditResend : nil,
                    retryActions: (isTerminalAssistant && canRetry) ? { retryActions(for: $0) } : nil,
                    watchCommandOutput: store.watchCommandOutput,
                    planThreadStatus: planThreadStatus,
                    onNoticeAction: handleNoticeAction
                )
                .confirmModeChange($pendingModeChange)
            }

            if case let .activity(group) = value, !group.turnID.isEmpty || isActivityExpanded {
                // Command cards belong inside the disclosure. Preserve inline
                // files, generated media and failure reports while collapsed.
                let items = chat == nil && !isActivityExpanded && group.commandCount > 0
                    ? group.items.filter { $0.kind != .command || $0.isEffectivelyFailed }
                    : group.items
                WorkResultCards(items: items, inlineDiff: chat == nil, turnActive: turnActive, workspaceRoot: workspaceRoot,
                                openFileDiff: openFileDiff, onExpandDiff: onInspectActivity, openLog: toggleActivity)
            }

            if case let .activity(group) = value, group.otherToolCount > 0 {
                let entries = ScheduledTaskPayloadParser.extractEntries(from: group.items)
                if !entries.isEmpty {
                    ForEach(entries) { entry in
                        let live = host.schedules.tasksByID[entry.snapshot.id]
                        let displayed = live ?? entry.snapshot
                        ScheduledTaskInlineCard(
                            task: displayed,
                            isDeleted: host.schedules.model.hasSnapshot && live == nil,
                            onEdit: { window.scheduledTaskEditor = .edit(displayed) },
                            onTogglePause: { Task { _ = await host.toggleScheduledTaskPause(displayed) } },
                            onRunNow: { Task { _ = await host.runScheduledTaskNow(id: displayed.id) } },
                            onOpenHub: { window.go(.scheduled) },
                            onDelete: { Task { _ = await host.deleteScheduledTask(id: displayed.id) } }
                        )
                    }
                }
            }
        }
    }

    private func retryActions(for item: VPItem) -> AssistantRetryActions? {
        guard !item.turnID.isEmpty,
              let onRetryTurn,
              store.timeline.userMessages.contains(where: { $0.turnID == item.turnID }) else {
            return nil
        }
        let groups = RetryModelCatalog.groups(
            providers: Array(host.shell.providers.values),
            currentSelection: currentSelection
        )
        let sameSupported = canRollback
        let retryWithModelAvailable = !groups.isEmpty && (canRollback || host.connection == .connected)
        guard sameSupported || retryWithModelAvailable else { return nil }
        return AssistantRetryActions(
            canRetrySame: sameSupported,
            usesRollback: canRollback,
            modelGroups: groups,
            onRetry: sameSupported ? { onRetryTurn(item.turnID, nil) } : nil,
            onRetryWithModel: retryWithModelAvailable ? { selection in onRetryTurn(item.turnID, selection) } : nil
        )
    }

    private func meta(for item: VPItem) -> AssistantMessageMeta? {
        let turn = store.turns[item.turnID]
        let modelLabel: String
        if let turn {
            let provider = host.shell.providers[turn.selection.instanceID]
            modelLabel = VeilLabels.selectionModel(turn.selection, in: provider, fallbackDriver: turn.driver)
        } else {
            modelLabel = ""
        }
        let timestampMs = item.updatedAtMs > 0
            ? item.updatedAtMs
            : ((turn?.completedAtMs ?? 0) > 0 ? (turn?.completedAtMs ?? 0) : item.createdAtMs)
        let usage = turn?.hasUsage == true ? turn?.usage : nil
        let changeStats = (turn?.hasChangeStats == true && (turn?.changeStats.files ?? 0) > 0) ? turn?.changeStats : nil
        guard !modelLabel.isEmpty || timestampMs > 0 || usage != nil || changeStats != nil || !item.turnID.isEmpty else {
            return nil
        }
        return AssistantMessageMeta(
            modelLabel: modelLabel,
            timestampMs: timestampMs,
            turnID: item.turnID,
            usage: usage,
            changeStats: changeStats
        )
    }

    private func fork(from item: VPItem) {
        Task {
            if let newID = await host.forkThread(sourceThreadID: store.threadID, upToOrdinal: item.ordinal),
               !newID.isEmpty {
                window.go(.thread(newID))
            }
        }
    }

    private func handleNoticeAction(_ action: VeilNoticeAction) {
        guard host.connection == .connected else { return }
        switch action {
        case .compactNow:
            let request = VPTurnSendRequest.with {
                $0.threadID = store.threadID
                $0.delivery = .queue
                $0.message = .with {
                    $0.text = "/compact"
                    $0.clientMessageID = UUID().uuidString
                }
            }
            Task {
                let _: VPTurnSendResponse? = await host.call(.turnSend, request)
            }
        case let .switchAgent(driver: targetDriver):
            guard !targetDriver.isEmpty else { return }
            let target = host.shell.providers.values
                .filter { $0.driver == targetDriver && $0.isReady && !$0.isSynthetic }
                .sorted { ($0.isDefault ? 0 : 1, $0.id) < ($1.isDefault ? 0 : 1, $1.id) }
                .first
            guard let target, let thread = host.shell.threads[store.threadID] else { return }
            let nextMode = ModelPickerSwitchDiff.modeChange(from: thread.selection.instanceID, to: target,
                                                            mode: thread.runtimeMode, inThread: true)
            let selection = VPModelSelection.with {
                $0.instanceID = target.id
                if !target.preferences.defaultModel.isEmpty {
                    $0.model = target.preferences.defaultModel
                }
            }
            let apply: () -> Void = {
                guard let current = host.shell.threads[store.threadID], current.selection == thread.selection,
                      current.runtimeMode == thread.runtimeMode, let live = host.shell.providers[target.id], live.isReady,
                      ModelPickerSwitchDiff.modeChange(from: current.selection.instanceID, to: live,
                                                      mode: current.runtimeMode, inThread: true) == nextMode else { return }
                Task { await host.setSelection(thread: store.threadID, selection: selection, runtimeMode: nextMode) }
            }
            if let nextMode {
                pendingModeChange = ModeChangeConfirmation(from: thread.runtimeMode, to: nextMode, target: target,
                                                          selection: selection, apply: apply)
            } else {
                apply()
            }
        }
    }
}

struct TimelineFindOverlay: View {
    let find: TimelineFindController
    let store: ThreadStore
    let viewport: ConversationViewport
    let proxy: ScrollViewProxy
    let expandedTurns: Set<String>
    let focusRequest: Int
    let workspaceRoot: String?
    let revealRow: (String) -> Void
    let onClose: () -> Void
    @State private var searchID: UUID?
    @State private var stepAfterSearch: Int?
    @State private var failed = false

    private var hasEarlier: Bool { store.hasMoreBefore || !store.searchablePreviews.isEmpty }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            bar.id(focusRequest)
            if failed {
                Button("conversation.search_earlier") { searchID = UUID() }
            }
        }
        .font(.system(size: 12))
        .task(id: searchID) {
            guard let id = searchID else { return }
            defer { if searchID == id { searchID = nil; stepAfterSearch = nil } }
            failed = false
            let query = find.query
            let generation = store.snapshotGeneration
            let step = stepAfterSearch
            if step == nil {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                if let match = await find.selectNewMatch(excluding: [], query: query) {
                    revealRow(match)
                    return
                }
            }
            let known = Set(find.matches)
            let position = viewport.atBottom ? nil : viewport.readingAnchor
            let epoch = viewport.navigationEpoch
            var paged = false
            while !Task.isCancelled, find.query == query, store.snapshotGeneration == generation, hasEarlier {
                if let preview = store.searchablePreviews.first {
                    guard await store.ensureFullText(itemID: preview) != nil else { failed = !Task.isCancelled; return }
                } else {
                    guard await store.loadEarlier(limit: 300) else { failed = !Task.isCancelled && hasEarlier; return }
                }
                guard !Task.isCancelled, searchID == id, store.snapshotGeneration == generation else { return }
                paged = true
                if let match = await find.selectNewMatch(excluding: known, query: query) {
                    if step == 1 {
                        // Wrapping forward takes the oldest match, including pages not yet loaded.
                        continue
                    }
                    revealRow(match)
                    return
                }
            }
            guard !Task.isCancelled, searchID == id, store.snapshotGeneration == generation else { return }
            if let step, let row = find.step(step == 1 ? -find.currentIndex : step) {
                revealRow(row)
            } else if paged, let position,
                      let id = store.timeline.readingRowID(for: position.id, expandedTurns: expandedTurns) {
                await viewport.settle(.init(id: id, offset: position.offset), proxy: proxy, epoch: epoch)
            }
        }
    }

    private func move(_ step: Int) {
        guard searchID == nil, !find.matches.isEmpty else { return }
        if hasEarlier && (step < 0 ? find.currentIndex == 0 : find.currentIndex == find.matches.count - 1) {
            stepAfterSearch = step
            searchID = UUID()
        } else if let row = find.step(step) { revealRow(row) }
    }

    private var bar: some View {
        TimelineFindBar(
            query: Binding(
                get: { find.query },
                set: { value in
                    stepAfterSearch = nil
                    failed = false
                    find.setQuery(value, presentation: store.timeline, workspaceRoot: workspaceRoot)
                    searchID = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : UUID()
                }
            ),
            matchCount: find.matches.count,
            currentIndex: find.currentIndex,
            searching: searchID != nil,
            hasEarlier: hasEarlier,
            onPrevious: { move(-1) },
            onNext: { move(1) },
            onClose: onClose
        )
    }
}
