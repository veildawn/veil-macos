import AppKit
import Foundation
import SwiftUI
import Testing
import VeilTestSupport
@testable import VeilUI

@Suite struct WorkspaceColumnsTests {
    @Test func progressNeverSqueezesTheComposerBelowItsReadingWidth() {
        for width in stride(from: 350, through: 1540, by: 7) {
            for height in [520, 760, 1050] {
                let size = CGSize(width: width, height: height)
                let panel = ConversationPanelKind.orchestration.layout(in: size)
                #expect(panel.width >= 290 && panel.width <= size.width)
                if panel.stacked {
                    #expect(panel.width == size.width)
                    #expect(size.height - panel.height >= 350)
                } else {
                    #expect(size.width - panel.width >= 328 && panel.width <= 382)
                    #expect(panel.height == size.height)
                }
            }
        }
    }

    @Test func defaultWindowHonorsPreferredWidths() {
        let layout = WorkspaceColumns(width: 1320, sidebar: 264, inspector: .expanded(preferredWidth: 560))
        #expect(layout.sidebarWidth == 264)
        #expect(layout.inspectorWidth == 560)
        #expect(layout.conversationWidth == 444)

        let hidden = WorkspaceColumns(width: 1320, sidebar: 264, inspector: .hidden)
        #expect(hidden.inspectorWidth == 0)
        #expect(hidden.conversationWidth == 1004)
        #expect(hidden.conversationInset == 32)
    }

    @Test func fullHeightPanesFitAtMinimumWindowWidth() {
        let layout = WorkspaceColumns(width: 960, sidebar: 380, inspector: .expanded(preferredWidth: 1400))
        #expect(layout.sidebarWidth == 200)
        #expect(layout.inspectorWidth == 380)
        #expect(layout.conversationWidth == 328)
        #expect(layout.conversationInset == 16)
        #expect(layout.inspectorRange == 380...380)
        #expect(layout.sidebarRange == 200...200)
    }

    @Test func splitReservesBothThreadsAndDividerBeforeSizingTheList() {
        for width in stride(from: CGFloat(960), through: 1320, by: 1) {
            let layout = WorkspaceColumns(width: width, sidebar: 380, inspector: .hidden, split: true)
            let required = 2 * WorkspaceColumns.splitPaneMinimum + 1
            #expect(layout.conversationWidth >= required)
            #expect(layout.sidebarWidth >= VeilTheme.Metrics.sidebarMinWidth)
            #expect(layout.sidebarRange.upperBound == min(380, width - VeilTheme.Metrics.railWidth - required))
            #expect(layout.conversationWidth + layout.sidebarWidth + VeilTheme.Metrics.railWidth == width)
        }
        let hidden = WorkspaceColumns(width: 908, sidebar: nil, inspector: .hidden, split: true)
        #expect(hidden.conversationWidth == 908)
    }

    @MainActor
    @Test func findBarFitsNarrowReadingColumnWithLongQueryAndMatchCount() {
        let bar = TimelineFindBar(
            query: .constant(String(repeating: "检查会话内容", count: 10)),
            matchCount: 12999, currentIndex: 12345, hasEarlier: true,
            onPrevious: {}, onNext: {}, onClose: {}
        )
        let renderer = ImageRenderer(content: bar)
        renderer.proposedSize = ProposedViewSize(width: 296, height: nil)
        let size = renderer.nsImage?.size
        #expect(size?.width == 296)
        #expect((size?.height ?? 0) > 0)
    }

    @Test func hiddenPanesReturnTheirSpaceToTheEditor() {
        let layout = WorkspaceColumns(width: 960, sidebar: nil, inspector: .expanded(preferredWidth: 1400))
        #expect(layout.inspectorWidth == 528)
        #expect(layout.conversationWidth == 432)
        let editor = WorkspaceColumns(width: 960, sidebar: nil, inspector: .hidden)
        #expect(editor.conversationWidth == 960)
    }

