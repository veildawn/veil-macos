import Foundation
import SwiftUI

/// Native scroll view events arrive before SwiftUI publishes the next layout.
public enum TimelineScrollEvent: Sendable {
    case began, movedUp, movedDown, ended
    case selectedText, clearedSelection
}

/// Quantized layout snapshot of a scroll view's content and visible viewport.
public struct ScrollViewportMetrics: Equatable, Sendable {
    public let contentHeight: CGFloat
    public let viewportWidth: CGFloat
    public let viewportHeight: CGFloat
    public let visibleMinY: CGFloat
    public let visibleMaxY: CGFloat

    public init(contentHeight: CGFloat, viewportHeight: CGFloat, visibleMinY: CGFloat, visibleMaxY: CGFloat, viewportWidth: CGFloat = 0) {
        self.contentHeight = max(0, contentHeight)
        self.viewportWidth = max(0, viewportWidth)
        self.viewportHeight = max(0, viewportHeight)
        self.visibleMinY = visibleMinY
        self.visibleMaxY = visibleMaxY
    }

    /// Total scrollable distance in points.
    public var scrollRange: CGFloat {
        max(0, contentHeight - viewportHeight)
    }

    /// Ignore elastic overscroll and stale offsets while a lazy stack is resizing.
    fileprivate var boundedMinY: CGFloat {
        min(scrollRange, max(0, visibleMinY))
    }

    /// Distance from the bottom edge of the visible viewport to the end of content.
    public var distanceFromBottom: CGFloat {
        max(0, contentHeight - visibleMaxY)
    }

    /// Whether content is scrolled past the top edge of the viewport.
    public var hasTopOverflow: Bool {
        visibleMinY > 2
    }

    /// Quantizes layout bounds to 1 pt to prevent sub-pixel layout feedback churn.
    public static func quantized(contentHeight: CGFloat, visibleBounds: CGRect) -> ScrollViewportMetrics {
        ScrollViewportMetrics(
            contentHeight: max(0, contentHeight.rounded()),
            viewportHeight: max(0, visibleBounds.height.rounded()),
            visibleMinY: visibleBounds.minY.rounded(),
            visibleMaxY: visibleBounds.maxY.rounded(),
            viewportWidth: visibleBounds.width.rounded()
        )
    }
}

/// Pure, deterministic state machine coordinating auto-scroll following without
/// fighting user scrolling, layout shrinkage, or multi-frame programmatic jumps.
public struct AutoScrollTracker: Sendable {
    /// Scroll action emitted by state transitions.
    public enum Action: Equatable, Sendable {
        case none
        case scrollToBottom(animated: Bool)
    }

    public let bottomThreshold: CGFloat
    public let upwardScrollTolerance: CGFloat
    public let jumpButtonMinRange: CGFloat
    public let programmaticGuardDuration: TimeInterval

    public private(set) var isFollowing: Bool
    public private(set) var scrollRange: CGFloat = 0
    public private(set) var distanceFromBottom: CGFloat = 0
    public private(set) var isUserInteracting: Bool = false

    private var lastMetrics: ScrollViewportMetrics?
    private var programmaticDeadline: TimeInterval?
    private var reflowDeadline: TimeInterval?
    private var priorBottom: (offset: CGFloat, deadline: TimeInterval)?
    // An upward step can be released once everything fits. A selection
    // still protects the first line that will grow beyond the viewport.
    private enum Hold { case reading, selection }
    private var hold: Hold?

    private var canResume: Bool {
        isNearBottom && (hold == nil || (hold == .reading && scrollRange <= 1))
    }

    public init(
        following: Bool = true,
        bottomThreshold: CGFloat = 24,
        upwardScrollTolerance: CGFloat = 4,
        jumpButtonMinRange: CGFloat = 120,
        programmaticGuardDuration: TimeInterval = 0.45
    ) {
        self.isFollowing = following
        self.bottomThreshold = bottomThreshold
        self.upwardScrollTolerance = upwardScrollTolerance
        self.jumpButtonMinRange = jumpButtonMinRange
        self.programmaticGuardDuration = programmaticGuardDuration
    }

    /// A starting estimate for a new scroll view, bounded during rubber-banding.
    public var scrollFraction: CGFloat {
        guard scrollRange > 0 else { return isFollowing ? 1 : 0 }
        return max(0, min(1, 1 - distanceFromBottom / scrollRange))
    }

    /// Whether the viewport is within `bottomThreshold` points of the bottom.
    public var isNearBottom: Bool {
        distanceFromBottom <= bottomThreshold
    }

