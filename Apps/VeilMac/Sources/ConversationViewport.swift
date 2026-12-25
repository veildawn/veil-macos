import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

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
    let follow = AutoScrollBox()
    var atBottom: Bool { follow.isFollowing }
    var scrollRange: CGFloat { follow.tracker.scrollRange }
    let positions = TimelineRowPositions()
    var readingAnchor: TimelineAnchor? {
        positions.readingAnchor.map { TimelineAnchor(id: $0.id, offset: $0.offset) }
    }
    var hiddenScrollAnchor: TimelineAnchor?
    weak var scrollView: NSScrollView?

    func settle(_ anchor: TimelineAnchor, proxy: ScrollViewProxy, epoch: Int) async {
        // SwiftUI estimates a lazy stack's row heights on the first jump.
        // Reconcile the actual row offset as text and code are measured.
        var stable = 0
        for frame in 0..<24 {
            guard !Task.isCancelled, navigationEpoch == epoch else { return }
            if let y = positions.visibleOffset(for: anchor.id), let scrollView {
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

    private struct PrependPin {
        var token: Int
        var anchorID: String?
        var targetOffset: CGFloat
        var distanceFromBottom: CGFloat
    }
    private var prependPin: PrependPin?
    private var prependToken = 0
    private var lastPrependClipMinY: CGFloat = 0
    private var loadingEarlierPage = false
    private var lastMetrics: ScrollViewportMetrics?
    private var autoPageBackoffUntil: ContinuousClock.Instant?
    private var autoPageFailures = 0

    /// Cancels an in-flight history page so it cannot move or settle the reader
    /// after an explicit jump (jump to bottom, scrubber, search) or page teardown.
    func cancelPendingPrepend() {
        prependToken &+= 1
        prependPin = nil
    }

    /// Triggered from timeline geometry updates so upward scrolling loads the
    /// next page before the reader reaches the oldest loaded message.
    func loadEarlierIfNeeded(metrics: ScrollViewportMetrics, store: ThreadStore, expandedTurns: Set<String>,
                             proxy: ScrollViewProxy, onLoadingChange: @escaping (Bool) -> Void) {
        guard HistoryPrefetch.shouldLoad(
            metrics: metrics,
            hasMoreBefore: store.hasMoreBefore,
            isFollowingBottom: atBottom,
            isRestoring: pendingRestore != nil,
            isLoading: loadingEarlierPage,
            backoffUntil: autoPageBackoffUntil
        ) else { return }
        Task { await loadEarlier(store: store, expandedTurns: expandedTurns, proxy: proxy, automatic: true, onLoadingChange: onLoadingChange) }
    }

    func loadEarlier(store: ThreadStore, expandedTurns: Set<String>, proxy: ScrollViewProxy,
                     automatic: Bool = false, onLoadingChange: @escaping (Bool) -> Void = { _ in }) async {
        guard !loadingEarlierPage else { return }
        loadingEarlierPage = true
        follow.pauseFollowing()
        onLoadingChange(true)
        defer {
            loadingEarlierPage = false
            onLoadingChange(false)
        }

        while true {
            let loaded = await loadEarlierPage(store: store, expandedTurns: expandedTurns, proxy: proxy)
            guard automatic, !Task.isCancelled else { return }
            if loaded {
                autoPageFailures = 0
                autoPageBackoffUntil = nil
            } else {
                // Transient network errors or contended background reads back off
                // briefly instead of retrying in a tight loop at the top edge.
                autoPageFailures += 1
                autoPageBackoffUntil = .now + HistoryPrefetch.retryDelay(consecutiveFailures: autoPageFailures)
                return
            }
            // Keep filling until enough history sits above the reader (or all
            // history is loaded), re-checking fresh geometry after each page.
            try? await Task.sleep(for: .milliseconds(32))
            guard !Task.isCancelled, let metrics = lastMetrics,
                  HistoryPrefetch.shouldLoad(
                      metrics: metrics,
                      hasMoreBefore: store.hasMoreBefore,
                      isFollowingBottom: atBottom,
                      isRestoring: pendingRestore != nil,
                      isLoading: false,
                      backoffUntil: autoPageBackoffUntil
                  ) else { return }
        }
    }

    private func loadEarlierPage(store: ThreadStore, expandedTurns: Set<String>, proxy: ScrollViewProxy) async -> Bool {
        follow.pauseFollowing()
        let token = prependToken
        let anchor = readingAnchor
        prependPin = PrependPin(token: token, anchorID: anchor?.id, targetOffset: anchor?.offset ?? 0,
                                distanceFromBottom: follow.tracker.distanceFromBottom)
        lastPrependClipMinY = scrollView?.contentView.bounds.minY ?? 0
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
            prependPin = nil
        }
        let limit = store.timeline.rows.first?.turnID.isEmpty == true ? 300 : 100
        // Keep applying across new wheel gestures: prependToken, not
        // navigationEpoch, invalidates the page when the reader jumps elsewhere.
        guard await store.loadEarlier(limit: limit, quietly: true, purpose: .reading, shouldApply: {
            self.prependToken == token
        }), self.prependToken == token else { return false }

        // Let row geometry reflect the new clip origin, remap the anchor in case
        // prepending folded its turn, then pin the row while lazy heights settle.
        do { try await Task.sleep(for: .milliseconds(16)) } catch { return false }
        guard self.prependToken == token else { return true }
        if let anchor, let mapped = store.timeline.readingRowID(for: anchor.id, expandedTurns: expandedTurns) {
            prependPin?.anchorID = mapped
        }
        await settlePrependAnchor(proxy: proxy)
        return true
    }

    private func settlePrependAnchor(proxy: ScrollViewProxy) async {
        var stable = 0
        var missing = 0
        for _ in 0..<90 {
            guard !Task.isCancelled, let pin = prependPin, pin.token == prependToken,
                  let anchorID = pin.anchorID, let clip = scrollView?.contentView else { return }
            if let y = positions.rowOffset(for: anchorID) {
                missing = 0
                if abs(y - pin.targetOffset) <= 1 {
                    stable += 1
                    if stable >= 6 { return }
                } else {
                    stable = 0
                }
            } else {
                missing += 1
                stable = 0
            }
            if positions.pinRow(anchorID, screenOffset: pin.targetOffset, in: clip) {
                prependPin?.distanceFromBottom = max(0, scrollRange - clip.bounds.minY)
                lastPrependClipMinY = clip.bounds.minY
            } else if missing >= 5 {
                // Lazy stack unmounted the anchor row: bring it back, then refine.
                missing = 0
                proxy.scrollTo(anchorID, anchor: .top)
            }
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
    }

    var navigationEpoch = 0
    private var panelTransitions = 0

    func trackPanelTransition(_ transaction: inout Transaction) {
        guard transaction.animation != nil else { return }
        panelTransitions += 1
        transaction.addAnimationCompletion(criteria: .removed) { self.panelTransitions -= 1 }
    }

    /// A newer navigation always wins over an outstanding history restore.
    private func cancelRestore() {
        pendingRestore = nil
        navigationEpoch &+= 1
    }

    func jumpToBottom(proxy: ScrollViewProxy, animated: Bool) {
        cancelPendingPrepend()
        cancelRestore()
        perform(follow.requestScrollToBottom(animated: animated), proxy: proxy)
    }

    func jumpToRow(_ id: String, anchor: UnitPoint, proxy: ScrollViewProxy, afterLayout: Bool = false) {
        cancelPendingPrepend()
        cancelRestore()
        follow.pauseFollowing()
        let epoch = navigationEpoch
        let scroll = { [self] in
            guard navigationEpoch == epoch else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                proxy.scrollTo(id, anchor: anchor)
            }
        }
        if afterLayout { DispatchQueue.main.async { scroll() } }
        else { scroll() }
    }

    func perform(_ action: AutoScrollTracker.Action, proxy: ScrollViewProxy) {
        action.perform(proxy: proxy, bottomID: "bottom", reduceMotion: reduceMotion)
    }

    private func restorePrependPosition() {
        guard let pin = prependPin, pin.token == prependToken, let scrollView else { return }
        let clip = scrollView.contentView
        // Pin the anchor row directly when mounted: lazy stacks can revise row
        // heights below the viewport, which moves total bottom distance without
        // moving the reader's row.
        if let anchorID = pin.anchorID, positions.pinRow(anchorID, screenOffset: pin.targetOffset, in: clip) {
            prependPin?.distanceFromBottom = max(0, scrollRange - clip.bounds.minY)
            lastPrependClipMinY = clip.bounds.minY
            return
        }
        var bounds = clip.bounds
        bounds.origin.y = scrollRange - pin.distanceFromBottom
        let origin = clip.constrainBoundsRect(bounds).origin
        if abs(origin.y - bounds.origin.y) <= 1, abs(origin.y - clip.bounds.minY) > 0.5 {
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
            lastPrependClipMinY = origin.y
        }
    }

    func syncMetrics(_ metrics: ScrollViewportMetrics, proxy: ScrollViewProxy) {
        // Apply the height delta in the layout pass that inserts the page.
        // The saved row then only needs refinement if grouping also changed.
        lastMetrics = metrics
        let previousRange = scrollRange
        let action = follow.handleMetrics(metrics, isResizing: panelTransitions > 0, observesScrollPhases: true)
        if metrics.scrollRange != previousRange { restorePrependPosition() }
        if prependPin == nil { lastPrependClipMinY = metrics.visibleMinY }
        if pendingRestore != nil { follow.pauseFollowing() }
        else { perform(action, proxy: proxy) }
    }

    func syncLiveScroll(_ event: TimelineScrollEvent, proxy: ScrollViewProxy) {
        if event == .began { cancelRestore() }
        // If a history page is still loading while the reader keeps scrolling,
        // rebase the pinned row's target offset so landing never snaps back.
        if event != .ended, prependPin != nil, let clip = scrollView?.contentView {
            let minY = clip.bounds.minY
            let delta = minY - lastPrependClipMinY
            lastPrependClipMinY = minY
            prependPin?.distanceFromBottom = max(0, scrollRange - minY)
            if abs(delta) > 0.1 { prependPin?.targetOffset -= delta }
        }
        let action = follow.tracker.handleLiveScroll(event, now: ProcessInfo.processInfo.systemUptime)
        perform(action, proxy: proxy)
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
        withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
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
            withAnimation(WindowChrome.paneAnimation(reduceMotion: reduceMotion)) {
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
