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
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: cg)))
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
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: cg)))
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
        // Lazy stacks revise their estimated extent offscreen. Target the row
        // itself and compare its size only while it is actually in view.
        proxy?.scrollTo("image", anchor: .center)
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
            proxy?.scrollTo("image", anchor: .center)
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
        proxy?.scrollTo("image", anchor: .center)
        try await settle { visible && !MediaThumbnail.isKnownUnavailable(missingURL) && (observedCardHeights.last ?? 0) > 180 }
    }

    @Test func bottomAnchorInsideLazyTrailingVirtualizesWithStackAndReturnsToBottom() async throws {
        // Enough rows (>256) that TimelineRowStack uses its LazyVStack branch.
        var turns = [String: VPTurn]()
        var items = [VPItem]()
        for i in 0..<140 {
            let turnID = "turn-\(i)"
            turns[turnID] = .with { $0.id = turnID; $0.status = .completed }
            items.append(.with { $0.id = "prompt-\(i)"; $0.kind = .userMessage; $0.status = .completed; $0.turnID = turnID; $0.ordinal = UInt64(i * 2); $0.text = "Question \(i)" })
            items.append(.with { $0.id = "reply-\(i)"; $0.kind = .assistantMessage; $0.status = .completed; $0.turnID = turnID; $0.ordinal = UInt64(i * 2 + 1); $0.text = "Answer \(i)" })
        }
        let timeline = TimelinePresentation(items, turns: turns)
        #expect(timeline.stackRows(expandedTurns: []).count > 256)
        let positions = TimelineRowPositions()
        final class StateBox { var tailMounted = false; var proxy: ScrollViewProxy? }
        let box = StateBox()

        func view() -> some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        TimelineRowStack(timeline, expandedTurns: [], spacing: 6, content: { row in
                            Color.clear.frame(height: 200)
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

        // The trailing bottom anchor is part of LazyVStack: far above the bottom
        // it virtualizes like any other lazy child instead of staying mounted
        // as a non-lazy sibling outside the stack.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle { !box.tailMounted }
        #expect(box.tailMounted == false)

        // Jumping back to the bottom anchor inside LazyVStack mounts it and
        // materializes nearby rows again.
        box.proxy?.scrollTo("bottom", anchor: .bottom)
        try await settle { box.tailMounted && positions.readingAnchor != nil }
    }
}