    @MainActor
    @Test func overviewMovesTheReadingColumnAndKeepsNarrowSplitsClear() {
        final class Frames {
            var conversation = CGRect.zero
            var overview = CGRect.zero
        }
        let frames = Frames()
        func root(open: Bool, progress: CGFloat? = nil) -> some View {
            var workspace = ConversationWithOverview(showsOverview: open) { size in
                Color.clear
                    .frame(maxWidth: VeilTheme.Metrics.conversationMaxWidth)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("workspace")) } action: { frames.conversation = $0 }
                    .padding(.horizontal, WorkspaceColumns.conversationInset(for: size.width))
            } overview: {
                Color.clear
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("workspace")) } action: { frames.overview = $0 }
            }
            if let progress { workspace.animatableData = progress }
            return workspace.coordinateSpace(name: "workspace")
        }

        let host = NSHostingView(rootView: root(open: false))
        func layout(width: CGFloat, height: CGFloat = 720, open: Bool, progress: CGFloat? = nil) {
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.rootView = root(open: open, progress: progress)
            host.layoutSubtreeIfNeeded()
        }

        layout(width: 1168, open: false)
        let original = frames.conversation
        #expect(original.width == VeilTheme.Metrics.conversationMaxWidth)
        #expect(original.midX == 584)
        layout(width: 1168, open: true, progress: 0.5)
        #expect(frames.conversation.midX == original.midX - VeilTheme.Metrics.panelWidth / 4)
        #expect(frames.conversation.maxX < frames.overview.minX)
        layout(width: 1168, open: true)
        #expect(frames.overview.maxX == 1168)
        #expect(frames.overview.width == VeilTheme.Metrics.panelWidth)
        #expect(frames.conversation == original.offsetBy(dx: -frames.overview.width / 2, dy: 0))
        #expect(frames.conversation.maxX < frames.overview.minX)
        layout(width: 1168, open: false)
        #expect(frames.conversation == original)

        layout(width: 528, open: true)
        #expect(frames.conversation.width >= 296)
        #expect(frames.conversation.maxX < frames.overview.minX)
        layout(width: 527, height: 564, open: true)
        #expect(frames.overview.maxY <= frames.conversation.minY)
        #expect(frames.conversation.height >= 450)
        #expect(frames.conversation.maxY == 564)

        for step in 0...8 {
            let progress = CGFloat(step) / 8
            layout(width: 360, open: true, progress: progress)
            #expect(frames.conversation.minY == 240 * progress)
            #expect(frames.conversation.maxY == 720)
        }
        layout(width: 360, open: true)
        #expect(frames.conversation.width == 328)
        #expect(frames.overview.height > 0)
        #expect(frames.overview.maxY <= frames.conversation.minY)
        #expect(frames.conversation.maxY == 720)
    }

    @Test func resizingPreservesTheReadingColumnAndClampsBothDragRanges() {
        for width in stride(from: CGFloat(960), through: 2400, by: 16) {
            let layout = WorkspaceColumns(width: width, sidebar: 500, inspector: .expanded(preferredWidth: 2000))
            #expect(layout.sidebarRange.contains(layout.sidebarWidth))
            #expect(layout.inspectorRange.contains(layout.inspectorWidth))
            #expect(layout.sidebarWidth <= VeilTheme.Metrics.sidebarMaxWidth)
            #expect(layout.inspectorWidth <= 1400)
            #expect(layout.conversationWidth >= min(width - (VeilTheme.Metrics.sidebarMinWidth + VeilTheme.Metrics.railWidth) - 380, 432))
            #expect(layout.conversationWidth + layout.inspectorWidth + layout.sidebarWidth + VeilTheme.Metrics.railWidth == width)
        }
    }

    @MainActor
    @Test(arguments: [CGFloat(900), CGFloat(1600)])
    func cappedHeightLayoutShrinksToIntrinsicContentAndCapsOverflow(width: CGFloat) {
        final class Box {
            var panelHeight: CGFloat = 0
            var firstItemMinY: CGFloat = 0
        }

        func measureDocked(stepCount: Int) -> (height: CGFloat, firstItemMinY: CGFloat) {
            let box = Box()
            let steps = VStack(alignment: .leading, spacing: 7) {
                ForEach(0..<stepCount, id: \.self) { idx in
                    Text(verbatim: "Step \(idx + 1)")
                        .font(.system(size: 12.5))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.frame(in: .named("panel")).minY
                        } action: { minY in
                            if idx == 0 { box.firstItemMinY = minY }
                        }
                }
            }

            let root = GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    Color.clear
                    VStack(spacing: 0) {
                        CappedHeightLayout(maxHeight: 320) {
                            VStack(alignment: .leading, spacing: 8) {
                                Capsule().frame(height: 2.5)
                                ViewThatFits(in: .vertical) {
                                    steps
                                    Color.clear.frame(minHeight: 0, maxHeight: .infinity)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 2)
                            .padding(.bottom, 10)
                        }
                        .coordinateSpace(name: "panel")
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { box.panelHeight = $0 }

                        Color.clear.frame(height: 100)
                    }
                    .frame(width: min(760, geo.size.width))
                }
            }

            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: width, height: 700)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            host.layoutSubtreeIfNeeded()
            return (box.panelHeight, box.firstItemMinY)
        }

        let shortPlan = measureDocked(stepCount: 4)
        #expect(shortPlan.height > 60 && shortPlan.height < 160)
        // First step sits right under top padding (2) + progress bar (2.5) + spacing (8) = 12.5, not centered at ~100+
        #expect(shortPlan.firstItemMinY < 20)

        let longPlan = measureDocked(stepCount: 30)
        #expect(abs(longPlan.height - 320) <= 1)
    }

    @Test func fullWidthInspectorHidesConversationAndFillsRemainingSpace() {
        let withSidebar = WorkspaceColumns(width: 1320, sidebar: 264, inspector: .fullWidth)
        #expect(withSidebar.hidesConversation == true)
        #expect(withSidebar.conversationWidth == 0)
        #expect(withSidebar.sidebarWidth == 264)
        #expect(withSidebar.inspectorWidth == 1004)
        #expect(withSidebar.inspectorRange == 1004...1004)

        let withoutSidebar = WorkspaceColumns(width: 1320, sidebar: nil, inspector: .fullWidth)
        #expect(withoutSidebar.hidesConversation == true)
        #expect(withoutSidebar.conversationWidth == 0)
        #expect(withoutSidebar.sidebarWidth == 0)
        #expect(withoutSidebar.inspectorWidth == 1320)
        #expect(withoutSidebar.inspectorRange == 1320...1320)

        let minWindow = WorkspaceColumns(width: 960, sidebar: 264, inspector: .fullWidth)
        #expect(minWindow.hidesConversation == true)
        #expect(minWindow.sidebarWidth == 264)
        #expect(minWindow.inspectorWidth == 644)
        #expect(minWindow.conversationWidth == 0)

        for width in stride(from: CGFloat(960), through: 2400, by: 16) {
            let layout = WorkspaceColumns(width: width, sidebar: 264, inspector: .fullWidth)
            #expect(layout.hidesConversation == true)
            #expect(layout.conversationWidth == 0)
            #expect(layout.inspectorWidth + layout.sidebarWidth + VeilTheme.Metrics.railWidth == width)
        }
    }

    @MainActor
    @Observable final class StageModel {
        var state: ConversationStageState
        var active = true
        var showsOverview = false
        var dockFrame: CGRect = .zero
        var timelineMounted = false
        var failureMounted = false

        init(state: ConversationStageState) {
            self.state = state
        }
    }

    private struct StageHarness: View {
        let model: StageModel
        let loadingDelay: Duration
        let settleDelay: Duration
        let revealDuration: Double
        let dockHeight: CGFloat = 134

        var body: some View {
            ConversationWithOverview(showsOverview: model.showsOverview) { _ in
                ConversationStage(
                    state: model.state,
                    dockHeight: dockHeight,
                    loadingDelay: loadingDelay,
                    settleDelay: settleDelay,
                    revealDuration: revealDuration
                ) {
                    AnyView(
                        ScrollView {
                            VStack(spacing: 12) {
                                ForEach(0..<12, id: \.self) { index in
                                    Text(verbatim: "Message \(index)")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(12)
                                        .background(Color.blue.opacity(0.15))
                                }
                            }
                            .padding(.horizontal, 24)
                            .padding(.bottom, dockHeight + 8)
                        }
                        .onAppear { model.timelineMounted = true }
                        .onDisappear { model.timelineMounted = false }
                    )
                } failure: {
                    AnyView(
                        Text(verbatim: "Unavailable")
                            .onAppear { model.failureMounted = true }
                            .onDisappear { model.failureMounted = false }
                    )
                } dock: {
                    AnyView(
                        RoundedRectangle(cornerRadius: 14)
                            .fill(Color.gray.opacity(0.2))
                            .frame(maxWidth: 760)
                            .frame(height: dockHeight - 20)
                            .padding(.bottom, 20)
                            .frame(maxWidth: .infinity)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("stage")) } action: {
                                model.dockFrame = $0
                            }
                    )
                }
            } overview: {
                Color.clear
            }
            .environment(\.isThreadPageActive, model.active)
            .coordinateSpace(name: "stage")
        }
    }

    @MainActor
    private func hasSpinner(in view: NSView) -> Bool {
        if view is NSProgressIndicator { return true }
        return view.subviews.contains { hasSpinner(in: $0) }
    }

    @MainActor
    @Test func conversationStagePinsDockToBottomAcrossLoadingReadyAndFailed() async throws {
        _ = NSApplication.shared
        let model = StageModel(state: .loading)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: StageHarness(
            model: model,
            loadingDelay: .milliseconds(60),
            settleDelay: .milliseconds(16),
            revealDuration: 0.05
        ))
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let root = try #require(window.contentView)
        // Frame 0 (unopened thread loading): dock must start anchored at the bottom, never centered.
        try await waitUntil { model.dockFrame.height > 0 }
        let initialDock = model.dockFrame
        #expect(abs(initialDock.maxY - 720) <= 1)
        #expect(abs(initialDock.minY - (720 - 134)) <= 1)
        #expect(!model.timelineMounted)
        #expect(!hasSpinner(in: root))

        // After loadingDelay, delayed progress indicator appears while dock stays pinned.
        try await waitUntil { hasSpinner(in: root) }
        #expect(model.dockFrame == initialDock)

        // Snapshot arrives: timeline mounts and dock stays completely stationary.
        model.state = .ready
        try await waitUntil { model.timelineMounted }
        #expect(model.dockFrame == initialDock)

        // After settle + reveal, the loading indicator unmounts cleanly and dock has not moved.
        try await waitUntil { !hasSpinner(in: root) }
        #expect(model.dockFrame == initialDock)

        // Failure state keeps dock pinned to the exact same bottom position.
        model.state = .failed
        try await waitUntil { model.failureMounted }
        #expect(model.dockFrame == initialDock)
    }

    @MainActor
    @Test func conversationStageSkipsLoadingSpinnerOnFastLoad() async throws {
        _ = NSApplication.shared
        let model = StageModel(state: .loading)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: StageHarness(
            model: model,
            loadingDelay: .milliseconds(300),
            settleDelay: .milliseconds(16),
            revealDuration: 0.05
        ))
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let root = try #require(window.contentView)
        try await waitUntil { model.dockFrame.height > 0 }
        let initialDock = model.dockFrame
        #expect(!hasSpinner(in: root))

        // Fast local snapshot arrives well before loadingDelay.
        model.state = .ready
        try await waitUntil { model.timelineMounted }
        #expect(!hasSpinner(in: root))
        #expect(model.dockFrame == initialDock)
    }

    private struct ReadyPage: View {
        let onBuild: () -> Void

        var body: some View {
            ConversationStage(state: .ready, dockHeight: 48, timeline: content,
                              failure: { EmptyView() }, dock: content)
        }

        private func content() -> some View {
            onBuild()
            return Color.clear.frame(height: 48)
        }
    }

    @MainActor
    @Test func activatingAReadyPageDoesNotRebuildItsTimelineAndDock() throws {
        _ = NSApplication.shared
        var builds = 0
        let page = ReadyPage { builds += 1 }
        let host = NSHostingView(rootView: page.environment(\.isThreadPageActive, true))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 720, height: 550),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let initial = builds
        try #require(initial >= 2)
        for active in [false, true, false, true] {
            host.rootView = page.environment(\.isThreadPageActive, active)
            host.layoutSubtreeIfNeeded()
        }
        #expect(builds == initial)
    }

    @MainActor
    @Test func conversationStageRevealsAlreadyReadyThreadImmediately() async throws {
        _ = NSApplication.shared
        let model = StageModel(state: .ready)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: StageHarness(
            model: model,
            loadingDelay: .milliseconds(150),
            settleDelay: .milliseconds(16),
            revealDuration: 0.18
        ))
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let root = try #require(window.contentView)
        try await waitUntil { model.timelineMounted && model.dockFrame.height > 0 }
        #expect(abs(model.dockFrame.maxY - 720) <= 1)
        #expect(!hasSpinner(in: root))
    }
}
