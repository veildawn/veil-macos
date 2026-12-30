import SwiftUI

/// MAC-01. A window can be smaller than the one in which the user sized the
/// panes. Keep the preferred widths separate from what fits in this window.
public struct WorkspaceColumns: Equatable, Sendable {
    public enum Inspector: Equatable, Sendable {
        case hidden, expanded(preferredWidth: CGFloat), fullWidth
    }

    public let sidebarRange: ClosedRange<CGFloat>
    public let sidebarWidth: CGFloat
    public let inspectorRange: ClosedRange<CGFloat>
    public let inspectorWidth: CGFloat
    public let conversationWidth: CGFloat
    public let hidesConversation: Bool

    // Two panes and the thin HSplitView divider fit beside the rail and
    // the minimum thread list even at the window's 960 pt minimum.
    public static let splitPaneMinimum: CGFloat = 350

    public init(width: CGFloat, sidebar: CGFloat?, inspector: Inspector, split: Bool = false) {
        typealias Metrics = VeilTheme.Metrics
        // Reserve space for the editor, shrink the expanded inspector first,
        // then the thread list. Only below both minima does the editor narrow.
        let readingWidth: CGFloat = split ? 2 * Self.splitPaneMinimum + 1 : (inspector == .fullWidth ? 0 : 432)
        let panelMinimum: CGFloat
        switch inspector {
        case .hidden: panelMinimum = 0
        case .expanded, .fullWidth: panelMinimum = 380
        }

        let roomForList = width - Metrics.railWidth - readingWidth - panelMinimum
        let listMax = min(Metrics.sidebarMaxWidth, max(Metrics.sidebarMinWidth, roomForList))
        sidebarRange = Metrics.sidebarMinWidth...listMax
        sidebarWidth = sidebar.map { min(listMax, max(Metrics.sidebarMinWidth, $0)) } ?? 0

        let available = width - (sidebar == nil ? 0 : Metrics.railWidth + sidebarWidth)
        switch inspector {
        case .hidden:
            inspectorRange = 0...0
            inspectorWidth = 0
            hidesConversation = false
        case let .expanded(preferredWidth):
            let panelMax = min(1400, max(panelMinimum, available - readingWidth))
            inspectorRange = panelMinimum...panelMax
            inspectorWidth = min(panelMax, max(panelMinimum, preferredWidth))
            hidesConversation = false
        case .fullWidth:
            let full = max(0, available)
            inspectorRange = full...full
            inspectorWidth = full
            hidesConversation = true
        }
        conversationWidth = hidesConversation ? 0 : max(0, available - inspectorWidth)
    }

    /// Use the same measure for messages, requests and the editor.
    public var conversationInset: CGFloat {
        Self.conversationInset(for: conversationWidth)
    }

    public static func conversationInset(for width: CGFloat) -> CGFloat {
        min(32, max(16, (width - 320) / 8))
    }
}

/// Progress includes a command, status and task controls. Preserve an editable
/// conversation beside it, or stack a separately scrollable pane in a narrow split.
public enum ConversationPanelKind: Sendable {
    case overview, orchestration

    func layout(in size: CGSize) -> (width: CGFloat, height: CGFloat, stacked: Bool) {
        let available = size.width - 328
        let progress = self == .orchestration
        if available >= (progress ? 290 : 200) {
            return (min(progress ? 382 : VeilTheme.Metrics.panelWidth, available), size.height, false)
        }
        let height = progress ? min(size.height * 0.42, max(166, size.height - 380))
                              : min(size.height / 3, max(110, size.height - 450))
        return (size.width, height, true)
    }
}

/// Keep the title bar full width while the timeline and composer share the
/// space beside the overview. A split pane can be narrower than half the window.
public struct ConversationWithOverview<Conversation: View, Overview: View>: View, Animatable {
    // Animate the space reserved for the cards. Let text wrap at the current
    // width instead of animating individual lines between two layouts.
    public var animatableData: CGFloat
    private let conversation: (CGSize) -> Conversation
    private let overview: () -> Overview
    private let kind: ConversationPanelKind

    public init(
        showsOverview: Bool,
        kind: ConversationPanelKind = .overview,
        @ViewBuilder conversation: @escaping (CGSize) -> Conversation,
        @ViewBuilder overview: @escaping () -> Overview
    ) {
        self.animatableData = showsOverview ? 1 : 0
        self.kind = kind
        self.conversation = conversation
        self.overview = overview
    }