    /// Whether a floating "jump to bottom" affordance should be presented.
    public var shouldShowJumpToBottom: Bool {
        !isFollowing && scrollRange > jumpButtonMinRange && distanceFromBottom > bottomThreshold
    }

    /// Resets cached geometry and interaction state (e.g. when switching threads).
    public mutating func reset(following: Bool) {
        isFollowing = following
        scrollRange = 0
        distanceFromBottom = 0
        isUserInteracting = false
        lastMetrics = nil
        programmaticDeadline = nil
        reflowDeadline = nil
        priorBottom = nil
        hold = nil
    }

    /// Disengages auto-follow before an explicit jump away from the bottom.
    public mutating func pauseFollowing() {
        isFollowing = false
        if hold == .selection { hold = nil }
        programmaticDeadline = nil
        reflowDeadline = nil
        priorBottom = nil
    }

    /// Re-engages auto-follow and arms the programmatic scroll guard.
    @discardableResult
    public mutating func requestScrollToBottom(animated: Bool, now: TimeInterval) -> Action {
        isFollowing = true
        isUserInteracting = false
        hold = nil
        programmaticDeadline = now + programmaticGuardDuration
        return .scrollToBottom(animated: animated)
    }

    /// A lazy stack can revise its estimated height and origin in the same
    /// layout pass, hiding a wheel step from the document geometry observer.
    public mutating func handleLiveScroll(_ event: TimelineScrollEvent, now: TimeInterval) -> Action {
        switch event {
        case .selectedText:
            if isFollowing && !isUserInteracting {
                pauseFollowing()
                hold = .selection
            }
            return .none
        case .clearedSelection:
            releaseSelection()
            return .none
        case .began, .ended:
            return handleScrollPhase(interacting: event == .began, now: now)
        case .movedUp:
            hold = .reading
            pauseFollowing()
            return .none
        case .movedDown:
            // A real reversal can coincide with measuring a lazily mounted
            // row. Let geometry decide when the bottom is actually in reach.
            hold = nil
            return .none
        }
    }

    private mutating func releaseSelection() {
        guard hold == .selection else { return }
        isFollowing = distanceFromBottom <= 1
        hold = isFollowing ? nil : .reading
    }

    /// A retained page may lose its scroll view in the middle of a gesture.
    /// Release the gesture without scrolling an invisible document.
    public mutating func cancelInteraction() {
        isUserInteracting = false
        releaseSelection()
    }

    /// Updates active user scroll interaction state from `ScrollPhase`.
    public mutating func handleScrollPhase(
        interacting: Bool,
        autoFollowEnabled: Bool = true,
        now: TimeInterval
    ) -> Action {
        let wasInteracting = isUserInteracting
        isUserInteracting = interacting
        if interacting {
            if hold == .selection { hold = nil }
            programmaticDeadline = nil
            reflowDeadline = nil
            priorBottom = nil
            return .none
        }
        if wasInteracting {
            if isFollowing && autoFollowEnabled && distanceFromBottom > 1 {
                programmaticDeadline = now + programmaticGuardDuration
                return .scrollToBottom(animated: false)
            }
            if !isFollowing && canResume {
                isFollowing = true
            }
        }
        return .none
    }

    /// Handles a content-update signal (such as a timeline revision bump) before or
    /// alongside layout measurement.
    public mutating func handleContentSignal(
        autoFollowEnabled: Bool = true,
        now: TimeInterval
    ) -> Action {
        guard autoFollowEnabled, isFollowing, !isUserInteracting else { return .none }
        if lastMetrics == nil || distanceFromBottom > 1 {
            programmaticDeadline = now + programmaticGuardDuration
            return .scrollToBottom(animated: false)
        }
        return .none
    }

