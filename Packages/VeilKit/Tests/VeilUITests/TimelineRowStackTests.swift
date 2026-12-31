import AppKit
import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@MainActor
@Suite struct TimelineRowStackTests {
    init() {
        // Match VeilMacApp before AppKit caches the style for the first scroll view.
        VeilScrollbars.install()
        _ = NSApplication.shared
    }

    private func timeline(finished: Bool, earlierTurns: Int = 0) -> TimelinePresentation {
        let turn = VPTurn.with {
            $0.id = "turn"
            $0.status = finished ? .completed : .running
        }
        func item(_ id: String, _ kind: VPItemKind, in turnID: String = "turn") -> VPItem {
            VPItem.with {
                $0.id = id
                $0.kind = kind
                $0.turnID = turnID
                $0.status = .completed
                $0.text = id
            }
        }
        var turns = [turn.id: turn]
        var items: [VPItem] = []
        for i in 0..<earlierTurns {
            let id = "earlier-\(i)"
            turns[id] = .with { $0.id = id; $0.status = .completed }
            items.append(item(id, .userMessage, in: id))
            items.append(item("\(id)-tool", .command, in: id))
            items.append(item("\(id)-answer", .assistantMessage, in: id))
        }
        items.append(item("prompt", .userMessage))
        for i in 0..<16 {
            items.append(item("progress-\(i)", .assistantMessage))
            items.append(item("tool-\(i)", .command))
        }
        items.append(item("reply", .assistantMessage))
        if finished { items.append(item("trailing", .command)) }
        return TimelinePresentation(items, turns: turns, activeTurnID: finished ? nil : turn.id)
    }

    @Test func resolvedQuestionsStayWithEarlierWork() throws {
        let view = timeline(finished: true)
        let question = VPRuntimeRequest.with {
            $0.id = "q"
            $0.turnID = "turn"
            $0.itemID = "tool-8"
            $0.kind = .question
            $0.status = .resolved
        }
        let fold = try #require(view.turnFoldsByAnchor.values.first { $0.turnID == question.turnID })
        let collapsed = view.questionReceipts([question], expandedTurns: [])
        #expect(collapsed == [fold.anchorRowID: [question]])
        let expanded = view.questionReceipts([question], expandedTurns: [question.turnID])
        let tool = try #require(view.scrollRowID(for: question.itemID))
        #expect(tool != fold.anchorRowID)
        #expect(expanded == [tool: [question]])
        #expect(TimelinePresentation().questionReceipts([question], expandedTurns: []).isEmpty)
    }

    @Test func questionsWithoutToolIDsPrecedeLaterMessages() {
        let items = ["prompt", "progress", "reply", "next"].enumerated().map { index, id in
            VPItem.with {
                $0.id = id
                $0.turnID = index == 3 ? "new" : "old"
                $0.kind = index == 0 || index == 3 ? .userMessage : .assistantMessage
                $0.text = id
                $0.createdAtMs = Int64(index + 1) * 100
            }
        }
        let timeline = TimelinePresentation(items)
        let questions = ["a", "b"].map { id in
            VPRuntimeRequest.with {
                $0.id = id
                $0.kind = .question
                $0.status = .resolved
                $0.turnID = "old"
                $0.createdAtMs = 250
            }
        }
        let receipts = timeline.questionReceipts(questions, expandedTurns: [])
        #expect(receipts == ["progress": questions])
    }

    @Test func foldedResultsIncludeOnlyActivityInTurnOrder() throws {
        let view = timeline(finished: true, earlierTurns: 2)
        let fold = try #require(view.turnFoldsByAnchor.values.first { $0.turnID == "turn" })
        let rows = try #require(view.foldedActivityRows[fold.anchorRowID])
        #expect(rows.allSatisfy { $0.isActivity && fold.hiddenRowIDs.contains($0.id) })
        let commands = rows.flatMap { row -> [String] in
            guard case let .activity(group) = row.unobservedValue else { return [] }
            return group.items.map(\.id)
        }
        #expect(commands == (0..<16).map { "tool-\($0)" } + ["trailing"])
        #expect(timeline(finished: false).foldedActivityRows.isEmpty)
    }