    public var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let (panelWidth, panelHeight, stacked) = kind.layout(in: size)
            let progress = min(1, max(0, animatableData))
            let reservedWidth = stacked ? 0 : panelWidth * progress
            let reservedHeight = stacked ? panelHeight * progress : 0
            // Keep the edges of two independently scrolling views apart. Otherwise
            // clipped task rows appear to run into the first line of the transcript.
            let verticalGap = stacked && kind == .orchestration ? min(7, panelHeight / 4) : 0
            let viewport = CGSize(width: size.width - reservedWidth,
                                  height: size.height - reservedHeight - verticalGap * progress)
            conversation(viewport)
                .frame(width: viewport.width, height: viewport.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .overlay(alignment: .topTrailing) {
                    if progress > 0 {
                        overview()
                            .padding(.bottom, verticalGap)
                            .frame(width: panelWidth, height: panelHeight, alignment: .top)
                            .overlay(alignment: stacked ? .bottom : .leading) {
                                if kind == .orchestration {
                                    Rectangle().fill(VeilTheme.separator)
                                        .frame(width: stacked ? nil : 1, height: stacked ? 1 : nil)
                                        .allowsHitTesting(false)
                                }
                            }
                            .frame(width: stacked ? panelWidth : reservedWidth,
                                   height: stacked ? reservedHeight : panelHeight, alignment: .topLeading)
                            .clipped()
                            .opacity(progress)
                    }
                }
                .animation(nil, value: progress)
        }
    }
}

public enum ConversationStageState: Equatable, Sendable {
    case loading
    case ready
    case failed
}

/// Hosts a thread's timeline above a bottom-pinned composer dock.
/// Keeps the dock anchored to the bottom from the first frame—including while
/// an unopened historical thread is still fetching its initial snapshot—and
/// dissolves a clean veil once the newly mounted timeline has settled.
public struct ConversationStage<Timeline: View, Failure: View, Dock: View>: View {
    private let state: ConversationStageState
    private let dockHeight: CGFloat
    private let cover: ConversationLoadingCover
    private let timeline: () -> Timeline
    private let failure: () -> Failure
    private let dock: () -> Dock

    public init(
        state: ConversationStageState,
        dockHeight: CGFloat,
        loadingDelay: Duration = .milliseconds(150),
        settleDelay: Duration = .milliseconds(16),
        revealDuration: Double = 0.18,
        @ViewBuilder timeline: @escaping () -> Timeline,
        @ViewBuilder failure: @escaping () -> Failure,
        @ViewBuilder dock: @escaping () -> Dock
    ) {
        self.state = state
        self.dockHeight = dockHeight
        cover = ConversationLoadingCover(state: state, dockHeight: dockHeight, loadingDelay: loadingDelay,
                                         settleDelay: settleDelay, revealDuration: revealDuration, revealed: state != .loading)
        self.timeline = timeline
        self.failure = failure
        self.dock = dock
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            switch state {
            case .failed:
                failure()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, dockHeight)
                    .zIndex(0)
            case .ready:
                timeline()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .zIndex(0)
            case .loading:
                EmptyView()
            }

            cover.zIndex(1)
            dock().zIndex(2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}

/// Only the cover needs page activation and animation preferences. Changing
/// those must not invoke the timeline and dock builders of a retained page.
private struct ConversationLoadingCover: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isThreadPageActive) private var active
    let state: ConversationStageState
    let dockHeight: CGFloat
    let loadingDelay: Duration
    let settleDelay: Duration
    let revealDuration: Double

    @State var revealed: Bool
    @State private var showsLoading = false

    var body: some View {
        // Fill the viewport even before the first snapshot to pin the dock.
        // Animate only the cover, keeping opacity off the embedded text views.
        Color.clear.overlay {
            if state != .failed && !revealed {
                ZStack {
                    VeilTheme.background
                    if active && showsLoading {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.bottom, dockHeight)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(!active || !showsLoading || revealed)
        .task(id: state) {
            await syncPresentation()
        }
    }

    private func syncPresentation() async {
        switch state {
        case .loading:
            revealed = false
            showsLoading = false
            guard loadingDelay > .zero else {
                showsLoading = true
                return
            }
            do { try await Task.sleep(for: loadingDelay) } catch { return }
            guard !Task.isCancelled else { return }
            if reduceMotion || !active {
                showsLoading = true
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    showsLoading = true
                }
            }
        case .ready:
            guard !revealed else {
                if showsLoading { showsLoading = false }
                return
            }
            // Let the newly mounted ScrollView apply its initial anchor behind the veil.
            if settleDelay > .zero {
                do { try await Task.sleep(for: settleDelay) } catch { return }
            } else {
                await Task.yield()
            }
            guard !Task.isCancelled else { return }
            if reduceMotion || !active {
                revealed = true
            } else {
                withAnimation(.easeOut(duration: revealDuration)) {
                    revealed = true
                }
            }
        case .failed:
            revealed = true
            showsLoading = false
        }
    }
}

/// Constrains a single subview's vertical budget to `maxHeight` while reporting
/// its natural fitting height whenever the content is shorter than `maxHeight`
/// (avoiding `.frame(maxHeight:)` expanding to `maxHeight` and centering short
/// content under a larger parent proposal).
public struct CappedHeightLayout: Layout {
    public let maxHeight: CGFloat

    public init(maxHeight: CGFloat) {
        self.maxHeight = max(0, maxHeight)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let limit = max(0, min(proposal.height ?? maxHeight, maxHeight))
        let size = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: limit))
        return CGSize(width: size.width, height: min(size.height, limit))
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}