    /// Processes quantized geometry updates and decides whether to follow the bottom.
    public mutating func handleMetrics(
        _ metrics: ScrollViewportMetrics,
        autoFollowEnabled: Bool = true,
        isResizing: Bool = false,
        observesScrollPhases: Bool = false,
        now: TimeInterval
    ) -> Action {
        let previous = lastMetrics
        let priorBottom = self.priorBottom
        self.priorBottom = nil
        lastMetrics = metrics
        scrollRange = metrics.scrollRange
        distanceFromBottom = metrics.distanceFromBottom

        guard metrics.contentHeight > 0, metrics.viewportHeight > 0 else {
            return .none
        }

        let nearBottom = metrics.distanceFromBottom <= bottomThreshold
        let contentOrRangeChanged: Bool
        let userScrolledUp: Bool
        let movedDown: Bool

        if let previous {
            let minYDelta = metrics.boundedMinY - previous.boundedMinY
            let distDelta = metrics.distanceFromBottom - previous.distanceFromBottom
            let resizing = (isResizing || previous.viewportWidth != metrics.viewportWidth) && !isUserInteracting
            // An estimated height can temporarily clamp the clip to the
            // bottom before the previous reading line has been restored.
            if resizing, !isFollowing, metrics.scrollRange > 1 { return .none }
            if resizing && isFollowing {
                reflowDeadline = now + programmaticGuardDuration
            }
            let heightChanged = abs(metrics.scrollRange - previous.scrollRange) > 0.5
                || abs(metrics.contentHeight - previous.contentHeight) > 0.5
            // Lazy image rows can correct the height after the width settles.
            // The old offset can also linger beyond the new bottom for a frame.
            // Keep ordinary in-bounds wheel scrolling responsive on macOS 14.
            let staleOffset = previous.visibleMinY > previous.scrollRange + 1
            let settling = reflowDeadline.map { now < $0 } ?? false
            // Lazy rows can change both origin and extent in a single frame
            // even without a resize (e.g. when a tool result replaces a spinner).
            // With explicit gesture phases, distinguish that from a wheel step.
            // On mount the dock can grow after the initial bottom anchor.
            // SwiftUI may briefly replay the exact old offset one frame later.
            let idle = observesScrollPhases && !isUserInteracting
            if idle, isFollowing, metrics.scrollRange > previous.scrollRange,
               previous.distanceFromBottom <= 1, metrics.distanceFromBottom <= 1 {
                self.priorBottom = (previous.boundedMinY, now + programmaticGuardDuration)
            }
            let replayedBottom = priorBottom.map { now < $0.deadline && abs(metrics.boundedMinY - $0.offset) <= 1 } ?? false
            let layoutCorrection = idle && (heightChanged || replayedBottom)
            let reflow = resizing || layoutCorrection || (settling && (heightChanged || staleOffset))
            contentOrRangeChanged = reflow || heightChanged
            // A whole wheel interaction can be just one quantized point. Applying
            // the layout tolerance to it would snap back at the end of every step.
            let tolerance = isUserInteracting ? 0 : upwardScrollTolerance
            userScrolledUp = !reflow && minYDelta < -tolerance && distDelta > tolerance
            // A lazy layout correction can push the origin down by the exact
            // height of a new line. It is not a request to resume following.
            movedDown = minYDelta > tolerance && !reflow && (!heightChanged || distDelta < 0)
        } else {
            contentOrRangeChanged = false
            userScrolledUp = false
            movedDown = false
        }

        if userScrolledUp {
            hold = .reading
            pauseFollowing()
            return .none
        }

        if movedDown || (metrics.scrollRange <= 1 && hold != .selection) {
            hold = nil
        }

        if nearBottom {
            programmaticDeadline = nil
        } else if let deadline = programmaticDeadline, deadline <= now {
            programmaticDeadline = nil
        }

        let inProgrammaticGuard = programmaticDeadline != nil

        if isUserInteracting {
            if !isFollowing && canResume {
                isFollowing = true
            }
            return .none
        }

        if isFollowing {
            if nearBottom {
                if autoFollowEnabled && contentOrRangeChanged && metrics.distanceFromBottom > 1 {
                    programmaticDeadline = now + programmaticGuardDuration
                    return .scrollToBottom(animated: false)
                }
                return .none
            }
            if autoFollowEnabled && (contentOrRangeChanged || inProgrammaticGuard || previous == nil) {
                if contentOrRangeChanged || previous == nil {
                    programmaticDeadline = now + programmaticGuardDuration
                    return .scrollToBottom(animated: false)
                }
                return .none
            }
            isFollowing = false
            return .none
        } else {
            if canResume {
                isFollowing = true
            }
            return .none
        }
    }
}

/// Publish only policy transitions. Pixel offsets must not invalidate the
/// transcript, the composer or even the floating jump button.
@MainActor @Observable
public final class AutoScrollBox {
    public private(set) var followsSizeChanges: Bool
    public private(set) var isFollowing: Bool
    public private(set) var showsJump = false

    @ObservationIgnored public var tracker: AutoScrollTracker {
        didSet {
            let follows = tracker.isFollowing && !tracker.isUserInteracting
            if follows != (oldValue.isFollowing && !oldValue.isUserInteracting) { followsSizeChanges = follows }
            if tracker.isFollowing != oldValue.isFollowing { isFollowing = tracker.isFollowing }
            if tracker.shouldShowJumpToBottom != oldValue.shouldShowJumpToBottom { showsJump = tracker.shouldShowJumpToBottom }
        }
    }