    // A layout can report the right document height while leaving the entire
    // history blank. Check that the first prompt really has a mounted view.
    private struct PromptMarker: NSViewRepresentable {
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            view.identifier = .init("first-prompt")
            return view
        }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    private func conversation(_ timeline: TimelinePresentation, expanded: Bool, replyHeight: CGFloat,
                              positions: TimelineRowPositions = TimelineRowPositions()) -> some View {
        let turns: Set<String> = expanded ? ["turn"] : []
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                TimelineRowStack(timeline, expandedTurns: turns, spacing: 18) { row in
                    if timeline.turnFoldsByAnchor[row.id] != nil {
                        Color.clear.frame(height: 26)
                    }
                    if !timeline.isRowHidden(row.id, expandedTurns: turns) {
                        Color.clear.frame(height: row.id == "reply" ? replyHeight : 34)
                            .background { if row.id == "earlier-0" { PromptMarker() } }
                            .id(row.id)
                            .trackTimelineRow(row.id, in: positions)
                    }
                }
                Color.clear.frame(height: 145).id("bottom")
            }
            .trackTimelineDocument(positions)
        }
    }

    private func findScrollView(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = findScrollView(child) { return scroll }
        }
        return nil
    }

    private func firstPromptVisible(in root: NSView) -> Bool {
        func visible(_ view: NSView) -> Bool {
            if view.identifier?.rawValue == "first-prompt" {
                return view.convert(view.bounds, to: root).intersects(root.bounds)
            }
            return view.subviews.contains { visible($0) }
        }
        return visible(root)
    }

    private func settle(at location: SourceLocation = #_sourceLocation, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ready(), sourceLocation: location)
    }

    @Test func imageHeavyReplyOnlyDecodesNearViewportAndKeepsMeasuredHeights() async throws {
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 320,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(image.representation(using: .png, properties: [:]))
        let files = (0..<30).map { folder.appendingPathComponent("image-\($0).png") }
        for file in files { try png.write(to: file) }

        // Even an eager VStack (a single message or a short thread) should
        // only decode a small neighborhood. Jump over the middle in both directions.
        let view = ScrollView {
            VStack(spacing: 0) {
                ForEach(files, id: \.self) { file in LocalMediaCard(generatedImage: file) }
            }
            .frame(width: 400)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        func loaded(_ index: Int) -> Bool { MediaThumbnail.cachedAspectRatio(files[index]) != nil }
        let height = CGFloat(files.count * 200)
        try await settle { loaded(0) && loaded(3) && document.frame.height == height }
        #expect(!loaded(15) && !loaded(29))
        document.scroll(NSPoint(x: 0, y: document.frame.height))
        try await settle { loaded(29) && loaded(26) }
        #expect(!loaded(15))
        #expect(document.frame.height == height)
        document.scroll(.zero)
        try await settle { scroll.documentVisibleRect.minY == 0 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(document.frame.height == height)
        #expect(files.indices.filter(loaded).count <= 10)
    }

    private func mountScrollView(_ view: some View) throws -> (NSWindow, NSScrollView, NSView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        return (window, scroll, document)
    }

    @Test func thumbnailSurvivesShortReversalsAndReleasesFarAway() async throws {
        var loads = 0
        var loaded = false
        let view = ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: 200)
                    .modifier(TimelineImageTask(load: { loads += 1; loaded = true }, release: { loaded = false }))
                Color.clear.frame(height: 2000)
            }
        }
        let (window, scroll, document) = try mountScrollView(view)
        defer { window.orderOut(nil) }
        try await settle { loaded }
        for y in [900, 0, 900, 0] {
            document.scroll(NSPoint(x: 0, y: y))
            try await settle { scroll.documentVisibleRect.minY == CGFloat(y) }
            try await Task.sleep(for: .milliseconds(30))
            #expect(loaded && loads == 1)
        }
        document.scroll(NSPoint(x: 0, y: 1600))
        try await settle { !loaded }
        document.scroll(.zero)
        try await settle { loaded && loads == 2 }
    }

    @Test func restrictedImageKeepsCompactHeightOnRoundTrips() async throws {
        let context = MarkdownMediaContext(workspaceRoot: "/workspace")
        let url = URL(fileURLWithPath: "/elsewhere/image.png")
        let view = ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: 1200)
                LocalMediaCard(url: url, kind: .image, alt: "Image", context: context)
                Color.clear.frame(height: 1200)
            }
        }
        let (window, scroll, document) = try mountScrollView(view)
        defer { window.orderOut(nil) }
        // Settle to the manual preview controls before the row comes into view.
        try await settle { (2401...2500).contains(document.frame.height) }
        let height = document.frame.height
        for y in [1100, 2000, 1100, 0] {
            document.scroll(NSPoint(x: 0, y: y))
            try await settle { scroll.documentVisibleRect.minY == CGFloat(y) }
            try await Task.sleep(for: .milliseconds(50))
            #expect(document.frame.height == height)
        }
    }

    private func messages(count: Int, withWork: Bool = false) -> TimelinePresentation {
        let items = (0..<count).map { index in
            VPItem.with {
                $0.id = "message-\(index)"
                $0.turnID = "turn-\(index)"
                $0.ordinal = UInt64(index)
                if withWork && index == 10 {
                    $0.kind = .agentSwitch
                    $0.text = String(repeating: "handoff", count: 10_000)
                } else {
                    $0.kind = .userMessage
                    $0.text = "Question"
                }
            }
        }
        guard withWork else { return TimelinePresentation(items) }
        let work = (0..<12).map { index in
            VPItem.with {
                $0.id = "work-\(index)"
                $0.turnID = "work-turn-\(index)"
                $0.kind = .command
                $0.status = .completed
            }
        }
        return TimelinePresentation(work + items)
    }

    @Test func unevenMessagesKeepTheirOffsetsAcrossRoundTrips() async throws {
        let timeline = messages(count: 60, withWork: true)
        let positions = TimelineRowPositions()
        let view = ScrollView {
            VStack(spacing: 0) {
                TimelineRowStack(timeline, expandedTurns: [], spacing: 0) { row in
                    let index = row.messageOrdinal ?? 0
                    Color.clear.frame(height: row.isActivity ? 50 : (index < 30 ? 300 : 40))
                        .trackTimelineRow(row.id, in: positions)
                }
            }
            .trackTimelineDocument(positions)
        }
        .defaultScrollAnchor(.bottom)
        let (window, scroll, document) = try mountScrollView(view)
        defer { window.orderOut(nil) }
        try await settle { positions.visibleOffset(for: "message-59") == 360 }
        // Twelve work rows, thirty tall messages, then thirty short ones.
        #expect(document.frame.height == 10_800)
        for (y, first) in [(9500, "message-29"), (0, "work-0"), (9500, "message-29"),
                           (10400, "message-50"), (9500, "message-29"), (10400, "message-50")] {
            document.scroll(NSPoint(x: 0, y: y))
            try await settle { positions.readingAnchor?.id == first }
            #expect(document.frame.height == 10_800)
            #expect(scroll.documentVisibleRect.minY == CGFloat(y))
        }
    }

    /// AppKit interpolates scrollWheel events on a display link. A sleeping
    /// display emits no frames, so replay the same event deltas against the
    /// mounted clip and send the normal live-scroll notifications there.
    /// On an awake display always exercise native wheel handling.
    private func deliver(_ event: NSEvent, to scroll: NSScrollView) {
        guard CGDisplayIsAsleep(CGMainDisplayID()) != 0 else {
            scroll.scrollWheel(with: event)
            return
        }
        let center = NotificationCenter.default
        if event.phase.isEmpty || event.phase.contains(.began) {
            center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        }
        let clip = scroll.contentView
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : scroll.verticalLineScroll
        let origin = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: -event.scrollingDeltaY * scale)).origin
        if clip.bounds.origin != origin {
            clip.scroll(to: origin)
            scroll.reflectScrolledClipView(clip)
            center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        }
        if event.phase.isEmpty || event.phase.contains(.ended) {
            center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }
    }

    @Test func trackpadHoldsLastMessageStillAtBottomAndCanReverse() async throws {
        let timeline = messages(count: 116)
        let positions = TimelineRowPositions()
        let box = AutoScrollBox()
        let view = ScrollView {
            VStack(spacing: 6) {
                TimelineRowStack(timeline, expandedTurns: [], spacing: 6) { row in
                    // Uneven history forces lazy height estimates to change mid-gesture.
                    let index = Int(row.messageOrdinal ?? 0)
                    Color.clear.frame(height: index < 96 ? CGFloat(50 + index % 3 * 30) : 40)
                        .trackTimelineRow(row.id, in: positions)
                }
                Color.clear.frame(height: 145)
            }
            .veilTimelineScroller(onLiveScroll: { event in
                _ = box.tracker.handleLiveScroll(event, now: ProcessInfo.processInfo.systemUptime)
            })
            .trackTimelineDocument(positions) { metrics in
                _ = box.handleMetrics(metrics, observesScrollPhases: true)
            }
        }
        .defaultScrollAnchor(.bottom)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        try await settle { positions.visibleOffset(for: "message-115") != nil && box.tracker.distanceFromBottom == 0 }
        try await Task.sleep(for: .milliseconds(500))
        let initial = try #require(positions.visibleOffset(for: "message-115"))
        func drag(_ pixels: Int32, phase: CGScrollPhase) throws {
            let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: pixels, wheel2: 0, wheel3: 0))
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            deliver(try #require(NSEvent(cgEvent: cg)), to: scroll)
        }
        for step in 0..<12 {
            try drag(-15, phase: step == 0 ? .began : .changed)
            try await Task.sleep(for: .milliseconds(16))
            #expect(positions.visibleOffset(for: "message-115") == initial)
        }
        // AppKit may coalesce steps or consume part of the first delta when
        // reversing. The message must move monotonically and stay in view.
        var previous = initial
        for _ in 0..<12 {
            try drag(10, phase: .changed)
            try await Task.sleep(for: .milliseconds(16))
            let offset = try #require(positions.visibleOffset(for: "message-115"))
            #expect(offset >= previous && offset <= initial + 120)
            previous = offset
        }
        try drag(0, phase: .ended)
        try await settle { !box.tracker.isUserInteracting }
        #expect(previous > initial + box.tracker.bottomThreshold)
        #expect(!box.isFollowing)
    }

    @Test func mouseWheelCanLeaveBottomAndCrossIntoLazyHistory() async throws {
        let timeline = timeline(finished: false, earlierTurns: 200)
        let positions = TimelineRowPositions()
        let box = AutoScrollBox()
        var upwardSteps = 0
        var downwardSteps = 0
        let view = ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    TimelineRowStack(timeline, expandedTurns: [], spacing: 0) { row in
                        Color.clear.frame(height: 60).trackTimelineRow(row.id, in: positions)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .veilTimelineScroller(onLiveScroll: { event in
                    if event == .movedUp { upwardSteps += 1 }
                    if event == .movedDown { downwardSteps += 1 }
                    if box.tracker.handleLiveScroll(event, now: ProcessInfo.processInfo.systemUptime) != .none {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                })
                .trackTimelineDocument(positions) { metrics in
                    if box.tracker.handleMetrics(metrics, observesScrollPhases: true, now: ProcessInfo.processInfo.systemUptime) != .none {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .defaultScrollAnchor(.bottom)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        // AppKit can cancel a synthetic wheel step while other test windows
        // are being ordered. Start from a settled, mounted bottom row.
        try await settle {
            box.tracker.scrollRange > 20_000 && box.tracker.distanceFromBottom == 0
                && positions.visibleOffset(for: "reply") != nil
                && scroll.contentView.bounds.maxY == scroll.contentView.documentRect.maxY
        }
        try await Task.sleep(for: .milliseconds(750))
        func wheel(_ lines: Int32) throws {
            let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                          wheel1: lines, wheel2: 0, wheel3: 0))
            deliver(try #require(NSEvent(cgEvent: cg)), to: scroll)
        }
        try wheel(1)
        try await settle { upwardSteps > 0 && !box.tracker.isUserInteracting && box.tracker.distanceFromBottom > 0 }
        #expect(box.tracker.distanceFromBottom == scroll.verticalLineScroll)
        #expect(!box.tracker.isFollowing)
        #expect(box.handleContentSignal() == .none)
        for _ in 0..<6 {
            let previous = box.tracker.distanceFromBottom
            try wheel(20)
            try await settle { box.tracker.distanceFromBottom > previous && !box.tracker.isUserInteracting }
        }
        #expect(box.tracker.distanceFromBottom > 31 * 60)
        #expect(box.tracker.shouldShowJumpToBottom)
        #expect(positions.readingAnchor?.id.hasPrefix("earlier-") == true)
        for _ in 0..<6 {
            let previous = box.tracker.distanceFromBottom
            try wheel(-20)
            try await settle { box.tracker.distanceFromBottom < previous && !box.tracker.isUserInteracting }
        }
        #expect(downwardSteps > 0)
        // The first single step is now outside the 24-point follow threshold.
        #expect(box.tracker.distanceFromBottom == scroll.verticalLineScroll)
        #expect(!box.tracker.isFollowing)
        try wheel(-1)
        try await settle { box.tracker.isFollowing && box.tracker.distanceFromBottom <= 1 && !box.tracker.isUserInteracting }
    }

    @Test func documentRowsTrackLongScrollsAndReturnToLazyHistory() async throws {
        let positions = TimelineRowPositions()
        let timeline = messages(count: 200)
        let view = ScrollView {
            VStack(spacing: 0) {
                TimelineRowStack(timeline, expandedTurns: [], spacing: 0) { row in
                    Color.clear.frame(height: 100)
                        .trackTimelineRow(row.id, in: positions, isMessage: true)
                }
            }
            .trackTimelineDocument(positions)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        try await settle { document.frame.height == 20_000 }
        for y in [0, 12, 33, 12550, 19600, 12550, 0] {
            document.scroll(NSPoint(x: 0, y: y))
            let first = y / 100
            let last = (y + 399) / 100
            let expected = Set((first...last).map { "message-\($0)" })
            try await settle {
                positions.visibleMessageIDs == expected && positions.readingAnchor?.id == "message-\(first)"
                    && positions.readingAnchor?.offset == -CGFloat(y % 100)
            }
        }
    }

    @Test func swappingStacksKeepsMeasurementsForTheReplacementRows() async throws {
        let positions = TimelineRowPositions()
        let measurements = TimelineHistoryMeasurements()
        func conversation(_ pairs: Int, reading: Bool = false) -> some View {
            let items = (0..<(pairs * 2)).map { i in
                VPItem.with {
                    $0.id = "m-\(i)"
                    $0.turnID = "turn-\(i / 2)"
                    $0.ordinal = UInt64(i + 1)
                    $0.kind = i.isMultiple(of: 2) ? .userMessage : .assistantMessage
                    $0.text = "Message \(i)"
                }
            }
            let timeline = TimelinePresentation(items)
            return ScrollView {
                VStack(spacing: 0) {
                    TimelineRowStack(timeline, expandedTurns: [], spacing: 0,
                                     measurements: measurements, preserveLayout: reading) { row in
                        Color.clear.frame(height: 100)
                            .trackTimelineRow(row.id, in: positions, isMessage: true)
                    }
                }
                .trackTimelineDocument(positions)
            }
        }
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 520, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: conversation(11))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        try await settle { positions.visibleOffset(for: "m-0") == 0 }
        host.rootView = conversation(12, reading: true)
        host.layoutSubtreeIfNeeded()
        try await settle { measurements.rowCount == 24 && document.frame.height == 2400 }
        #expect(!measurements.lazy)
        #expect(positions.visibleOffset(for: "m-0") == 0)
        for pairs in [12, 11, 13] {
            host.rootView = conversation(pairs)
            host.layoutSubtreeIfNeeded()
            try await settle {
                document.frame.height == CGFloat(200 * pairs)
                    && positions.visibleOffset(for: "m-0") == 0 && positions.visibleOffset(for: "m-3") == 300
            }
            #expect(measurements.lazy == (pairs >= 12))
            document.scroll(NSPoint(x: 0, y: 1))
            try await settle { positions.visibleMessageIDs == ["m-0", "m-1", "m-2", "m-3", "m-4"] }
            document.scroll(.zero)
            try await settle { positions.visibleMessageIDs == ["m-0", "m-1", "m-2", "m-3"] }
        }
    }

    @MainActor @Observable fileprivate final class TallMessageState {
        var proxy: ScrollViewProxy?
        var height: CGFloat = 15_000
    }

    @Test func aRepeatedlyMeasuredTallReplyDoesNotInflateTheRestOfTheHistory() async throws {
        let positions = TimelineRowPositions()
        let measurements = TimelineHistoryMeasurements()
        let items = (0..<60).map { i in
            VPItem.with {
                $0.id = "row-\(i)"
                $0.turnID = "turn-\(i / 2)"
                $0.ordinal = UInt64(i + 1)
                $0.kind = i.isMultiple(of: 2) ? .userMessage : .assistantMessage
                $0.text = i == 9 ? String(repeating: "x\n", count: 150) : "Message \(i)"
            }
        }
        let timeline = TimelinePresentation(items)
        let state = TallMessageState()
        let view = ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    TimelineRowStack(timeline, expandedTurns: [], spacing: 0, measurements: measurements,
                                     bottomID: "bottom") { row in
                        Color.clear.frame(height: row.id == "row-9" ? state.height : 100)
                            .id(row.id).trackTimelineRow(row.id, in: positions)
                    } trailing: {
                        Color.clear.frame(height: 100).id("bottom")
                    }
                }.trackTimelineDocument(positions)
            }.onAppear { state.proxy = proxy }
        }
        let (window, scroll, document) = try mountScrollView(view)
        defer { window.orderOut(nil) }
        try await settle { state.proxy != nil && positions.visibleOffset(for: "row-0") != nil }
        #expect(measurements.isolatedRows == ["row-9"])
        // Scrolling into the reply must not be what supplies its height.
        try await settle { positions.rowOffset(for: "row-9") != nil && abs(document.frame.height - 21_000) < 100 }
        let proxy = try #require(state.proxy)
        for i in 0..<9 {
            state.height = 15_000 + CGFloat(i % 3) * 120
            proxy.scrollTo("row-9", anchor: i.isMultiple(of: 2) ? .center : .bottom)
            try await settle {
                positions.visibleOffset(for: "row-9") != nil &&
                    abs(document.frame.height - (state.height + 6000)) < 100
            }
        }
        proxy.scrollTo("bottom", anchor: .bottom)
        try await settle { positions.visibleOffset(for: "row-59") != nil && scroll.documentVisibleRect.maxY >= document.frame.height - 1 }
        proxy.scrollTo("row-0", anchor: .top)
        try await settle { positions.visibleOffset(for: "row-0") == 0 }
    }

    @Test func screenSizedCodeRetainsHistoryHeightsWithoutMountingEveryReply() {
        let code = (0..<40).map { "let value\($0) = \($0)" }.joined(separator: "\n")
        let measurements = TimelineHistoryMeasurements()
        func layout(large: Bool, reading: Bool) {
            let items = (0..<140).map { index in
                VPItem.with {
                    $0.id = "row-\(index)"
                    $0.turnID = "turn-\(index / 2)"
                    $0.ordinal = UInt64(index + 1)
                    $0.kind = index.isMultiple(of: 2) ? .userMessage : .assistantMessage
                    $0.text = large && $0.kind == .assistantMessage ? code : "Message \(index)"
                }
            }
            _ = TimelineRowStack(TimelinePresentation(items), expandedTurns: [], spacing: 6,
                                 measurements: measurements, preserveLayout: reading) { _ in EmptyView() }
        }

        layout(large: false, reading: false)
        #expect(measurements.lazy)
        #expect(!measurements.usesPagedHistory)
        layout(large: true, reading: false)
        #expect(measurements.usesPagedHistory)
        #expect(measurements.isolatedRows.isEmpty)
        // Replacing an estimate while reading can move the viewport by
        // several screens. Wait until navigation releases the old layout.
        layout(large: false, reading: true)
        #expect(measurements.usesPagedHistory)
        layout(large: false, reading: false)
        #expect(!measurements.usesPagedHistory)
    }

    @Test func crossPageJumpsRetainMeasuredHeightsAndSurviveANewTurn() async throws {
        let positions = TimelineRowPositions()
        let measurements = TimelineHistoryMeasurements()
        let state = TallMessageState()
        func page(_ count: Int, reading: Bool) -> some View {
            let items = (0..<count).map { index in
                VPItem.with {
                    $0.id = "row-\(index)"
                    $0.turnID = "turn-\(index / 2)"
                    $0.ordinal = UInt64(index + 1)
                    $0.kind = index.isMultiple(of: 2) ? .userMessage : .assistantMessage
                    $0.text = index == 9 ? String(repeating: "line\n", count: 150) : "Message \(index)"
                }
            }
            let timeline = TimelinePresentation(items)
            return ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        TimelineRowStack(timeline, expandedTurns: [], spacing: 0, measurements: measurements,
                                         preserveLayout: reading) { row in
                            // One message differs from the estimate on an otherwise ordinary page.
                            let height: CGFloat = row.id == "row-9" ? 9000 : row.id == "row-117" ? 270 : 100
                            Color.clear.frame(height: height)
                                .id(row.id).trackTimelineRow(row.id, in: positions)
                        }
                    }.trackTimelineDocument(positions)
                }.onAppear { state.proxy = proxy }
            }
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: page(200, reading: false))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        try await settle { state.proxy != nil && positions.visibleOffset(for: "row-0") == 0 }
        let proxy = try #require(state.proxy)
        #expect(measurements.usesPagedHistory)
        #expect(positions.rowOffset(for: "row-117") == nil)
        proxy.scrollTo("row-117", anchor: .top)
        try await settle { positions.visibleOffset(for: "row-118") == 270 }
        let measured = document.frame.height
        // A centered find result on the first row must center the row
        // itself, not the entire page containing it.
        proxy.scrollTo("row-0", anchor: .center)
        try await settle { positions.visibleOffset(for: "row-0") == 0 && positions.rowOffset(for: "row-117") == nil }
        #expect(document.frame.height == measured)

        // An append while reading must not regroup the old pages or lose
        // their measurements. Jump across the unloaded page in both directions.
        host.rootView = page(202, reading: true)
        host.layoutSubtreeIfNeeded()
        try await settle { measurements.rowCount == 202 && positions.visibleOffset(for: "row-0") == 0 }
        #expect(document.frame.height == measured + 200)
        for id in ["row-190", "row-117", "row-0", "row-117"] {
            proxy.scrollTo(id, anchor: .top)
            try await settle { positions.visibleOffset(for: id) == 0 }
            #expect(document.frame.height == measured + 200)
        }
    }

    @Test func aDistantReplyRemountsBeforeItEntersTheViewport() async throws {
        let positions = TimelineRowPositions()
        func move(_ y: CGFloat, height: CGFloat = 400) {
            let bounds = CGRect(x: 0, y: y, width: 600, height: height)
            positions.scroll(to: .quantized(contentHeight: 10_000, visibleBounds: bounds))
        }
        let frame = CGRect(x: 0, y: 1500.5, width: 600, height: 120)
        positions.measure("live", frame: frame, isMessage: false, streaming: true)
        move(0)
        try await settle { positions.parkedHeights == ["live": 120] }
        move(700)
        #expect(positions.parkedHeights == ["live": 120])
        move(701)
        #expect(positions.parkedHeights.isEmpty)
        #expect(positions.visibleOffset(for: "live") == nil)
        move(701, height: 300)
        try await settle { positions.parkedHeights == ["live": 120] }
        // A jump can update the viewport before the next measured height.
        move(1520)
        #expect(positions.parkedHeights.isEmpty)
        #expect(positions.readingAnchor?.id == "live")
        // A lazy estimate can briefly move the viewport back before the
        // live text finishes measuring. Keep the newly mounted reply.
        move(0)
        #expect(positions.parkedHeights.isEmpty)
        positions.measure("live", frame: CGRect(x: 0, y: 1500.5, width: 600, height: 8000),
                          isMessage: false, streaming: true)
        move(9000)
        #expect(positions.parkedHeights.isEmpty)
        #expect(positions.readingAnchor?.id == "live")
        move(0)
        try await settle { positions.parkedHeights == ["live": 8000] }
        positions.measure("live", frame: frame, isMessage: false)
        move(0)
        #expect(positions.parkedHeights.isEmpty)
    }

    @Test func finishingOffscreenAtTheSameHeightRetiresThePlaceholder() async throws {
        let positions = TimelineRowPositions()
        func reply(streaming: Bool) throws -> some View {
            let item = VPItem.with {
                $0.id = "reply"
                $0.kind = .assistantMessage
                $0.status = streaming ? .inProgress : .completed
                $0.text = "Done"
            }
            let row = try #require(TimelinePresentation([item]).rows.first)
            return ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 2_000)
                    Color.clear.frame(height: 24).trackTimelineRow(row, in: positions)
                }.trackTimelineDocument(positions)
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = try NSHostingView(rootView: reply(streaming: true))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await settle { positions.parkedHeights == ["reply": 24] }
        host.rootView = try reply(streaming: false)
        host.layoutSubtreeIfNeeded()
        try await settle { positions.parkedHeights.isEmpty && positions.rowOffset(for: "reply") == 2_000 }
    }

    @Test func aSelectionInScrollableCodeHoldsOnlyItsOwnWindow() async throws {
        let first = AutoScrollBox()
        let other = AutoScrollBox()
        func reader(_ box: AutoScrollBox) -> some View {
            ScrollView {
                SelectableMarkdown(code: String(repeating: "code ", count: 90), highlighted: nil, wrap: false)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .veilTimelineScroller(onLiveScroll: { event in
                        _ = box.tracker.handleLiveScroll(event, now: ProcessInfo.processInfo.systemUptime)
                    })
            }
        }
        let (window, scroll, document) = try mountScrollView(reader(first))
        defer { window.orderOut(nil) }
        let (peer, _, _) = try mountScrollView(reader(other))
        defer { peer.orderOut(nil) }
        try await settle { self.findScrollView(document) != nil }
        let inner = try #require(findScrollView(document))
        #expect(inner !== scroll)
        let text = try #require(inner.documentView as? MarkdownTextView)
        try #require(window.makeFirstResponder(text))
        text.setSelectedRange(NSRange(location: 0, length: 4))
        #expect(!first.isFollowing)
        #expect(other.isFollowing)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(first.isFollowing)
        text.setSelectedRange(NSRange(location: 0, length: 4))
        _ = first.requestScrollToBottom(animated: false)
        // TextKit briefly resets the range when syntax highlighting replaces
        // the storage. Restoring it must not cancel the explicit jump.
        text.applyRenderedText(NSAttributedString(string: text.string, attributes: [.foregroundColor: NSColor.systemBlue]))
        #expect(text.selectedRange() == NSRange(location: 0, length: 4))
        text.setSelectedRange(NSRange(location: 0, length: 8))
        #expect(first.isFollowing)
        #expect(other.isFollowing)
    }

    @Test func scrollingAwayKeepsOnlyTheSelectedStreamingReplyMounted() async throws {
        let positions = TimelineRowPositions()
        let item = VPItem.with {
            $0.id = "reply"
            $0.turnID = "turn"
            $0.kind = .assistantMessage
            $0.status = .inProgress
            $0.text = "Keep this selection while reading."
        }
        let timeline = TimelinePresentation([item])
        let row = try #require(timeline.rows.first)
        let view = ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: 2_000)
                SelectableMarkdown(value: AttributedString(item.text), size: 14, weight: .regular, muted: false)
                    .fixedSize(horizontal: false, vertical: true)
                    .trackTimelineRow(row, in: positions)
            }
            .trackTimelineDocument(positions)
        }
        let (window, scroll, document) = try mountScrollView(view)
        defer { window.orderOut(nil) }
        func findText(in node: NSView) -> MarkdownTextView? {
            if let text = node as? MarkdownTextView { return text }
            return node.subviews.lazy.compactMap(findText).first
        }
        try await settle { positions.rowOffset(for: row.id) != nil && findText(in: document) == nil }
        func showReply() { document.scroll(NSPoint(x: 0, y: document.frame.height)) }
        showReply()
        try await settle { findText(in: document) != nil }
        let text = try #require(findText(in: document))
        let selection = NSRange(location: 5, length: 4)
        try #require(window.makeFirstResponder(text))
        text.setSelectedRange(selection)
        document.scroll(.zero)
        try await settle { scroll.contentView.bounds.minY == 0 && positions.visibleOffset(for: row.id) == nil }
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.firstResponder === text)
        #expect(text.window === window)
        showReply()
        try await settle { positions.visibleOffset(for: row.id) != nil }
        #expect(findText(in: document) === text)
        #expect(text.selectedRange() == selection)

        document.scroll(.zero)
        try await settle { positions.visibleOffset(for: row.id) == nil }
        text.setSelectedRange(NSRange(location: 0, length: 0))
        try await settle { findText(in: document) == nil }
    }

    @Test func streamingFromAShortReplyToManyScreensKeepsTheBottomAndReverseScrollReachable() async throws {
        let positions = TimelineRowPositions()
        let measurements = TimelineHistoryMeasurements()
        let items = (0..<80).map { i in
            VPItem.with {
                $0.id = "row-\(i)"
                $0.turnID = "turn-\(i / 2)"
                $0.ordinal = UInt64(i + 1)
                $0.kind = i.isMultiple(of: 2) ? .userMessage : .assistantMessage
                $0.status = i == 79 ? .inProgress : .completed
                $0.text = "Message \(i)"
            }
        }
        let timeline = TimelinePresentation(items)
        var reply = try #require(items.last)
        var mounted = false
        var replyHeight: CGFloat = 0
        let state = TallMessageState()
        let view = ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    TimelineRowStack(timeline, expandedTurns: [], spacing: 0, measurements: measurements,
                                     bottomID: "bottom") { row in
                        if case let .assistant(item) = row.value, item.status == .inProgress {
                            Color.clear.frame(height: CGFloat(item.text.utf8.count))
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { replyHeight = $0 }
                                .onAppear { mounted = true }
                                .onDisappear { mounted = false }
                                .trackTimelineRow(row, in: positions)
                        } else {
                            Color.clear.frame(height: 100).trackTimelineRow(row.id, in: positions)
                        }
                    } trailing: {
                        Color.clear.frame(height: 100).id("bottom")
                    }
                }.trackTimelineDocument(positions)
            }.onAppear { state.proxy = proxy }
        }
        let (window, scroll, document) = try mountScrollView(view)
        defer { window.orderOut(nil) }
        try await settle { state.proxy != nil && positions.visibleOffset(for: "row-0") != nil }
        #expect(measurements.lazy)
        #expect(measurements.isolatedRows == [reply.id])
        let proxy = try #require(state.proxy)
        try await settle { !mounted && positions.rowOffset(for: reply.id) != nil }
        let parkedHeight = document.frame.height
        reply.text = String(repeating: "x", count: 700)
        let offscreen = VPThreadDelta.with { $0.items = [reply] }
        try #require(timeline.patch(offscreen, items: [reply.id: reply]))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(!mounted)
        #expect(positions.rowOffset(for: reply.id) != nil)
        #expect(document.frame.height == parkedHeight)
        proxy.scrollTo("bottom", anchor: .bottom)
        try await settle { positions.visibleOffset(for: reply.id) != nil && abs(document.frame.height - 8_700) <= 1 }
        for height in [1_400, 3_500, 9_000] {
            reply.text = String(repeating: "x", count: height)
            let delta = VPThreadDelta.with { $0.items = [reply] }
            try #require(timeline.patch(delta, items: [reply.id: reply]))
            // SwiftUI can revise the estimated height of the preceding lazy
            // stack as it scrolls away. Measure the reply and its 100 pt footer
            // from the current row origin in the document.
            try await settle {
                guard let top = positions.rowOffset(for: reply.id, in: document.bounds) else { return false }
                return replyHeight == CGFloat(height) && abs(document.bounds.height - top - replyHeight - 100) <= 1
            }
            proxy.scrollTo("bottom", anchor: .bottom)
            let offset = scroll.contentView.bounds.height - CGFloat(height) - 100
            try await settle { positions.visibleOffset(for: reply.id) == offset }
            document.scroll(scroll.documentVisibleRect.offsetBy(dx: 0, dy: -840).origin)
            try await settle { positions.visibleOffset(for: reply.id) == offset + 840 }
        }
        document.scroll(.zero)
        try await settle { positions.visibleOffset(for: "row-0") == 0 }
    }

    @Test(arguments: [false, true])
    func prependingAcrossTallRepliesKeepsTheReadingRowsNativePosition(nearTallReply: Bool) async throws {
        let positions = TimelineRowPositions()
        let measurements = TimelineHistoryMeasurements()
        let tallRows: Set<Int> = nearTallReply ? [73, 77, 83, 93] : [19, 101]
        let tallIDs = Set(tallRows.map { "row-\($0)" })
        let items = (0..<220).map { i in
            VPItem.with {
                $0.id = "row-\(i)"
                $0.turnID = "turn-\(i / 2)"
                $0.ordinal = UInt64(i + 1)
                $0.kind = i.isMultiple(of: 2) ? .userMessage : .assistantMessage
                $0.text = tallRows.contains(i) ? String(repeating: "line\n", count: 160) : "Message \(i)"
            }
        }
        let initial = TimelinePresentation(Array(items.dropFirst(80)))
        let full = TimelinePresentation(items)
        let target = nearTallReply ? "row-80" : "row-83"
        func page(_ timeline: TimelinePresentation) -> some View {
            ScrollView {
                VStack(spacing: 6) {
                    TimelineRowStack(timeline, expandedTurns: [], spacing: 6, measurements: measurements) { row in
                        Color.clear.frame(height: tallIDs.contains(row.id) ? 2700 : (row.isUserMessage ? 69 : 280))
                            .background { if row.id == target { PromptMarker() } }
                            .trackTimelineRow(row.id, in: positions)
                    }
                }
                .padding(.top, nearTallReply ? 20 : 0)
                .trackTimelineDocument(positions)
            }
            .transaction { transaction in
                if #available(macOS 15, *) { transaction.scrollContentOffsetAdjustmentBehavior = .disabled }
            }
        }
        let window = NSWindow(contentRect: CGRect(x: -5000, y: 0, width: 600, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: page(initial))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let clip = scroll.contentView
        func markerTop(_ node: NSView) -> CGFloat? {
            if node.identifier?.rawValue == "first-prompt" {
                return node.convert(node.bounds, to: clip).minY - clip.bounds.minY
            }
            for child in node.subviews {
                if let top = markerTop(child) { return top }
            }
            return nil
        }
        let document = try #require(scroll.documentView)
        try await settle { document.frame.height > 4000 }
        document.scroll(NSPoint(x: 0, y: nearTallReply ? 0 : 620))
        try await settle { positions.visibleOffset(for: target, in: clip.bounds) != nil && markerTop(document) != nil }
        let offset = try #require(markerTop(document))
        try #require(measurements.keepAnchor(target, in: full))
        host.rootView = page(full)
        host.layoutSubtreeIfNeeded()
        try await settle {
            guard positions.pinRow(target, screenOffset: offset, in: clip), let top = markerTop(document) else { return false }
            return clip.bounds.minY > 4000 && abs(top - offset) <= 1
        }
        try await Task.sleep(for: .milliseconds(70))
        positions.pinRow(target, screenOffset: offset, in: clip)
        try await settle { markerTop(document).map { abs($0 - offset) <= 1 } == true }
        #expect(measurements.isolatedRows == tallIDs)
        if nearTallReply {
            // The prompt just before the tall reply must still occupy a full
            // row when the prepend splits the stack at the reading position.
            let prompt = try #require(positions.rowOffset(for: "row-82", in: clip.bounds))
            let reply = try #require(positions.rowOffset(for: "row-83", in: clip.bounds))
            #expect(reply - prompt == 75)
        }
    }

    @Test func onlyGrowingLazyHistoryEstimatesTheInsertedHeight() {
        let measurements = TimelineHistoryMeasurements()
        measurements.recordLayout(rows: 50, lazy: false)
        #expect(measurements.estimatedPrependHeight(after: 10, documentHeight: 5000) == nil)
        measurements.recordLayout(rows: 300, lazy: true)
        #expect(measurements.estimatedPrependHeight(after: 250, documentHeight: 30_000) == 5000)
        #expect(measurements.estimatedPrependHeight(after: 0, documentHeight: 30_000) == nil)
        #expect(measurements.estimatedPrependHeight(after: 300, documentHeight: 30_000) == nil)
        #expect(measurements.estimatedPrependHeight(after: 400, documentHeight: 30_000) == nil)
    }

    @Test func liveResizeUsesTheOriginalReadingRowUntilTheReaderMoves() throws {
        let clip = NSClipView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        clip.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 320, height: 1200))
        clip.scroll(to: CGPoint(x: 0, y: 530))
        let positions = TimelineRowPositions()
        func place(_ y: CGFloat) {
            positions.measure("reading", frame: CGRect(x: 0, y: y, width: 320, height: 100), isMessage: true)
        }
        place(500)
        let anchor = try #require(positions.widthAnchor(in: clip, retaining: nil))
        for step in 1...20 {
            place(500 + CGFloat(step) / 2)
            positions.restoreWidthAnchor(anchor, in: clip)
            #expect(abs((positions.rowOffset(for: "reading", in: clip.bounds) ?? 0) + 30) <= 0.5)
            #expect(positions.widthAnchor(in: clip, retaining: anchor) === anchor)
        }
        // A previous lazy placement can briefly overlap the reading row.
        positions.measure("stale", frame: CGRect(x: 0, y: 420, width: 320, height: 150), isMessage: true)
        #expect(positions.widthAnchor(in: clip, retaining: anchor) === anchor)
        clip.scroll(to: CGPoint(x: 0, y: 575))
        #expect(positions.widthAnchor(in: clip, retaining: anchor) !== anchor)
    }

    @Test func narrowingATallReplyKeepsTheSameCharacterOnScreen() throws {
        final class Document: NSView {
            override var isFlipped: Bool { true }
        }
        let clip = NSClipView(frame: CGRect(x: 0, y: 0, width: 480, height: 200))
        let document = Document(frame: CGRect(x: 0, y: 0, width: 480, height: 6000))
        clip.documentView = document
        let positions = TimelineRowPositions()
        let text = MarkdownTextView()
        let host = SelectableMarkdown.TextHost(text)
        document.addSubview(host)
        let layout = try #require(text.layoutManager)
        let container = try #require(text.textContainer)
        text.string = String(repeating: "调整宽度时保留原来的阅读位置。A long message with wrapped lines. ", count: 100)
        let selected = NSRange(location: 3, length: 6)
        text.setSelectedRange(selected)
        func resize(_ width: CGFloat) {
            host.frame = CGRect(x: 0, y: 50, width: width, height: 5000)
            layout.ensureLayout(for: container)
            positions.measure("reply", frame: host.frame, isMessage: false)
        }
        resize(480)
        clip.scroll(to: CGPoint(x: 0, y: 510))
        let anchor = try #require(positions.widthAnchor(in: clip, retaining: nil))
        let point = CGPoint(x: 0, y: 462 - text.textContainerOrigin.y)
        let character = layout.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        func offset() -> CGFloat {
            let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: character, length: 1), actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            return text.convert(rect, to: clip).minY - clip.bounds.minY
        }
        let before = offset()
        for width: CGFloat in [240, 400, 320, 480] {
            resize(width)
            #expect(abs(offset() - before) > 40)
            positions.restoreWidthAnchor(anchor, in: clip)
            #expect(abs(offset() - before) <= 1)
            #expect(positions.widthAnchor(in: clip, retaining: anchor) === anchor)
            #expect(text.selectedRange() == selected)
        }
    }

    @Test func attachingAtTheBottomCorrectsThePreDockOriginWithoutAnotherScroll() throws {
        let clip = NSClipView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        clip.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 320, height: 1200))
        let positions = TimelineRowPositions()
        positions.measure("earlier", frame: CGRect(x: 0, y: 820, width: 320, height: 90), isMessage: true)
        positions.measure("latest", frame: CGRect(x: 0, y: 1040, width: 320, height: 100), isMessage: true)
        let old = CGRect(x: 0, y: 849, width: 320, height: 180)
        positions.scroll(to: .quantized(contentHeight: 1200, visibleBounds: old))
        #expect(positions.visibleMessageIDs == ["earlier"])
        clip.scroll(to: CGPoint(x: 0, y: 1020))
        let actual = try #require(positions.synchronizeBottom(in: clip))
        #expect(actual.distanceFromBottom == 0)
        #expect(positions.visibleMessageIDs == ["latest"])
        #expect(positions.readingAnchor?.offset == 20)
        #expect(positions.synchronizeBottom(in: clip) == nil)
    }

    @Test func attachingIgnoresAnUnsettledClipAndAReaderAwayFromTheBottom() {
        let clip = NSClipView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        clip.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 320, height: 1200))
        let positions = TimelineRowPositions()
        let old = CGRect(x: 0, y: 849, width: 320, height: 180)
        clip.scroll(to: CGPoint(x: 0, y: 1020))
        positions.scroll(to: .quantized(contentHeight: 1400, visibleBounds: old))
        #expect(positions.synchronizeBottom(in: clip) == nil)
        positions.scroll(to: .quantized(contentHeight: 1200, visibleBounds: old.insetBy(dx: 30, dy: 0)))
        #expect(positions.synchronizeBottom(in: clip) == nil)
        positions.scroll(to: .quantized(contentHeight: 1200, visibleBounds: old))
        clip.scroll(to: CGPoint(x: 0, y: 909))
        #expect(positions.synchronizeBottom(in: clip) == nil)
        #expect(clip.bounds.minY == 909)
    }

    @Test func nativePinUpdatesTheReadingPositionBeforeTheNextLayout() {
        let clip = NSClipView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        clip.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 320, height: 1200))
        clip.scroll(to: .zero)
        let positions = TimelineRowPositions()
        positions.measure("old", frame: CGRect(x: 0, y: 0, width: 320, height: 120), isMessage: true)
        positions.measure("reading", frame: CGRect(x: 0, y: 500, width: 320, height: 240), isMessage: true)
        positions.scroll(to: .quantized(contentHeight: 1200, visibleBounds: clip.bounds))
        #expect(positions.visibleMessageIDs == ["old"])
        #expect(positions.pinRow("reading", screenOffset: -40, in: clip))
        #expect(clip.bounds.minY == 540)
        #expect(positions.visibleMessageIDs == ["reading"])
        #expect(positions.readingAnchor?.id == "reading")
        #expect(positions.rowOffset(for: "reading") == -40)

        // A delayed geometry callback can describe the clip before its last
        // adjustment. A settled pin must also correct the scrubber.
        positions.measure("preceding", frame: CGRect(x: 0, y: 430, width: 320, height: 70), isMessage: true)
        positions.scroll(to: .quantized(contentHeight: 1200, visibleBounds: clip.bounds.offsetBy(dx: 0, dy: -43)))
        #expect(positions.visibleMessageIDs.contains("preceding"))
        #expect(positions.pinRow("reading", screenOffset: -40, in: clip))
        #expect(clip.bounds.minY == 540)
        #expect(positions.visibleMessageIDs == ["reading"])
        #expect(positions.rowOffset(for: "reading") == -40)
    }

    @Test func prependReadsTheLiveClipEvenBeforeGeometryCatchesUp() {
        let positions = TimelineRowPositions()
        for i in 0..<5 {
            positions.measure("r\(i)", frame: CGRect(x: 0, y: 120 * i, width: 320, height: 110), isMessage: true)
        }
        func clip(_ y: CGFloat) -> CGRect { CGRect(x: 0, y: y, width: 320, height: 180) }
        positions.scroll(to: .quantized(contentHeight: 600, visibleBounds: clip(36)))
        #expect(positions.readingAnchor?.id == "r0")
        let ahead = positions.readingAnchor(in: clip(377.5))
        #expect(ahead?.id == "r3")
        #expect(ahead?.offset == -17.5)
        #expect(positions.visibleOffset(for: "r3", in: clip(377.5)) == -17.5)
        #expect(positions.visibleOffset(for: "r0", in: clip(377.5)) == nil)
        #expect(positions.rowOffset(for: "r0", in: clip(377.5)) == -377.5)
        #expect(positions.visibleOffset(for: "r3") == nil)
        #expect(ahead?.alignment.y == -0.25)
        let reversed = positions.readingAnchor(in: clip(230))
        #expect(reversed?.id == "r2")
        #expect(reversed?.offset == 10)
        #expect(positions.readingAnchor(in: .zero) == nil)
        #expect(positions.readingAnchor?.offset == -36)
        #expect(positions.visibleMessageIDs == ["r0", "r1"])
    }

    @Test func prependAlignmentPreservesAPartiallyReadTallMessageAndAvoidsDivisionByZero() throws {
        let positions = TimelineRowPositions()
        let bounds = CGRect(x: 0, y: 700, width: 440, height: 600)
        positions.measure("code", frame: CGRect(x: 0, y: 100, width: 440, height: 1400), isMessage: false)
        let anchor = try #require(positions.readingAnchor(in: bounds))
        #expect(anchor.alignment.y == 0.75)
        #expect(anchor.offset == -600)
        positions.measure("code", frame: CGRect(x: 0, y: 400, width: 440, height: 600), isMessage: false)
        let equal = try #require(positions.readingAnchor(in: bounds))
        #expect(equal.alignment == .top)
        #expect(equal.offset == -300)
    }

    @Test func neighborsUseTheMeasuredMessageSpacingAndStopAtAnActivity() {
        let positions = TimelineRowPositions()
        let kinds: [VPItemKind] = [.assistantMessage, .userMessage, .assistantMessage, .userMessage, .assistantMessage, .command, .userMessage]
        let items = kinds.enumerated().map { index, kind in
            VPItem.with {
                $0.id = "row-\(index)"
                $0.kind = kind
                $0.turnID = "turn-\(index)"
                $0.ordinal = UInt64(index + 1)
                $0.text = "Example"
                $0.status = .completed
            }
        }
        let timeline = TimelinePresentation(items)
        positions.measure("row-0", frame: CGRect(x: 0, y: 100, width: 500, height: 800), isMessage: false)
        positions.measure("row-1", frame: CGRect(x: 0, y: 906, width: 500, height: 60), isMessage: true)
        positions.measure("row-2", frame: CGRect(x: 0, y: 972, width: 500, height: 420), isMessage: false)
        let neighbors = positions.nearbyOffsets(after: "row-0", in: timeline)
        #expect(neighbors.map(\.id) == ["row-1", "row-2", "row-3", "row-4"])
        #expect(neighbors.map(\.offset) == [806, 872, 1292, 1352])
        #expect(positions.nearbyOffsets(after: "row-4", in: timeline).isEmpty)
    }

    @Test func pinReceivesFreshRowGeometryEvenWhenDocumentHeightIsUnchanged() {
        let positions = TimelineRowPositions()
        let clip = CGRect(x: 0, y: 120, width: 240, height: 200)
        positions.scroll(to: .quantized(contentHeight: 2400, visibleBounds: clip))
        var offsets: [CGFloat] = []
        positions.onRowMeasured = { [weak positions] id in
            if let offset = positions?.rowOffset(for: id) { offsets.append(offset) }
        }
        func measure(_ y: CGFloat?) {
            positions.measure("row", frame: y.map { CGRect(x: 0, y: $0, width: 240, height: 80) }, isMessage: true)
        }
        measure(96)
        measure(96)
        measure(1024)
        measure(nil)
        measure(1024)
        positions.onRowMeasured = nil
        measure(1300)
        #expect(offsets == [-24, 904, 904])
    }

    @Test func readingOffsetsSurviveReflowAndPageDisappearance() {
        let positions = TimelineRowPositions()
        func move(_ y: CGFloat, height: CGFloat = 80) {
            positions.scroll(to: .quantized(contentHeight: 2000, visibleBounds: CGRect(x: 0, y: y, width: 400, height: height)))
        }
        positions.measure("question", frame: CGRect(x: 0, y: 0, width: 400, height: 90.5), isMessage: true)
        positions.measure("reply", frame: CGRect(x: 0, y: 99.5, width: 400, height: 1200), isMessage: false)
        move(90)
        #expect(positions.visibleMessageIDs == ["question"])
        move(91)
        #expect(positions.visibleMessageIDs.isEmpty)
        #expect(positions.readingAnchor?.id == "reply")
        for y in 100...900 {
            move(CGFloat(y))
            #expect(positions.readingAnchor?.offset == 99.5 - CGFloat(y))
        }
        positions.measure("reply", frame: CGRect(x: 0, y: 180, width: 400, height: 1200), isMessage: false)
        #expect(positions.visibleOffset(for: "reply") == -720)
        #expect(positions.readingAnchor?.offset == -720)
        positions.measure("reply", frame: nil, isMessage: false)
        #expect(positions.visibleOffset(for: "reply") == nil)
        #expect(positions.readingAnchor?.offset == -720)
        positions.reset()
        #expect(positions.readingAnchor == nil)
    }

    @Test func historyMeasurementsRespectVisibilityStyleAndContentChanges() throws {
        var item = VPItem.with { $0.kind = .assistantMessage; $0.id = "reply"; $0.text = "Short" }
        let timeline = TimelinePresentation([item])
        let row = try #require(timeline.rows.first)
        let cache = TimelineHistoryMeasurements()
        let style = TimelineHistoryMeasurements.Style(fontScale: 1, typeSize: .medium, density: .standard, locale: .current)
        let large = TimelineHistoryMeasurements.Style(fontScale: 2, typeSize: .medium, density: .standard, locale: .current)
        let size = CGSize(width: 600, height: 72)
        cache.record(row, target: row.id, style: style, size: size, visible: true)
        #expect(cache.placeholder(row, target: row.id, style: style) == nil)
        cache.record(row, target: row.id, style: style, size: size, visible: false)
        #expect(cache.placeholder(row, target: row.id, style: style) == size)
        #expect(cache.placeholder(row, target: "fold", style: style) == nil)
        #expect(cache.placeholder(row, target: row.id, style: large) == nil)
        item.text = "Longer reply"
        let changed = TimelinePresentation([item], reusing: timeline)
        #expect(changed.rows.first === row)
        #expect(cache.placeholder(row, target: row.id, style: style) == nil)
    }

    @Test(arguments: [false, true])
    func openingSeveralExchangesMountsOnlyTheViewportAndKeepsBothEndsReachable(imported: Bool) async throws {
        let items = (0..<64).map { i in
            VPItem.with {
                $0.id = "message-\(i)"
                $0.ordinal = UInt64(i + 1)
                $0.kind = i.isMultiple(of: 2) ? .userMessage : .assistantMessage
                $0.text = "Example \(i)"
                $0.status = .completed
                if !imported { $0.turnID = "turn-\(i / 2)" }
            }
        }
        let timeline = TimelinePresentation(items)
        let positions = TimelineRowPositions()
        let cache = TimelineHistoryMeasurements()
        var seen = Set<String>()
        let view = ScrollView {
            VStack(spacing: 6) {
                TimelineRowStack(timeline, expandedTurns: [], spacing: 6, measurements: cache) { row in
                    Color.clear.frame(height: row.isUserMessage ? 64 : 224)
                        .trackTimelineRow(row.id, in: positions)
                        .onAppear { seen.insert(row.id) }
                }
            }
            .trackTimelineDocument(positions)
        }
        let (window, scroll, document) = try mountScrollView(view)
        defer { window.orderOut(nil) }
        try await settle { positions.visibleOffset(for: "message-0") == 0 }
        #expect(seen.count < items.count / 2)
        document.scroll(NSPoint(x: 0, y: document.frame.height))
        try await settle { positions.visibleOffset(for: "message-63") != nil }
        document.scroll(.zero)
        try await settle { positions.visibleOffset(for: "message-0") == 0 && scroll.documentVisibleRect.minY == 0 }
    }

    @Test func repeatedImportSwitchesKeepDocumentHeightAndMountScrollDestinations() async throws {
        let items = (0..<48).map { index in
            VPItem.with {
                $0.id = "row-\(index)"
                $0.kind = .userMessage
                $0.text = "Question"
            }
        }
        let timeline = TimelinePresentation(items)
        let cache = TimelineHistoryMeasurements()
        var appeared = Set<String>()
        func conversation(_ generation: Int) -> some View {
            ScrollView {
                VStack(spacing: 10) {
                    TimelineRowStack(timeline, expandedTurns: [], spacing: 10, measurements: cache) { row in
                        Color.clear.frame(height: 76).onAppear { appeared.insert(row.id) }
                    }
                }
            }
            .id(generation)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: conversation(0))
        window.contentView = host
        window.orderBack(nil)
        let height = CGFloat(items.count * 86 - 10)
        try await settle { appeared.count == items.count && findScrollView(host)?.documentView?.frame.height == height }
        for generation in 1...8 {
            appeared.removeAll()
            host.rootView = conversation(generation)
            host.layoutSubtreeIfNeeded()
            try await settle { appeared.contains("row-0") && findScrollView(host)?.documentView?.frame.height == height }
            #expect(appeared.count < items.count / 2)
        }
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        document.scroll(NSPoint(x: 0, y: height))
        try await settle { appeared.contains("row-47") && scroll.documentVisibleRect.maxY == height }
        #expect(document.frame.height == height)
        window.setContentSize(NSSize(width: 680, height: 500))
        try await settle { appeared.count == items.count }
    }

    @Test func foldingLongHistoryKeepsEndOfTallReplyAboveDock() async throws {
        let positions = TimelineRowPositions()
        func page(finished: Bool, height: CGFloat) -> some View {
            conversation(timeline(finished: finished, earlierTurns: 60), expanded: false,
                         replyHeight: height, positions: positions)
                .defaultScrollAnchor(.bottom)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: page(finished: false, height: 120))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        // The last line sits above the 145-point dock and its 18-point gap.
        let end: CGFloat = 600 - 145 - 18
        try await settle { positions.visibleOffset(for: "reply") == end - 120 }
        host.rootView = page(finished: true, height: 1400)
        try await settle { positions.visibleOffset(for: "reply") == end - 1400 }
    }

    @Test func foldingAtBottomRestoresPreviousTurnsInTheSameViewport() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let live = timeline(finished: false, earlierTurns: 2)
        let host = NSHostingView(rootView: conversation(live, expanded: false, replyHeight: 120))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        try await settle { document.frame.height > 2 * scroll.contentSize.height && firstPromptVisible(in: host) }
        document.scroll(NSPoint(x: 0, y: document.frame.height))
        try await settle { scroll.documentVisibleRect.minY > 0 && !firstPromptVisible(in: host) }

        let finished = timeline(finished: true, earlierTurns: 2)
        window.setContentSize(NSSize(width: 960, height: 900))
        host.rootView = conversation(finished, expanded: false, replyHeight: 64)
        // Three prompts, three folds and replies, the dock, and nine gaps.
        let promptFold: CGFloat = 34 + 26
        let expected: CGFloat = 3 * promptFold + 2 * 34 + 64 + 145 + 9 * 18
        try await settle { document.frame.height == expected && firstPromptVisible(in: host) }
    }

    @Test func foldingWhileReadingAndResizingKeepsBothEndsReachable() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: conversation(timeline(finished: false), expanded: false, replyHeight: 900))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        let readingOffset: CGFloat = 432
        try await settle { document.frame.height > readingOffset + scroll.contentSize.height }
        document.scroll(NSPoint(x: 0, y: readingOffset))
        try await settle { scroll.documentVisibleRect.minY == readingOffset }

        let finished = timeline(finished: true)
        window.setContentSize(NSSize(width: 760, height: 600))
        host.rootView = conversation(finished, expanded: false, replyHeight: 1400)
        // Prompt, fold, full reply, dock clearance, and three row gaps.
        let gaps: CGFloat = 3 * 18
        let expected: CGFloat = 34 + 26 + 1400 + 145 + gaps
        try await settle { document.frame.height == expected }
        document.scroll(NSPoint(x: 0, y: 0))
        try await settle { scroll.documentVisibleRect.minY == 0 }
        document.scroll(NSPoint(x: 0, y: expected))
        try await settle { scroll.documentVisibleRect.maxY == expected }
        host.rootView = conversation(finished, expanded: true, replyHeight: 1400)
        try await settle { document.frame.height > expected }
        host.rootView = conversation(finished, expanded: false, replyHeight: 1400)
        try await settle { document.frame.height == expected }
    }

    @Test func missingWorkspaceImageKeepsCompactHeightInLazyStackAndRecovers() async throws {
        let workspace = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let missingURL = workspace.appendingPathComponent("missing-shot.png")
        let context = MarkdownMediaContext(workspaceRoot: workspace.path)
        var observedCardHeights: [CGFloat] = []

        var proxy: ScrollViewProxy?
        var visible = false
        let view = ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 0) {
                    Color.clear.frame(height: 2200).id("top")
                    LocalMediaCard(url: missingURL, kind: .image, alt: "Missing", context: context)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if height > 0 { observedCardHeights.append(height) }
                        }
                        .onAppear { visible = true }
                        .onDisappear { visible = false }
                        .id("image")
                    Color.clear.frame(height: 2200).id("bottom")
                }
                .frame(width: 480)
            }
            .onAppear { proxy = reader }
        }
        let (window, scroll, document) = try mountScrollView(view)
        defer { window.orderOut(nil) }
        try await settle { proxy != nil }
        // The lazy stack estimates the offscreen card's height. Its center
        // can land outside the viewport, so anchor each visit to its top.
        proxy?.scrollTo("image", anchor: .top)
        try await settle { visible && MediaThumbnail.isKnownUnavailable(missingURL) && (observedCardHeights.last ?? 360) < 80 }
        let compactHeight = try #require(observedCardHeights.last)
        for edge in ["top", "bottom"] {
            proxy?.scrollTo(edge, anchor: edge == "top" ? .top : .bottom)
            try await settle {
                !visible && (edge == "top" ? scroll.documentVisibleRect.minY <= 1
                    : scroll.documentVisibleRect.maxY >= document.frame.height - 1)
            }
            try await Task.sleep(for: .milliseconds(60))
            observedCardHeights.removeAll()
            proxy?.scrollTo("image", anchor: .top)
            try await settle { visible }
            try await Task.sleep(for: .milliseconds(60))
            #expect(observedCardHeights.allSatisfy { $0 == compactHeight })
        }

        // Write a real 640x320 image to disk, scroll > 3 screens away and return; approach recheck recovers it.
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 320,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(rep.representation(using: .png, properties: [:])).write(to: missingURL)
        document.scroll(.zero)
        try await settle { scroll.documentVisibleRect.minY == 0 }
        try await Task.sleep(for: .milliseconds(40))
        proxy?.scrollTo("image", anchor: .top)
        try await settle { visible && !MediaThumbnail.isKnownUnavailable(missingURL) && (observedCardHeights.last ?? 0) > 180 }
    }

    @Test(arguments: [false, true])
    func bottomAnchorInsideLazyTrailingVirtualizesWithStackAndReturnsToBottom(manyTallReplies: Bool) async throws {
        // Exercise both native and paged virtualization with a trailing anchor.
        let tallReplies = manyTallReplies ? Set((1...6).map { "reply-\($0 * 10)" }) : []
        var turns = [String: VPTurn]()
        var items = [VPItem]()
        for i in 0..<140 {
            let turnID = "turn-\(i)"
            turns[turnID] = .with { $0.id = turnID; $0.status = .completed }
            items.append(.with { $0.id = "prompt-\(i)"; $0.kind = .userMessage; $0.status = .completed; $0.turnID = turnID; $0.ordinal = UInt64(i * 2); $0.text = "Question \(i)" })
            items.append(.with {
                $0.id = "reply-\(i)"
                $0.kind = .assistantMessage
                $0.status = .completed
                $0.turnID = turnID
                $0.ordinal = UInt64(i * 2 + 1)
                $0.text = tallReplies.contains($0.id) ? String(repeating: "line\n", count: 120) : "Answer \(i)"
            })
        }
        let timeline = TimelinePresentation(items, turns: turns)
        #expect(timeline.stackRows(expandedTurns: []).count > 256)
        #expect(timeline.historyLayout.usesPages == manyTallReplies)
        #expect(timeline.historyLayout.isolatedRows.isEmpty)
        let positions = TimelineRowPositions()
        final class StateBox { var tailMounted = false; var proxy: ScrollViewProxy? }
        let box = StateBox()

        func view() -> some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        TimelineRowStack(timeline, expandedTurns: [], spacing: 6, bottomID: "bottom", content: { row in
                            Color.clear.frame(height: tallReplies.contains(row.id) ? 6000 : 200)
                                .id(row.id)
                                .trackTimelineRow(row.id, in: positions, isMessage: row.isUserMessage)
                        }, trailing: {
                            Color.clear.frame(height: 140)
                                .id("bottom")
                                .onAppear { box.tailMounted = true }
                                .onDisappear { box.tailMounted = false }
                        })
                    }
                    .frame(width: 480)
                    .trackTimelineDocument(positions)
                }
                .onAppear { box.proxy = proxy }
            }
        }

        let (window, scroll, _) = try mountScrollView(view())
        defer { window.orderOut(nil) }
        try await settle { box.proxy != nil }
        for _ in 0..<20 where !box.tailMounted {
            box.proxy?.scrollTo("bottom", anchor: .bottom)
            try? await Task.sleep(for: .milliseconds(30))
        }
        try await settle { box.tailMounted && positions.readingAnchor != nil }

        // Far above the bottom, the footer should retire like a message,
        // even when many similar tall replies share the same history.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle { !box.tailMounted }
        #expect(box.tailMounted == false)

        // The anchor must still be reachable when its content is absent.
        box.proxy?.scrollTo("bottom", anchor: .bottom)
        try await settle { box.tailMounted && positions.readingAnchor != nil }
    }
}
