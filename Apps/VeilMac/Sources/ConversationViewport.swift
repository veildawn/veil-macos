import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct TimelineAnchor: Equatable {
    static let bottomID = "bottom"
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
    /// Sample on content changes only. A live gesture should never rebuild
    /// the entire row stack just because it crossed the bottom threshold.
    var preserveRowLayout: Bool {
        historyVisible && pendingRestore == nil && prependPin == nil
            && (!follow.tracker.isFollowing || follow.tracker.isUserInteracting)
    }
    var scrollRange: CGFloat { follow.tracker.scrollRange }
    let positions = TimelineRowPositions()
    var readingAnchor: TimelineAnchor? {
        if let bounds = scrollView?.contentView.bounds, let row = positions.readingAnchor(in: bounds) {
            return TimelineAnchor(id: row.id, offset: row.offset)
        }
        // A lazy section can retire its measurement for a pass while the
        // text is still visible. The pin includes the latest wheel steps.
        if let pin = readingPin, pin.reason == .reply, pin.anchor.offset < 0, let clip = scrollView?.contentView,
           abs(clip.bounds.minY - pin.origin) <= 1 { return pin.anchor }
        return positions.readingAnchor.map { TimelineAnchor(id: $0.id, offset: $0.offset) }
    }
    var hiddenScrollAnchor: TimelineAnchor?
    private(set) weak var scrollView: NSScrollView?

    func attach(_ scroll: NSScrollView) {
        guard scrollView !== scroll else { return }
        scrollView = scroll
        guard follow.tracker.distanceFromBottom > 1 else { return }
        DispatchQueue.main.async { [weak self, weak scroll] in
            guard let self, let scroll, self.scrollView === scroll, self.follow.followsSizeChanges,
                  let metrics = self.positions.synchronizeBottom(in: scroll.contentView) else { return }
            self.lastMetrics = metrics
            _ = self.follow.handleMetrics(metrics, observesScrollPhases: true)
        }
    }

    private var widthAnchor: TimelineRowPositions.WidthAnchor?

    // Capture the anchor during the width transaction, before wrapping
    // above the visible row changes its position in the document.
    func trackWidthChange() {
        guard preserveRowLayout, !follow.tracker.isUserInteracting, let clip = scrollView?.contentView else { return }
        widthAnchor = positions.widthAnchor(in: clip, retaining: widthAnchor)
        guard let anchor = widthAnchor else { return }
        // A reply pin from before wrapping would undo the new line position.
        let reason = readingPin?.reason
        releaseReadingPosition()
        let epoch = navigationEpoch
        let restore = { @MainActor [weak self, weak clip] in
            guard let self, let clip, self.scrollView?.contentView === clip, self.navigationEpoch == epoch,
                  self.widthAnchor === anchor, self.preserveRowLayout, !self.follow.tracker.isUserInteracting else { return }
            self.positions.restoreWidthAnchor(anchor, in: clip)
            if let reason, let row = self.positions.readingAnchor(in: clip.bounds) {
                self.pinReadingPosition(.init(id: row.id, offset: row.offset), for: reason)
            }
        }
        activeReflows += 1
        DispatchQueue.main.async { [weak self] in
            restore()
            // The lazy prefix can publish its final height one pass later.
            DispatchQueue.main.async {
                restore()
                self?.activeReflows -= 1
            }
        }
    }

    private struct ReadingPin: Equatable {
        enum Reason { case reply, history, gesture }
        let reason: Reason
        var anchor: TimelineAnchor
        var origin: CGFloat

        mutating func rebase(to newOrigin: CGFloat) {
            anchor.offset -= newOrigin - origin
            origin = newOrigin
        }
    }

    private var workingRowID: String?
    private var readingPin: ReadingPin?

    // A growing reply is measured outside the lazy history. Capture its
    // position before completion can change how the preceding rows are laid out.
    func trackWorkingRow(_ id: String?) {
        guard id != workingRowID else { return }
        let previous = workingRowID
        workingRowID = id
        guard let previous, preserveRowLayout, !follow.tracker.isUserInteracting,
              let anchor = readingAnchor, anchor.id == previous else { return }
        pinReadingPosition(anchor, for: .reply)
    }

    private func pinReadingPosition(_ anchor: TimelineAnchor, for reason: ReadingPin.Reason) {
        guard let clip = scrollView?.contentView else { return }
        readingPin = ReadingPin(reason: reason, anchor: anchor, origin: clip.bounds.minY)
        positions.onRowMeasured = { [weak self] id in
            if id == anchor.id { self?.restoreReadingPosition() }
        }
    }

    private func nearHistoryAnchor(_ pin: ReadingPin, in clip: NSClipView) -> Bool {
        // A step can move the original row just offscreen as earlier
        // sections settle. Keep the correction local to its neighborhood.
        let nearby = clip.bounds.insetBy(dx: 0, dy: -2 * clip.bounds.height)
        return positions.visibleOffset(for: pin.anchor.id, in: nearby) != nil
    }

    private func restoreReadingPosition() {
        guard var pin = readingPin, let clip = scrollView?.contentView else { return }
        // A wheel step already rebases the pin to the new clip origin.
        // Keyboard or accessibility scrolling can move it without a step.
        // In either case the next update must not undo that navigation.
        if pin.reason != .gesture, abs(clip.bounds.minY - pin.origin) > 1 {
            guard pin.reason == .history, nearHistoryAnchor(pin, in: clip) else {
                releaseReadingPosition()
                return
            }
            pin.rebase(to: clip.bounds.minY)
            readingPin = pin
        }
        let anchor = pin.anchor
        guard let offset = positions.rowOffset(for: anchor.id, in: clip.bounds),
              abs(offset - anchor.offset) > 0.5 else { return }
        positions.pinRow(anchor.id, screenOffset: anchor.offset, in: clip)
        readingPin?.origin = clip.bounds.minY
        // The document can still be too short for the corrected origin,
        // or the lazy stack can overwrite the clip at the end of layout.
        // Never reapply an offset superseded by the next gesture.
        let epoch = navigationEpoch
        DispatchQueue.main.async { [weak self, weak clip] in
            guard let self, let clip, self.navigationEpoch == epoch, self.readingPin?.anchor == anchor else { return }
            self.positions.pinRow(anchor.id, screenOffset: anchor.offset, in: clip)
            self.readingPin?.origin = clip.bounds.minY
        }
    }

    private func releaseReadingPosition() {
        guard readingPin != nil else { return }
        readingPin = nil
        positions.onRowMeasured = nil
    }

    func settle(_ anchor: TimelineAnchor, proxy: ScrollViewProxy, epoch: Int) async {
        // SwiftUI estimates a lazy stack's row heights on the first jump.
        // Reconcile the actual row offset as text and code are measured.
        var stable = 0
        for frame in 0..<24 {
            guard !Task.isCancelled, navigationEpoch == epoch else { return }
            if let scrollView, let y = positions.rowOffset(for: anchor.id, in: scrollView.contentView.bounds) {
                // Measuring the preceding rows can push the target outside
                // the clip. Its document position is still usable there.
                let clip = scrollView.contentView
                let next = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: y - anchor.offset))
                if abs(next.minY - clip.bounds.minY) <= 0.5 {
                    stable += 1
                    if stable >= 4 { return }
                } else {
                    stable = 0
                    clip.scroll(to: next.origin)
                    scrollView.reflectScrolledClipView(clip)
                }
            } else {
                stable = 0
                // Allow estimated neighbors to move on either side of the
                // requested row, then pin its measured top on the next pass.
                if frame.isMultiple(of: 4) { proxy.scrollTo(anchor.id, anchor: .center) }
            }
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
    }
    var restoredThreadID: String?
    var pendingRestore: TimelineAnchor?

    private struct PrependPin {
        let layout: TimelineHistoryMeasurements
        var anchorID: String?
        var targetOffset: CGFloat
        var alignment: UnitPoint
        var distanceFromBottom: CGFloat
        var estimate: (count: Int, origin: CGFloat)?
        var nearby: [(id: String, offset: CGFloat)] = []
        var readerMoved = false
    }
    private var prependPin: PrependPin?
    private var pinTask: Task<Void, Never>?
    private var documentObserver: NSObjectProtocol?
    private var historyReadGeneration = 0
    private var lastPrependClipMinY: CGFloat = 0
    var historyVisible = false {
        didSet {
            if !historyVisible {
                navigationEpoch &+= 1
                cancelHistoryRead()
                // The shared store may already have inserted a page. Keep
                // correcting its position in a retained clip while hidden.
                // A detached page or a new navigation releases the pin.
                if scrollView?.window == nil || (prependPin == nil && readingPin?.reason != .history) {
                    endPin()
                }
                follow.tracker.cancelInteraction()
            }
        }
    }
    private var historyTask: Task<Void, Never>?
    private var lastMetrics: ScrollViewportMetrics?

    private func cancelHistoryRead() {
        historyReadGeneration &+= 1
        historyTask?.cancel()
        historyTask = nil
    }

    func cancelPendingPrepend() {
        cancelHistoryRead()
        endPin()
    }

    private func endPin() {
        pinTask?.cancel()
        pinTask = nil
        if let documentObserver {
            NotificationCenter.default.removeObserver(documentObserver)
            self.documentObserver = nil
        }
        positions.onRowMeasured = nil
        readingPin = nil
        prependPin = nil
    }

    private func needsHistory(_ store: ThreadStore) -> Bool {
        guard historyVisible, let metrics = lastMetrics, let firstID = store.model.order.first,
              let first = store.model.items[firstID] else { return false }
        // Rows before a chat reset can never fill the visible conversation.
        if let thread = store.thread, thread.chatKind != .unspecified, first.ordinal <= thread.resetOrdinal { return false }
        return HistoryPrefetch.shouldLoad(
            metrics: metrics,
            hasMoreBefore: store.hasMoreBefore,
            isFollowingBottom: atBottom,
            isRestoring: pendingRestore != nil
        )
    }

    func loadEarlierIfNeeded(store: ThreadStore) {
        guard historyTask == nil, needsHistory(store) else { return }
        let token = historyReadGeneration
        historyTask = Task {
            defer { if historyReadGeneration == token { historyTask = nil } }
            await HistoryPrefetch.loadWhileNeeded(shouldLoad: { needsHistory(store) }) {
                let limit = store.timeline.rows.first?.turnID.isEmpty == true ? 300 : 100
                let loaded = await store.loadEarlier(limit: limit, quietly: true, purpose: .reading) {
                    self.historyReadGeneration == token && self.needsHistory(store)
                }
                guard historyReadGeneration == token, !Task.isCancelled else { return false }
                await pinTask?.value
                return loaded
            }
        }
    }

    func observePrepends(in store: ThreadStore, expandedTurns: Binding<Set<String>>, proxy: ScrollViewProxy) {
        store.observePrepends(for: self) { [weak self, weak store] phase in
            guard let self, let store else { return }
            switch phase {
            case .willPrepend: self.beginPin(store: store)
            case .didPrepend: self.applyPin(store: store, expandedTurns: expandedTurns.wrappedValue, proxy: proxy)
            }
        }
    }

    private func beginPin(store: ThreadStore) {
        // A slow request can span several screens of scrolling. Capture the
        // native clip as the page arrives, separately for each window.
        guard !atBottom, pendingRestore == nil else { return }
        // Retained pages are still laid out while another thread is in
        // front. If a second window loads history, pin the mounted clip
        // during insertion so switching back shows the original line
        // on the first frame. Detached pages restore on their next open.
        guard historyVisible || scrollView?.window != nil else {
            pendingRestore = readingAnchor
            return
        }
        let bounds = scrollView?.contentView.bounds
        let anchor = if let bounds { positions.readingAnchor(in: bounds) }
                     else { positions.readingAnchor.map { (id: $0.id, offset: $0.offset, alignment: UnitPoint.top) } }
        let origin = bounds?.minY ?? lastMetrics?.visibleMinY ?? 0
        let layout = window?.threadViewStates[store.threadID]?.historyMeasurements ?? historyMeasurements
        // A find can fetch consecutive pages before the first layout settles.
        // Keep the original target across those responses.
        let previous = prependPin
        endPin()
        lastPrependClipMinY = origin
        if let previous, !previous.readerMoved {
            prependPin = previous
        } else {
            prependPin = PrependPin(layout: layout, anchorID: anchor?.id, targetOffset: anchor?.offset ?? 0,
                                    alignment: anchor?.alignment ?? .top, distanceFromBottom: max(0, scrollRange - origin),
                                    estimate: anchor == nil ? nil : (layout.rowCount, origin),
                                    nearby: anchor.map { positions.nearbyOffsets(after: $0.id, in: store.timeline) } ?? [])
        }
        // SwiftUI can publish the new range before AppKit has resized its
        // document. Correct the offset as soon as the new range is usable.
        if let document = scrollView?.documentView {
            documentObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                                                                      object: document, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restorePrependPosition(documentResized: true) }
            }
        }
        positions.onRowMeasured = { [weak self] id in
            guard let self, let pin = self.prependPin,
                  pin.anchorID == id || (pin.estimate != nil && pin.nearby.contains { $0.id == id }) else { return }
            self.restorePrependPosition()
        }
    }

    func configureScrolling(_ transaction: inout Transaction) {
        // Only one owner should compensate for a change in height.
        // A normal live scroll needs SwiftUI's native lazy stack adjustment.
        if #available(macOS 15.0, *), prependPin != nil || readingPin != nil {
            transaction.scrollContentOffsetAdjustmentBehavior = .disabled
        }
    }

    private func applyPin(store: ThreadStore, expandedTurns: Set<String>, proxy: ScrollViewProxy) {
        guard let pin = prependPin else { return }
        // Give the lazy stack an identity before its first layout. The height
        // estimate of a heterogeneous page may be several messages off.
        if let anchor = pin.anchorID, let mapped = store.timeline.readingRowID(for: anchor, expandedTurns: expandedTurns) {
            prependPin?.anchorID = mapped
            if anchor != mapped {
                prependPin?.alignment = .top
                prependPin?.targetOffset = max(0, pin.targetOffset)
                prependPin?.nearby = []
            }
        }
        let pinned = pin.layout.keepAnchor(prependPin?.anchorID, in: store.timeline)
        pinTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            // Let the publishing task finish before asking SwiftUI to resolve
            // the ID. A synchronous scroll can still target its old index.
            if !pinned, let pin = self.prependPin, let anchor = pin.anchorID, !pin.readerMoved {
                proxy.scrollTo(anchor, anchor: pin.alignment)
            }
            await Task.yield()
            await self.settlePrependAnchor(proxy: proxy, pinned: pinned)
            guard !Task.isCancelled else { return }
            let settled = self.prependPin
            self.endPin()
            // The lazy history can defer its last height correction until
            // the next text update. Keep the measured row without polling
            // or blocking the next page. Any new navigation releases it.
            if pinned, let id = settled?.anchorID, !self.atBottom,
               let clip = self.scrollView?.contentView,
               let offset = self.positions.visibleOffset(for: id, in: clip.bounds) {
                self.pinReadingPosition(TimelineAnchor(id: id, offset: offset), for: .history)
            }
        }
    }

    private func settlePrependAnchor(proxy: ScrollViewProxy, pinned: Bool) async {
        var stable = 0
        var missing = 0
        for _ in 0..<90 {
            guard !Task.isCancelled, let pin = prependPin, let clip = scrollView?.contentView else { return }
            guard let anchorID = pin.anchorID else {
                restorePrependPosition()
                stable += 1
                if stable >= 6 { return }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                continue
            }
            if let y = positions.rowOffset(for: anchorID, in: clip.bounds) {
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
            } else if (!pinned && missing == 1) || missing.isMultiple(of: 5) {
                // If the reader moved past the old row, never seek it back.
                guard !pin.readerMoved else { return }
                proxy.scrollTo(anchorID, anchor: pin.alignment)
            }
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
    }

    var navigationEpoch = 0
    private var activeReflows = 0

    func trackPanelTransition(_ transaction: inout Transaction) {
        guard transaction.animation != nil else { return }
        activeReflows += 1
        transaction.addAnimationCompletion(criteria: .removed) { self.activeReflows -= 1 }
    }

    /// A newer navigation always wins over an outstanding history restore.
    private func cancelRestore() {
        widthAnchor = nil
        releaseReadingPosition()
        pendingRestore = nil
        navigationEpoch &+= 1
    }

    func jumpToBottom(proxy: ScrollViewProxy, animated: Bool) {
        // Initial positioning can coincide with filling a short first page.
        if !atBottom || prependPin != nil { cancelPendingPrepend() }
        cancelRestore()
        let distance = follow.tracker.distanceFromBottom
        perform(follow.requestScrollToBottom(animated: animated && canAnimateJump(distance: distance)), proxy: proxy)
    }

    // Animating across many screens materializes intermediate Markdown rows
    // and relies on display ticks even when the window is in the background.
    private func canAnimateJump(distance: CGFloat) -> Bool {
        guard !reduceMotion, let scrollView, scrollView.window?.isKeyWindow == true else { return false }
        return abs(distance) <= scrollView.contentView.bounds.height
    }

    func jumpToRow(_ id: String, anchor: UnitPoint, proxy: ScrollViewProxy) {
        cancelPendingPrepend()
        cancelRestore()
        follow.pauseFollowing()
        let animate = positions.rowOffset(for: id, in: scrollView?.contentView.bounds).map { canAnimateJump(distance: $0) } ?? false
        withAnimation(animate ? .easeOut(duration: 0.2) : nil) {
            proxy.scrollTo(id, anchor: anchor)
        }
        guard anchor == .top else { return }
        // A distant scrubber jump first lands on an estimated height.
        // A new jump or live scroll invalidates this correction.
        let epoch = navigationEpoch
        Task { [weak self] in
            if animate { try? await Task.sleep(for: .milliseconds(200)) }
            await self?.settle(.init(id: id, offset: 0), proxy: proxy, epoch: epoch)
        }
    }

    private var revealedPrompt: (id: String, epoch: Int)?

    func revealMatch(_ id: String, find: TimelineFindController, proxy: ScrollViewProxy, bottomInset: CGFloat) {
        cancelPendingPrepend()
        cancelRestore()
        follow.pauseFollowing()
        let epoch = navigationEpoch
        let query = find.highlightedQuery
        let fraction = find.matchFraction(for: id)
        // Allow folded rows to expand before resolving the ID. Refine the
        // initial estimate as lazy blocks and syntax highlighting settle.
        Task { [weak self, weak find] in
            var stable = 0
            for frame in 0..<24 {
                guard let self, let find, self.historyVisible, self.navigationEpoch == epoch,
                      find.isOpen, find.highlightedQuery == query, find.matches.indices.contains(find.currentIndex),
                      find.matches[find.currentIndex] == id else { return }
                let mounted = self.positions.visibleOffset(for: id, in: self.scrollView?.contentView.bounds) != nil
                if self.scrollView?.revealTimelineHighlight(in: id, query: query, bottomInset: bottomInset,
                                                           proxy: mounted && frame % 4 == 1 ? proxy : nil) == true {
                    if self.store?.timeline.userMessageIndex(for: id) != nil {
                        self.revealedPrompt = (id, epoch)
                    }
                    stable += 1
                    if stable >= 3 { return }
                } else if frame == 0 || (!mounted && frame.isMultiple(of: 4)) {
                    stable = 0
                    proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: fraction ?? 0.5))
                } else if mounted, fraction == nil, frame >= 2 {
                    return
                }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            }
        }
    }

    func closeFind(_ find: TimelineFindController, proxy: ScrollViewProxy) {
        defer {
            revealedPrompt = nil
            find.close()
        }
        // Search temporarily expands a matching prompt. If its first lines
        // are above the clip, collapsing it can skip several whole turns.
        guard let (id, epoch) = revealedPrompt, epoch == navigationEpoch,
              find.matches.indices.contains(find.currentIndex), find.matches[find.currentIndex] == id,
              !follow.tracker.isUserInteracting else { return }
        Task { [weak self, weak find] in
            for _ in 0..<6 {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self, let find, !find.isOpen, self.historyVisible, self.navigationEpoch == epoch else { return }
                if self.positions.visibleOffset(for: id, in: self.scrollView?.contentView.bounds) == nil {
                    proxy.scrollTo(id, anchor: .center)
                    return
                }
            }
        }
    }

    func perform(_ action: AutoScrollTracker.Action, proxy: ScrollViewProxy) {
        action.perform(proxy: proxy, bottomID: TimelineAnchor.bottomID, reduceMotion: reduceMotion)
    }

    private func restorePrependPosition(documentResized: Bool = false) {
        guard let pin = prependPin, let scrollView else { return }
        let clip = scrollView.contentView
        let nativeRange = clip.documentRect.height - clip.bounds.height
        let difference = nativeRange - scrollRange
        if abs(difference) > 1 {
            // During a prepend the document can resize several times before
            // the next row measurement. Bridge that frame only when the last
            // measured row confirms that the change was above it.
            guard documentResized, pin.estimate == nil, let id = pin.anchorID,
                  let offset = positions.rowOffset(for: id, in: clip.bounds) else { return }
            let measuredOrigin = clip.bounds.minY + (offset - pin.targetOffset)
            guard abs(scrollRange - measuredOrigin - pin.distanceFromBottom) <= 1 else { return }
            positions.pinRow(id, screenOffset: pin.targetOffset - difference, in: clip)
            lastPrependClipMinY = clip.bounds.minY
            return
        }
        // Pin the anchor row directly when mounted: lazy stacks can revise row
        // heights below the viewport, which moves total bottom distance without
        // moving the reader's row.
        func restore(_ id: String, offset: CGFloat) -> Bool {
            guard positions.pinRow(id, screenOffset: offset, in: clip) else { return false }
            prependPin?.estimate = nil
            prependPin?.distanceFromBottom = max(0, scrollRange - clip.bounds.minY)
            lastPrependClipMinY = clip.bounds.minY
            return true
        }
        if let anchorID = pin.anchorID, restore(anchorID, offset: pin.targetOffset) { return }
        // The first estimated jump can overshoot when short history is
        // inserted above a tall reply. Pull its nearest neighbor into place
        // so the original row mounts even during an ongoing gesture.
        if let estimate = pin.estimate, pin.layout.rowCount > estimate.count,
           abs(clip.bounds.minY - estimate.origin) > 1,
           let neighbor = pin.nearby.first(where: { positions.rowOffset(for: $0.id, in: clip.bounds) != nil }),
           restore(neighbor.id, offset: pin.targetOffset + neighbor.offset) { return }
        var bounds = clip.bounds
        if let estimate = pin.estimate,
           let added = pin.layout.estimatedPrependHeight(after: estimate.count, documentHeight: clip.documentRect.height) {
            // Aim inside the clip. A small overestimate at its top could
            // leave the saved row unmounted for the entire first layout.
            bounds.origin.y = max(0, estimate.origin + added - bounds.height / 2)
        } else {
            bounds.origin.y = scrollRange - pin.distanceFromBottom
        }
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
        // SwiftUI can publish an estimated offset before AppKit has even
        // attached the clip, or while it is still at the bottom. A real
        // native scroll changes the clip or starts a gesture first.
        let correctingLayout = follow.tracker.isFollowing && !follow.tracker.isUserInteracting
            && metrics.distanceFromBottom > 1 && (scrollView.map { scroll in
                let clip = scroll.contentView
                return clip.bounds.maxY >= clip.documentRect.maxY - 1
            } ?? true)
        let action = follow.handleMetrics(metrics, isResizing: correctingLayout || activeReflows > 0,
                                          observesScrollPhases: true)
        if metrics.scrollRange != previousRange {
            restorePrependPosition()
            restoreReadingPosition()
        } else if let pin = readingPin, pin.reason != .gesture, let clip = scrollView?.contentView,
                  abs(clip.bounds.minY - metrics.visibleMinY) <= 1, abs(clip.bounds.minY - pin.origin) > 1 {
            // A page key can move the clip without a didLiveScroll event.
            // Record the step before an incoming reply changes the range.
            if follow.tracker.isFollowing { releaseReadingPosition() }
            else { moveReadingPosition(in: clip) }
        }
        if prependPin == nil { lastPrependClipMinY = metrics.visibleMinY }
        if pendingRestore != nil { follow.pauseFollowing() }
        else { perform(action, proxy: proxy) }
    }

    private var currentMeasurements: TimelineHistoryMeasurements {
        restoredThreadID.flatMap { window?.threadViewStates[$0]?.historyMeasurements } ?? historyMeasurements
    }

    private func beginReadingGesture(scrolling: Bool) {
        let previous = readingPin
        let anchorGesture = scrolling && currentMeasurements.usesPagedHistory
        let anchor = previous != nil || workingRowID != nil || anchorGesture ? readingAnchor : nil
        cancelRestore()
        guard prependPin == nil else { return }
        if var previous, previous.reason == .history, let clip = scrollView?.contentView,
           nearHistoryAnchor(previous, in: clip) {
            // This row has its own measured section. Its neighbors can
            // disappear on the first step of the gesture.
            previous.rebase(to: clip.bounds.minY)
            pinReadingPosition(previous.anchor, for: .history)
        } else if let anchor, anchorGesture {
            pinReadingPosition(anchor, for: .gesture)
        } else if let anchor, anchor.offset < 0, anchor.id == workingRowID || anchor.id == previous?.anchor.id {
            pinReadingPosition(anchor, for: .reply)
        }
    }

    private func moveReadingPosition(in clip: NSClipView) {
        let minY = clip.bounds.minY
        if prependPin != nil {
            // A page can arrive while the reader is still scrolling.
            let delta = minY - lastPrependClipMinY
            lastPrependClipMinY = minY
            prependPin?.distanceFromBottom = max(0, scrollRange - minY)
            if abs(delta) > 0.1 {
                prependPin?.estimate = nil
                prependPin?.targetOffset -= delta
                prependPin?.readerMoved = true
            }
        } else if var pin = readingPin {
            // Keep the step that crosses the start of a long reply. Earlier
            // rows can shift the entire lazy prefix as they are measured.
            let leftReply = pin.anchor.offset >= 0
            pin.rebase(to: minY)
            readingPin = pin
            if pin.reason == .gesture {
                // Transfer the pin as the reader moves past a row. A change
                // in document height can clamp the clip between wheel steps.
                if positions.visibleOffset(for: pin.anchor.id, in: clip.bounds) == nil,
                   let row = positions.readingAnchor(in: clip.bounds) {
                    pinReadingPosition(.init(id: row.id, offset: row.offset), for: .gesture)
                }
            } else if pin.reason == .history {
                if !nearHistoryAnchor(pin, in: clip) {
                    // Continue tracking through a long gesture that started
                    // on the row kept alive for an earlier prepend.
                    if currentMeasurements.usesPagedHistory, let row = positions.readingAnchor(in: clip.bounds) {
                        pinReadingPosition(.init(id: row.id, offset: row.offset), for: .gesture)
                    } else {
                        releaseReadingPosition()
                    }
                }
            } else if leftReply || pin.anchor.offset >= max(0, minY) {
                // A scrollbar jump may land nearer to the document start.
                releaseReadingPosition()
            }
        }
    }

    func syncLiveScroll(_ event: TimelineScrollEvent, proxy: ScrollViewProxy) {
        if event == .began || (event == .selectedText && atBottom && !follow.tracker.isUserInteracting) {
            beginReadingGesture(scrolling: event == .began)
        } else if event == .movedUp || event == .movedDown, let clip = scrollView?.contentView {
            moveReadingPosition(in: clip)
        }
        let action = follow.tracker.handleLiveScroll(event, now: ProcessInfo.processInfo.systemUptime)
        if event == .ended || event == .clearedSelection, let pin = readingPin {
            if follow.tracker.isFollowing || (pin.reason == .reply && pin.anchor.offset >= 0) {
                releaseReadingPosition()
            } else if pin.reason == .gesture {
                if let anchor = readingAnchor, anchor.id == workingRowID, anchor.offset < 0 {
                    pinReadingPosition(anchor, for: .reply)
                } else {
                    releaseReadingPosition()
                }
            }
        }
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