    public init(following: Bool = true) {
        tracker = AutoScrollTracker(following: following)
        isFollowing = following
        followsSizeChanges = following
    }

    public func reset(following: Bool) {
        tracker.reset(following: following)
    }

    public func pauseFollowing() {
        tracker.pauseFollowing()
    }

    @discardableResult
    public func requestScrollToBottom(animated: Bool) -> AutoScrollTracker.Action {
        tracker.requestScrollToBottom(animated: animated, now: ProcessInfo.processInfo.systemUptime)
    }

    public func handleScrollPhase(interacting: Bool, autoFollowEnabled: Bool = true) -> AutoScrollTracker.Action {
        tracker.handleScrollPhase(
            interacting: interacting,
            autoFollowEnabled: autoFollowEnabled,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    public func handleContentSignal(autoFollowEnabled: Bool = true) -> AutoScrollTracker.Action {
        tracker.handleContentSignal(
            autoFollowEnabled: autoFollowEnabled,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    public func handleMetrics(
        _ metrics: ScrollViewportMetrics,
        autoFollowEnabled: Bool = true,
        isResizing: Bool = false,
        observesScrollPhases: Bool = false
    ) -> AutoScrollTracker.Action {
        tracker.handleMetrics(
            metrics,
            autoFollowEnabled: autoFollowEnabled,
            isResizing: isResizing,
            observesScrollPhases: observesScrollPhases,
            now: ProcessInfo.processInfo.systemUptime
        )
    }
}

/// The waiting hint extends the same button so the actions never overlap.
public struct TimelineJumpButton: View {
    let follow: AutoScrollBox
    let title: Text
    let isRunning: Bool
    let hint: Text?
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isThreadPageActive) private var active
    @Environment(\.appearsActive) private var foreground
    @State private var hovering = false

    public init(follow: AutoScrollBox, title: Text, isRunning: Bool = false, hint: Text? = nil, action: @escaping () -> Void) {
        self.follow = follow
        self.title = title
        self.isRunning = isRunning
        self.hint = hint
        self.action = action
    }

    private var isVisible: Bool { follow.showsJump || (hint != nil && !follow.isFollowing) }
    private var canAnimate: Bool { active && isRunning && !reduceMotion }

    public var body: some View {
        Group {
            if isVisible {
                Button(action: action) {
                    HStack(spacing: 5) {
                        arrowIcon
                        if let hint {
                            hint.font(.system(size: 12, weight: .medium)).lineLimit(1)
                        }
                    }
                    .foregroundStyle(VeilTheme.primaryText)
                    .padding(.horizontal, hint == nil ? 0 : 12)
                    .frame(minWidth: 30, minHeight: 30)
                    .background(VeilTheme.surfaceRaised, in: Capsule())
                    .overlay {
                        Capsule()
                            .fill(VeilTheme.badge.opacity(hovering ? 0.09 : 0))
                            .allowsHitTesting(false)
                    }
                    .overlay(Capsule().strokeBorder(VeilTheme.border))
                    .overlay {
                        if isRunning {
                            JumpButtonGlow(animated: canAnimate, hovering: hovering)
                        }
                    }
                    .shadow(color: VeilTheme.badge.opacity(glowAlpha), radius: hovering ? 13 : 8, y: 3)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.18 : 0.12), radius: 5, y: 2)
                    .animation(canAnimate ? .easeOut(duration: 0.18) : nil, value: hovering)
                }
                .buttonStyle(JumpButtonStyle(hovering: hovering, animated: canAnimate))
                .onHover { hovering = $0 }
                .help(title)
                .accessibilityLabel(hint ?? title)
                .transition(canAnimate && foreground
                    ? .opacity.combined(with: .scale(scale: 0.84)).combined(with: .offset(y: 6))
                    : .identity)
            }
        }
        .animation(canAnimate && foreground ? .spring(duration: 0.38, bounce: 0.2) : nil, value: isVisible)
    }

    private var glowAlpha: Double {
        guard isRunning else { return 0 }
        let base = colorScheme == .dark ? 0.26 : 0.16
        return hovering ? base + 0.14 : base
    }

    private var arrowIcon: some View {
        Image(systemName: "arrow.down")
            .font(.system(size: 12, weight: .semibold))
            .opacity(canAnimate ? 0 : 1)
            .overlay {
                if canAnimate {
                    AnimationLayer(make: { JumpArrowLayerView() }) { view, environment in
                        view.icon.contentTintColor = NSColor(cgColor: VeilTheme.primaryText.resolve(in: environment).cgColor)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .shadow(color: VeilTheme.badge.opacity(isRunning && hovering ? 0.45 : 0), radius: 3)
            .offset(y: hovering && canAnimate ? 1.2 : 0)
    }
}

private struct JumpButtonStyle: ButtonStyle {
    let hovering: Bool
    let animated: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(animated ? (configuration.isPressed ? 0.92 : (hovering ? 1.05 : 1)) : 1)
            .animation(animated ? .easeOut(duration: 0.14) : nil, value: configuration.isPressed)
            .animation(animated ? .easeOut(duration: 0.18) : nil, value: hovering)
    }
}

public extension View {
    /// Reports whether the user is actively dragging, tracking, or decelerating a scroll view
    /// on macOS 15+ / iOS 18+, while remaining a safe no-op on macOS 14 / iOS 17.
    @ViewBuilder
    func veilScrollInteractionObserver(_ onChange: @escaping (Bool) -> Void) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            onScrollPhaseChange { oldPhase, newPhase in
                let wasInteracting = oldPhase == .tracking || oldPhase == .interacting || oldPhase == .decelerating
                let isInteracting = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
                if wasInteracting != isInteracting {
                    onChange(isInteracting)
                }
            }
        } else {
            self
        }
    }
}

/// Start on the newest step without overriding a reader who later scrolls up.
private struct LiveScrollStart: ViewModifier {
    let isLive: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.defaultScrollAnchor(isLive ? .bottom : nil, for: .initialOffset)
        } else {
            content
        }
    }
}

