import AppKit
import SwiftUI
import Testing
import VeilTestSupport
@testable import VeilUI

@MainActor @Suite(.serialized)
struct ThreadPageHostTests {
    @Observable final class Model {
        var selection: String? = "A"
        var readingPage: String?
        var height: CGFloat = 1400
        var closed: Set<String> = []
        @ObservationIgnored var scrolls: [String: NSScrollView] = [:]
        @ObservationIgnored var active: Set<String> = []
        @ObservationIgnored var mounted: Set<String> = []
        @ObservationIgnored var metrics: [String: ScrollViewportMetrics] = [:]
    }

    private struct Page: View {
        let id: String
        let model: Model
        @Environment(\.isThreadPageActive) private var active
        @State private var box = AutoScrollBox()
        @State private var positions = TimelineRowPositions()

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        if id == "A" {
                            Color.clear.frame(height: 320)
                            Color.clear.frame(height: model.height - 320).id("earlier")
                        } else {
                            Color.clear.frame(height: 80)
                        }
                        Color.clear.frame(height: 120).id("bottom")
                    }
                    .veilTimelineScroller { model.scrolls[id] = $0 }
                    .trackTimelineDocument(positions) { metrics in
                        model.metrics[id] = metrics
                        if case .scrollToBottom = box.handleMetrics(metrics) {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: model.readingPage) { _, page in
                    if page == id { proxy.scrollTo("earlier", anchor: .top) }
                }
                .contentMargins(.bottom, 100, for: .scrollIndicators)
            }
            .onAppear { model.mounted.insert(id) }
            .onDisappear {
                model.mounted.remove(id)
                model.active.remove(id)
            }
            .onChange(of: active, initial: true) {
                if active { model.active.insert(id) } else { model.active.remove(id) }
            }
        }
    }

    private func readEarlierMessage(_ model: Model) async throws {
        // Use the same proxy as the initial jump to the bottom. A direct clip
        // view scroll can be overwritten by SwiftUI's pending layout pass.
        try await waitUntil("initial bottom position") { model.metrics["A"]?.distanceFromBottom == 0 }
        model.readingPage = "A"
        try await waitUntil("earlier message") {
            model.metrics["A"]?.visibleMinY == 320 && model.scrolls["A"]?.contentView.bounds.minY == 320
        }
    }

    private func window(_ model: Model) -> NSWindow {
        _ = NSApplication.shared
        VeilScrollbars.install()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Pages(model: model))
        window.orderBack(nil)
        return window
    }

    private struct Pages: View {
        let model: Model

        var body: some View {
            ThreadPageHost(selection: model.selection, retain: { !model.closed.contains($0) }) { id in
                HStack(spacing: 0) {
                    Page(id: id, model: model)
                    ScrollView {
                        Color.clear.frame(height: 1200)
                            .veilTimelineScroller { model.scrolls["sidebar-\(id)"] = $0 }
                    }
                    .frame(width: id == "A" ? 220 : 160)
                }
            }
        }
    }

    private final class LayoutCounter<Content: View>: NSHostingView<Content> {
        var passes = 0
        override func layout() {
            passes += 1
            super.layout()
        }
    }

    @Test func parkedWorkingHeadersDoNotContinuouslyScheduleWindowLayout() async throws {
        _ = NSApplication.shared
        func pages(_ selection: String?) -> some View {
            ThreadPageHost(selection: selection, retain: { _ in true }) { _ in
                WorkingHeaderRowView(startedAtMs: 1000)
            }
        }
        let host = LayoutCounter(rootView: pages("A"))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 440, height: 160),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        for id: String? in ["B", "C", "D", nil] {
            try await Task.sleep(for: .milliseconds(40))
            host.rootView = pages(id)
            host.layoutSubtreeIfNeeded()
        }
        // Let the first elapsed-second deadline pass. System events may
        // request a few layouts, but the parked timers must not spin.
        try await Task.sleep(for: .milliseconds(1100))
        host.passes = 0
        try await Task.sleep(for: .milliseconds(400))
        #expect(host.passes < 12)
    }

    @Test func shortPagePreservesLongPageAndBackgroundFollowing() async throws {
        let model = Model()
        let window = window(model)
        defer { window.orderOut(nil) }
        try await waitUntil { model.metrics["A"]?.distanceFromBottom == 0 && model.scrolls["A"] != nil }
        let original = try #require(model.scrolls["A"])
        try await waitUntil { (original.verticalScroller?.knobProportion ?? 0) > 0 }
        model.selection = "B"
        try await waitUntil { model.active == ["B"] && model.metrics["B"]?.scrollRange == 0 }
        #expect(model.scrolls["B"] !== original)
        model.height += 200
        try await waitUntil { model.metrics["A"]?.contentHeight == 1720 && model.metrics["A"]?.distanceFromBottom == 0 }
        model.selection = "A"
        try await waitUntil { model.active == ["A"] }
        #expect(model.scrolls["A"] === original)
        #expect(original.window === window)
        #expect(original.hasVerticalScroller)
        let knob = try #require(original.verticalScroller)
        #expect(!(knob is LiquidGlassScroller))
        #expect(knob.knobProportion > 0 && knob.knobProportion < 1)
        #expect(knob.frame.maxY <= original.bounds.height - 100)
        model.height += 80
        try await waitUntil { model.metrics["A"]?.contentHeight == 1800 && model.metrics["A"]?.distanceFromBottom == 0 }

        // A reader who scrolls up must keep their place through the same switch.
        try await readEarlierMessage(model)
        model.selection = "B"
        try await waitUntil { model.active == ["B"] }
        model.height += 100
        try await waitUntil { model.metrics["A"]?.contentHeight == 1900 }
        model.selection = "A"
        try await waitUntil { model.active == ["A"] }
        #expect(model.metrics["A"]?.visibleMinY == 320)
        #expect(original.contentView.bounds.minY == 320)
    }

    @Test func repeatedSwitchesKeepOnlyTheSelectedScrollViewInteractive() async throws {
        let model = Model()
        let window = window(model)
        defer { window.orderOut(nil) }
        let root = try #require(window.contentView)
        var scrolls: [String: NSScrollView] = [:]
        for id in ["A", "B", "C", "A", "C", "B", "A"] {
            model.selection = id
            try await waitUntil { model.active == [id] && model.scrolls[id] != nil }
            root.layoutSubtreeIfNeeded()
            let scroll = try #require(model.scrolls[id])
            if let original = scrolls[id] { #expect(original === scroll) }
            scrolls[id] = scroll
            let point = scroll.convert(NSPoint(x: 60, y: 80), to: root.superview)
            let hit = try #require(root.hitTest(point))
            #expect(hit === scroll || hit.isDescendant(of: scroll))
        }
    }

    @Test func eachPageKeepsItsOwnSidebar() async throws {
        let model = Model()
        let window = window(model)
        defer { window.orderOut(nil) }
        try await waitUntil { model.scrolls["sidebar-A"]?.bounds.width == 220 }
        let first = try #require(model.scrolls["sidebar-A"])
        first.contentView.scroll(to: NSPoint(x: 0, y: 175))
        first.reflectScrolledClipView(first.contentView)
        model.selection = "B"
        try await waitUntil { model.scrolls["sidebar-B"]?.bounds.width == 160 }
        let second = try #require(model.scrolls["sidebar-B"])
        #expect(first !== second)
        #expect(second.contentView.bounds.minY == 0)
        model.selection = "A"
        try await waitUntil { model.active == ["A"] }
        #expect(model.scrolls["sidebar-A"] === first)
        #expect(first.contentView.bounds.minY == 175)
        #expect(first.bounds.width == 220)
    }

    @Test func retainedPageReflowsOnlyWhenSelectedAgain() async throws {
        let model = Model()
        let window = window(model)
        defer { window.orderOut(nil) }
        try await waitUntil { model.scrolls["A"]?.bounds.width == 400 }
        let first = try #require(model.scrolls["A"])
        model.selection = "B"
        try await waitUntil { model.scrolls["B"]?.bounds.width == 460 }
        window.setContentSize(CGSize(width: 520, height: 500))
        try await waitUntil { model.scrolls["B"]?.bounds.width == 360 }
        #expect(first.bounds.width == 400)
        model.selection = "A"
        try await waitUntil { first.bounds.width == 300 }
        #expect(model.scrolls["A"] === first)
        #expect(model.scrolls["B"]?.bounds.width == 360)
    }

    @Test func leavingThreadsPreservesTheDocumentWithoutAnActivePage() async throws {
        let model = Model()
        model.selection = nil
        let window = window(model)
        defer { window.orderOut(nil) }
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(model.mounted.isEmpty)

        model.selection = "A"
        try await waitUntil { model.scrolls["A"]?.bounds.width == 400 && model.active == ["A"] }
        let original = try #require(model.scrolls["A"])
        try await readEarlierMessage(model)

        // The list and the selection can both disappear in a single update.
        model.selection = nil
        window.setContentSize(CGSize(width: 820, height: 500))
        try await waitUntil { model.active.isEmpty }
        #expect(model.mounted == ["A"])
        #expect(original.bounds.width == 400)
        model.selection = "A"
        try await waitUntil { model.active == ["A"] && original.bounds.width == 600 }
        #expect(model.scrolls["A"] === original)
        #expect(model.metrics["A"]?.visibleMinY == 320)
        #expect(original.contentView.bounds.minY == 320)

        model.selection = nil
        model.closed.insert("A")
        try await waitUntil { model.mounted.isEmpty }
    }

    private struct Sidebar: View {
        let model: Model

        var body: some View {
            HStack(spacing: 0) {
                RetainedPane(width: model.selection == nil ? nil : 220) {
                    ScrollView {
                        Color.clear.frame(height: 1200)
                            .veilTimelineScroller { model.scrolls["list"] = $0 }
                    }
                }
                ScrollView {
                    Color.clear.frame(height: 1200)
                        .veilTimelineScroller { model.scrolls["content"] = $0 }
                }
            }
        }
    }

    @Test func hiddenSidebarTakesNoSpaceAndKeepsItsScrollPosition() async throws {
        let model = Model()
        model.selection = nil
        let window = window(model)
        defer { window.orderOut(nil) }
        window.contentView = NSHostingView(rootView: Sidebar(model: model))
        try await waitUntil { model.scrolls["content"]?.bounds.width == 620 }
        #expect(model.scrolls["list"] == nil)

        model.selection = "A"
        try await waitUntil { model.scrolls["list"]?.bounds.width == 220 }
        let list = try #require(model.scrolls["list"])
        list.contentView.scroll(to: NSPoint(x: 0, y: 175))
        list.reflectScrolledClipView(list.contentView)
        model.selection = nil
        try await waitUntil { model.scrolls["content"]?.bounds.width == 620 }
        #expect(list.bounds.width == 220)
        #expect(list.window === window)

        model.selection = "B"
        try await waitUntil { model.scrolls["content"]?.bounds.width == 400 }
        #expect(model.scrolls["list"] === list)
        #expect(list.contentView.bounds.minY == 175)
    }

    @Test func pressureUnmountsOnlyBackgroundPagesAndKeepsReadingPosition() async throws {
        let model = Model()
        let window = window(model)
        defer { window.orderOut(nil) }
        try await waitUntil { model.active == ["A"] }
        model.selection = "B"
        try await waitUntil { model.active == ["B"] && model.mounted == ["A", "B"] }
        model.selection = "A"
        try await waitUntil { model.active == ["A"] && model.scrolls["A"] != nil }
        let scroll = try #require(model.scrolls["A"])
        try await readEarlierMessage(model)
        await ConversationMemory.releaseCaches()
        try await waitUntil { model.mounted == ["A"] }
        #expect(model.scrolls["A"] === scroll)
        #expect(scroll.contentView.bounds.minY == 320)
        model.selection = nil
        try await waitUntil { model.active.isEmpty }
        await ConversationMemory.releaseCaches()
        try await waitUntil { model.mounted.isEmpty }
    }

    @Test func pressureAndNavigationInTheSameUpdateKeepOnlyTheNewSelection() async throws {
        let model = Model()
        let window = window(model)
        defer { window.orderOut(nil) }
        try await waitUntil { model.active == ["A"] }
        model.selection = "B"
        await ConversationMemory.releaseCaches()
        try await waitUntil { model.active == ["B"] && model.mounted == ["B"] }

        // Pressure on a single visible page must keep it eligible for reuse.
        let scroll = try #require(model.scrolls["B"])
        await ConversationMemory.releaseCaches()
        window.contentView?.layoutSubtreeIfNeeded()
        model.selection = "C"
        try await waitUntil { model.active == ["C"] && model.mounted == ["B", "C"] }
        #expect(model.scrolls["B"] === scroll)

        model.selection = nil
        await ConversationMemory.releaseCaches()
        try await waitUntil { model.mounted.isEmpty }
    }

    @Test func releasesClosedAndLeastRecentlyUsedPages() async throws {
        let model = Model()
        let window = window(model)
        defer { window.orderOut(nil) }
        try await waitUntil { model.active == ["A"] }
        for id in ["B", "C", "D", "A", "E"] {
            model.selection = id
            try await waitUntil { model.active == [id] }
        }
        #expect(model.mounted == ["A", "C", "D", "E"])
        model.closed.insert("D")
        try await waitUntil { model.mounted == ["A", "C", "E"] }
    }
}
