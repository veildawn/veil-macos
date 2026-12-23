import Foundation
import VeilEngine

/// The page as Chromium's native GPU Core Animation context for viewers on this
/// Mac (architecture §10.4): the GPU process's `CAContext` id and the page size
/// it shows. The viewer hosts the context directly with `CALayerHost`, the way
/// Chromium's browser process and ChatGPT Atlas show their GPU compositor; no
/// frame is copied, encoded, decoded, or relayed through veild.
public struct PageLayer: Sendable, Equatable {
    /// The CAContext id to host; 0 when the kernel cannot present, and video follows.
    public var context: UInt32
    /// Page size in device pixels, and the device scale it was rendered at.
    public var width: Int
    public var height: Int
    public var scale: Double
}

extension LivePage.State {
    func hiddenAge(at now: ContinuousClock.Instant) -> Duration? {
        guard !closed, !visible, let hiddenSince, watchers.isEmpty, inputStreams.isEmpty, humanActiveUntil <= now,
              activeReads == 0, videoSinks.isEmpty, !streaming, !presenting else { return nil }
        return now - hiddenSince
    }
}

extension LivePage {
    /// Never navigate or discard the document: a hidden tab can hold an unsaved
    /// form. Ask Chromium to collect unreachable JS once per idle period.
    func trimIfIdle(underPressure: Bool, now: ContinuousClock.Instant = .now) async {
        guard !driver.loading, driver.dialog == nil, !driver.channel.isFrozen else { return }
        let trim = state.withLock { state -> Bool in
            guard let age = state.hiddenAge(at: now) else { return false }
            if underPressure {
                if let last = state.lastPressureTrim, now - last < .seconds(60) { return false }
                state.lastPressureTrim = now
            } else {
                guard !state.trimmedWhileHidden, age >= .seconds(180) else { return false }
            }
            state.trimmedWhileHidden = true
            return true
        }
        if trim { _ = try? await driver.call("HeapProfiler.collectGarbage", timeout: .seconds(2)) }
        let minimumAge = Duration.seconds(underPressure ? 30 : 300)
        guard !Task.isCancelled, driver.canFreeze,
              let age = state.withLock({ $0.hiddenAge(at: now) }), age >= minimumAge,
              await driver.hasIdleMedia(), driver.canFreeze else { return }
        // A viewer or a recording sink may have arrived while waiting for the renderer.
        state.withLock { state in
            guard let age = state.hiddenAge(at: now), age >= minimumAge else { return }
            driver.channel.freezeIfIdle()
        }
    }

    /// Video goes to the watchers that decode it: those without the layer, and
    /// layer watchers while the layer is unavailable.
    func broadcastVideo(_ frame: KernelVideoFrame) {
        let (targets, sinks) = state.withLock { state -> ([AsyncStream<WatchEvent>.Continuation], [@Sendable (KernelVideoFrame) -> Void]) in
            let fallback = state.layer?.context == 0
            let targets = state.watchers.compactMap { id, watcher in fallback || !state.layerWatchers.contains(id) ? watcher : nil }
            let sinks = state.videoSinks.values.map(\.sink)
            return (targets, sinks)
        }
        for watcher in targets { watcher.yield(.video(frame)) }
        for sink in sinks { sink(frame) }
    }
}

extension BrowserService {
    enum ViewerKind { case video, layer }

    package func trimIdlePages(underPressure: Bool) async {
        let pages = state.withLock { Array($0.pages.values) }
        for page in pages {
            guard !Task.isCancelled else { return }
            await page.trimIfIdle(underPressure: underPressure)
        }
    }

    // MARK: Viewers