/// Reusable auto-following vertical scroll container for bounded live logs and activity lists.
public struct AutoFollowingScrollView<Content: View>: View {
    let isLive: Bool
    let topFadeHeight: CGFloat
    private let content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var box = AutoScrollBox(following: true)
    @State private var showsTopFade = false

    private static var endAnchorID: String { "auto-scroll-end" }

    public init(isLive: Bool = true, topFadeHeight: CGFloat = 0, @ViewBuilder content: () -> Content) {
        self.isLive = isLive
        self.topFadeHeight = max(0, topFadeHeight)
        self.content = content()
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    content
                    Color.clear
                        .frame(height: 1)
                        .id(Self.endAnchorID)
                }
                .onGeometryChange(for: ScrollViewportMetrics?.self) { geometry in
                    guard let visible = geometry.bounds(of: .scrollView) else { return nil }
                    return ScrollViewportMetrics.quantized(
                        contentHeight: geometry.size.height,
                        visibleBounds: visible
                    )
                } action: { metrics in
                    guard let metrics else { return }
                    if topFadeHeight > 0 {
                        let shouldFade = metrics.hasTopOverflow
                        if showsTopFade != shouldFade { showsTopFade = shouldFade }
                    }
                    perform(box.handleMetrics(metrics, autoFollowEnabled: isLive), proxy: proxy)
                }
            }
            .modifier(LiveScrollStart(isLive: isLive))
            .veilScrollInteractionObserver { interacting in
                perform(box.handleScrollPhase(interacting: interacting, autoFollowEnabled: isLive), proxy: proxy)
            }
            .onAppear {
                if isLive {
                    box.reset(following: true)
                    perform(box.requestScrollToBottom(animated: false), proxy: proxy)
                } else {
                    box.reset(following: false)
                }
            }
            .onChange(of: isLive) { _, live in
                if !live {
                    box.pauseFollowing()
                } else if box.tracker.isNearBottom {
                    perform(box.requestScrollToBottom(animated: false), proxy: proxy)
                }
            }
            .mask {
                if showsTopFade, topFadeHeight > 0 {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: topFadeHeight)
                        Color.black
                    }
                } else {
                    Color.black
                }
            }
        }
    }

    private func perform(_ action: AutoScrollTracker.Action, proxy: ScrollViewProxy) {
        action.perform(proxy: proxy, bottomID: Self.endAnchorID, reduceMotion: reduceMotion)
    }
}

public extension AutoScrollTracker.Action {
    @MainActor
    func perform(proxy: ScrollViewProxy, bottomID: String, reduceMotion: Bool) {
        switch self {
        case .none:
            return
        case let .scrollToBottom(animated):
            if animated && !reduceMotion {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
        }
    }
}