    /// Frames, overlay and page state for one viewer. The first video viewer
    /// starts encoding and the last one leaving stops it (SRF-02). A viewer on
    /// this Mac that can host the layer (`layer`) gets it instead of video, and
    /// as long as only such viewers watch, nothing is encoded.
    public func watch(_ surface: SurfaceID, layer wantsLayer: Bool = false) async throws -> AsyncStream<WatchEvent> {
        let page = try await ensureLive(surface)
        let kernel = kernel(for: page)
        let layer = wantsLayer && kernel?.info["layer"]?.bool == true
        let id = UUID()
        let (stream, continuation) = AsyncStream<WatchEvent>.makeStream(bufferingPolicy: .bufferingNewest(240))
        let alreadyClosed = page.state.withLock { state -> Bool in
            guard !state.closed else { return true }
            state.watchers[id] = continuation
            if layer { state.layerWatchers.insert(id) }
            return false
        }
        if alreadyClosed {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self, weak page] _ in
            guard let self, let page else { return }
            page.state.withLock { state in
                state.watchers[id] = nil
                state.layerWatchers.remove(id)
            }
            self.reconcileViewers(page)
        }
        continuation.yield(.page(page.liveState()))
        if let record = await processor.read({ state in state.browserPages[surface]?.threadID.flatMap { state.browserSpaces[$0] } }) {
            let isActing = state.withLock { $0.acting.contains(record.threadID) }
            continuation.yield(.overlay(overlay(record, acting: isActing, page: page)))
        }
        reconcileViewers(page, joined: layer ? .layer : .video)
        if layer, let current = page.state.withLock({ $0.layer }) { continuation.yield(.layer(current)) }
        return stream
    }

    public func setInputStream(_ surface: SurfaceID, token: UUID, open: Bool) {
        guard let page = live(surface) else { return }
        page.state.withLock { state in
            if open {
                state.inputStreams.insert(token)
            } else {
                state.inputStreams.remove(token)
            }
        }
        reconcileViewers(page)
    }

    /// Brings the kernel's outputs for a page in line with its watchers:
    /// present while any watcher hosts the layer, stream video while any
    /// watcher decodes it, and occlude/mute offscreen pages when neither a
    /// human viewer, active human input, recording sink, nor active agent turn uses them.
    func reconcileViewers(_ page: LivePage, joined: ViewerKind? = nil) {
        let (agentActive, humanControlled) = state.withLock { state -> (Bool, Bool) in
            let active: Bool
            let human: Bool
            if let thread = page.threadID {
                let space = state.spaces[thread]
                active = state.acting.contains(thread)
                    || (space?.lifecycle == .active && space?.controller == .agent(thread))
                human = space?.controller.isExplicitHuman == true
                    || space?.waitingHandback == true
                    || {
                        if case .human = space?.controller { return true }
                        return false
                    }()
            } else {
                active = false
                human = false
            }
            return (active, human)
        }
        let kernel = kernel(for: page)
        let plan = page.state.withLock { state -> (
            visibility: (visible: Bool, muted: Bool)?,
            present: Bool?,
            stream: (on: Bool, first: Bool, fps: Int, bitrate: Int)?
        ) in
            let hasHumanWatchers = !state.closed && !state.watchers.isEmpty
            let hasHumanInput = !state.closed && (!state.inputStreams.isEmpty || ContinuousClock.now < state.humanActiveUntil)
            let layerWanted = !state.closed && !state.layerWatchers.isEmpty
            let fallback = state.layer?.context == 0
            let hasHumanVideo = state.watchers.keys.contains { !state.layerWatchers.contains($0) } || (layerWanted && fallback)
            let recordingFPS = state.videoSinks.values.map(\.fps).max()
            let videoWanted = !state.closed && (hasHumanVideo || recordingFPS != nil)
            let shouldBeVisible = !state.closed && (hasHumanWatchers || hasHumanInput || humanControlled || recordingFPS != nil || agentActive || state.activeReads > 0)
            if shouldBeVisible { page.driver.channel.wake() }
            let shouldBeMuted = state.closed || !hasHumanWatchers
            var visibility: (visible: Bool, muted: Bool)?
            if shouldBeVisible != state.visible || shouldBeMuted != state.muted {
                if shouldBeVisible != state.visible {
                    state.hiddenSince = shouldBeVisible ? nil : .now
                    state.trimmedWhileHidden = false
                }
                state.visible = shouldBeVisible
                state.muted = shouldBeMuted
                visibility = (shouldBeVisible, shouldBeMuted)
            }
            var present: Bool?
            if layerWanted != state.presenting {
                state.presenting = layerWanted
                if !layerWanted { state.layer = nil }
                present = layerWanted
            }
            var stream: (on: Bool, first: Bool, fps: Int, bitrate: Int)?
            if videoWanted {
                let needsKeyframe = joined == .video || (joined == .layer && fallback)
                let fps = hasHumanVideo ? 60 : (recordingFPS ?? 15)
                let bitrate = hasHumanVideo ? 8_000_000 : 2_500_000
                if !state.streaming || needsKeyframe { stream = (true, !state.streaming, fps, bitrate) }
                state.streaming = true
            } else if state.streaming {
                state.streaming = false
                stream = (false, false, 0, 0)
            }
            return (visibility, present, stream)
        }
        if let visibility = plan.visibility {
            kernel?.control([
                "op": "visible",
                "page": JSON(page.kernelPage),
                "visible": JSON(visibility.visible),
                "muted": JSON(visibility.muted),
            ])
        }
        if let present = plan.present {
            kernel?.control(["op": "present", "page": JSON(page.kernelPage), "on": JSON(present)])
        }
        if let stream = plan.stream {
            if stream.on {
                kernel?.control(["op": "stream", "page": JSON(page.kernelPage), "on": true, "keyframe": true, "fps": JSON(stream.fps),
                                 "bitrate": JSON(stream.first ? stream.bitrate : 0)])
            } else {
                kernel?.control(["op": "stream", "page": JSON(page.kernelPage), "on": false])
            }
        }
    }

    func withTemporaryVisibility<T>(_ page: LivePage, _ body: () async throws -> T) async rethrows -> T {
        page.state.withLock { $0.activeReads += 1 }
        reconcileViewers(page)
        defer {
            page.state.withLock { $0.activeReads = max(0, $0.activeReads - 1) }
            reconcileViewers(page)
        }
        return try await body()
    }

    /// Requests an immediate H.264 keyframe (with SPS/PPS config) when a video viewer falls behind.
    public func requestKeyframe(_ surface: SurfaceID) {
        guard let page = state.withLock({ $0.pages[surface] }), let kernel = kernel(for: page) else { return }
        enum DispatchPlan {
            case none
            case immediate
            case delayed(Duration)
        }
        let throttle: Duration = .milliseconds(50)
        let plan: DispatchPlan = page.state.withLock { state in
            guard !state.closed, state.streaming else { return .none }
            let now = ContinuousClock.now
            let elapsed = now - state.lastKeyframeRequest
            if elapsed >= throttle {
                state.lastKeyframeRequest = now
                return .immediate
            }
            guard !state.keyframeCoalescePending else { return .none }
            state.keyframeCoalescePending = true
            return .delayed(throttle - elapsed)
        }
        switch plan {
        case .none:
            break
        case .immediate:
            kernel.control(["op": "stream", "page": JSON(page.kernelPage), "on": true, "keyframe": true])
        case let .delayed(delay):
            Task { [weak self, weak page] in
                try? await Task.sleep(for: delay)
                guard let self, let page else { return }
                let currentKernel = self.kernel(for: page)
                let shouldSend = page.state.withLock { state -> Bool in
                    state.keyframeCoalescePending = false
                    guard !state.closed, state.streaming else { return false }
                    state.lastKeyframeRequest = ContinuousClock.now
                    return true
                }
                if shouldSend {
                    currentKernel?.control(["op": "stream", "page": JSON(page.kernelPage), "on": true, "keyframe": true])
                }
            }
        }
    }

    /// The kernel's `layer` event: Chromium's GPU `CAContext`, or a new page size.
    /// Context 0 means it cannot present; its layer viewers fall back to video.
    func layerReported(_ page: LivePage, _ event: JSON) {
        let context = event["context"]?.double.map { UInt32(clamping: Int64($0)) } ?? 0
        let reported = PageLayer(context: context, width: event["width"]?.int ?? 0, height: event["height"]?.int ?? 0,
                                 scale: event["scale"]?.double ?? 1)
        let (targets, fellBack, recovered) = page.state.withLock { state -> ([AsyncStream<WatchEvent>.Continuation], Bool, Bool) in
            guard state.presenting else { return ([], false, false) }
            let wasFallback = state.layer?.context == 0
            state.layer = reported
            let targets = state.watchers.compactMap { id, watcher in state.layerWatchers.contains(id) ? watcher : nil }
            return (targets, reported.context == 0 && !wasFallback, reported.context != 0 && wasFallback)
        }
        for watcher in targets { watcher.yield(.layer(reported)) }
        if fellBack {
            reconcileViewers(page, joined: .layer)
        } else if recovered {
            reconcileViewers(page)
        }
    }

    /// Starts the kernel in the background when a person opens the browser panel, so the first page does not wait for it.
    public func prewarm() {
        guard isAvailable else { return }
        let busy = state.withLock { s in s.stopping || s.launching != nil || (s.kernel.map { $0.process.exitStatus == nil } ?? false) }
        guard !busy else { return }
        Task { [weak self] in _ = try? await self?.kernel() }
    }
}
