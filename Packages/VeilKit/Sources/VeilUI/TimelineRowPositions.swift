import SwiftUI

/// Measure rows in document coordinates. Only the document observes scrolling.
/// The scrubber observes membership changes, never individual pixel offsets.
@MainActor @Observable
public final class TimelineRowPositions {
    private struct Row: Equatable {
        let top: CGFloat
        let bottom: CGFloat
        let isMessage: Bool
        let streaming: Bool
        let owner: Namespace.ID?
    }

    @ObservationIgnored private var rows: [String: Row] = [:]
    @ObservationIgnored private var viewport: ScrollViewportMetrics?
    @ObservationIgnored private var first: (id: String, top: CGFloat)?
    @ObservationIgnored private var lastAnchor: (id: String, offset: CGFloat)?
    @ObservationIgnored private var stableRange: ClosedRange<CGFloat>?
    @ObservationIgnored private var scheduled = false
    /// A prepended page can revise a row's top without changing the document
    /// height again. Correct that row in the same layout pass.
    @ObservationIgnored public var onRowMeasured: ((String) -> Void)?
    public private(set) var visibleMessageIDs: Set<String> = []
    private(set) var parkedHeights: [String: CGFloat] = [:]

    public init() {}

    public func reset() {
        rows.removeAll()
        viewport = nil
        first = nil
        lastAnchor = nil
        stableRange = nil
        visibleMessageIDs = []
        parkedHeights = [:]
    }

    public var readingAnchor: (id: String, offset: CGFloat)? {
        if stableRange == nil { refresh() }
        if let first, let viewport { return (first.id, first.top - viewport.visibleMinY) }
        // The page can disappear after all its children have unmounted.
        return lastAnchor
    }

    /// A page response can arrive between a native wheel step and SwiftUI's
    /// geometry callback. Capture the row at the actual clip, not last frame's.
    public func readingAnchor(in bounds: CGRect) -> (id: String, offset: CGFloat, alignment: UnitPoint)? {
        guard bounds.height > 0 else { return nil }
        var first: (id: String, row: Row)?
        for (id, row) in rows where row.bottom > bounds.minY && row.top < bounds.maxY {
            if row.top < (first?.row.top ?? .infinity) { first = (id, row) }
        }
        guard let (id, row) = first else { return nil }
        let offset = row.top - bounds.minY
        // scrollTo aligns the same fraction of a row and its viewport.
        // For equal heights the native pin supplies the residual offset.
        let span = bounds.height - (row.bottom - row.top)
        let alignment = abs(span) < 1 ? UnitPoint.top : UnitPoint(x: 0.5, y: offset / span)
        return (id, offset, alignment)
    }

    /// A lazy stack can mount a neighbor before it mounts the reading row.
    /// Keep nearby measured distances for that first pass, extrapolating
    /// only across a short run of plain message pairs. The real row always
    /// supplies the final offset.
    public func nearbyOffsets(after id: String, in timeline: TimelinePresentation) -> [(id: String, offset: CGFloat)] {
        guard let anchor = rows[id], let index = timeline.rows.firstIndex(where: { $0.id == id }) else { return [] }
        var offsets: [(String, CGFloat)] = []
        var promptHeight: CGFloat = 0
        var replyHeight: CGFloat = 0
        var distance: CGFloat = 0
        // The reading row and up to four neighboring exchanges.
        for row in timeline.rows.dropFirst(index).prefix(9) {
            switch row.unobservedValue {
            case .user, .assistant: break
            default: return offsets
            }
            if let measured = rows[row.id] {
                distance = measured.top - anchor.top
                if row.isUserMessage { promptHeight = measured.bottom - measured.top }
                else { replyHeight = measured.bottom - measured.top }
            }
            if row.id != id { offsets.append((row.id, distance)) }
            distance += row.isUserMessage ? promptHeight : replyHeight
        }
        return offsets
    }

    public func visibleOffset(for id: String, in bounds: CGRect? = nil) -> CGFloat? {
        guard let row = rows[id], let top = bounds?.minY ?? viewport?.visibleMinY,
              let bottom = bounds?.maxY ?? viewport?.visibleMaxY,
              row.bottom > top, row.top < bottom else { return nil }
        return row.top - top
    }

    /// Offset from the viewport top for any still-mounted row, including one
    /// nudged just past an edge while lazy rows above it finish measuring.
    public func rowOffset(for id: String, in bounds: CGRect? = nil) -> CGFloat? {
        guard let row = rows[id], let top = bounds?.minY ?? viewport?.visibleMinY else { return nil }
        return row.top - top
    }

    #if os(macOS)
    /// Keep the original offset through a live resize. Sampling each rounded
    /// origin again can accumulate half a point of drift per step.
    @MainActor public final class WidthAnchor {
        fileprivate let id: String
        fileprivate var offset: CGFloat
        fileprivate let line: ReadingLine?

        fileprivate init(id: String, offset: CGFloat, line: ReadingLine?) {
            self.id = id
            self.offset = offset
            self.line = line
        }
    }

    public func widthAnchor(in clip: NSClipView, retaining previous: WidthAnchor?) -> WidthAnchor? {
        let bounds = clip.bounds
        if let previous, let y = visibleOffset(for: previous.id, in: bounds),
           abs(y - previous.offset) <= 1 { return previous }
        guard let anchor = readingAnchor(in: bounds), let row = rows[anchor.id] else { return nil }
        let line = row.bottom - row.top > bounds.height ? ReadingLine.capture(in: clip) : nil
        return WidthAnchor(id: anchor.id, offset: anchor.offset, line: line)
    }

    public func restoreWidthAnchor(_ anchor: WidthAnchor, in clip: NSClipView) {
        if let line = anchor.line, let delta = line.displacement(in: clip),
           let top = rowOffset(for: anchor.id, in: clip.bounds) {
            anchor.offset = top - delta
        }
        pinRow(anchor.id, screenOffset: anchor.offset, in: clip)
    }

    /// The dock can grow before AppKit attaches. SwiftUI may replay the
    /// pre-dock origin without another geometry callback at the actual end.
    /// Trust the clip only once both views agree on the document and viewport.
    public func synchronizeBottom(in clip: NSClipView) -> ScrollViewportMetrics? {
        guard let viewport, viewport.distanceFromBottom > 1 else { return nil }
        let actual = ScrollViewportMetrics.quantized(contentHeight: clip.documentRect.height, visibleBounds: clip.bounds)
        guard abs(actual.contentHeight - viewport.contentHeight) <= 1,
              abs(actual.viewportWidth - viewport.viewportWidth) <= 1,
              abs(actual.viewportHeight - viewport.viewportHeight) <= 1,
              abs(actual.visibleMaxY - actual.contentHeight) <= 1 else { return nil }
        scroll(to: actual)
        return actual
    }

    /// Pin a still-mounted row's top to `screenOffset` points below the top of
    /// `clip`, using live AppKit clip coordinates rather than a cached geometry
    /// snapshot. Lazy stacks can revise offscreen row heights (changing total
    /// bottom distance) without moving the pinned row on screen.
    /// Returns false when the row is not currently mounted/measured.
    @discardableResult
    public func pinRow(_ id: String, screenOffset: CGFloat, in clip: NSClipView) -> Bool {
        guard let row = rows[id] else { return false }
        // A delayed geometry callback can describe the previous origin even
        // when the clip has settled. Keep the scrubber in sync in both cases.
        defer { scroll(to: .quantized(contentHeight: clip.documentRect.height, visibleBounds: clip.bounds)) }
        let delta = (row.top - clip.bounds.minY) - screenOffset
        guard abs(delta) > 0.5 else { return true }
        var bounds = clip.bounds
        bounds.origin.y += delta
        let origin = clip.constrainBoundsRect(bounds).origin
        if abs(origin.y - bounds.origin.y) <= 1, abs(origin.y - clip.bounds.minY) > 0.5 {
            clip.scroll(to: origin)
            clip.enclosingScrollView?.reflectScrolledClipView(clip)
        }
        return true
    }
    #endif

    func scroll(to metrics: ScrollViewportMetrics) {
        let sameHeight = viewport.map { $0.visibleMaxY - $0.visibleMinY } == metrics.visibleMaxY - metrics.visibleMinY
        viewport = metrics
        if sameHeight, stableRange?.contains(metrics.visibleMinY) == true { return }
        refresh()
    }

    func measure(_ id: String, frame: CGRect?, isMessage: Bool, streaming: Bool = false, owner: Namespace.ID? = nil) {
        let row = frame.flatMap {
            $0.isEmpty ? nil : Row(top: $0.minY, bottom: $0.maxY, isMessage: isMessage, streaming: streaming, owner: owner)
        }
        // The same message may already be mounted in a replacement stack
        // when its old view disappears. Only retire our own measurement.
        if row == nil, rows[id]?.owner != owner { return }
        guard rows[id] != row else { return }
        rows[id] = row
        if let first, let viewport { lastAnchor = (first.id, first.top - viewport.visibleMinY) }
        stableRange = nil
        if row != nil { onRowMeasured?(id) }
        scheduleRefresh()
    }

    // Batch layout changes, including lazy row replacement and prepends.
    private func scheduleRefresh() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async {
            self.scheduled = false
            if self.stableRange == nil { self.refresh(afterLayout: true) }
        }
    }

    private func refresh(afterLayout: Bool = false) {
        guard let viewport else { return }
        let y = viewport.visibleMinY
        let height = viewport.visibleMaxY - y
        var low = -CGFloat.infinity
        var high = CGFloat.infinity
        var messages = Set<String>()
        var parked: [String: CGFloat] = [:]
        first = nil
        // Metrics are quantized to whole points. Until an edge crosses a row
        // boundary the first row and the highlighted prompts stay unchanged.
        for (id, row) in rows {
            let enter = floor(row.top - height) + 1
            let exit = ceil(row.bottom)
            // Use the same viewport for the anchor and its live text. An
            // independent geometry callback can arrive late during a jump
            // and put the placeholder back over an already visible reply.
            if row.streaming, height > 0 {
                let approach = ceil(row.top - 2 * height)
                if y < approach {
                    high = min(high, approach - 1)
                    parked[id] = row.bottom - row.top
                } else {
                    low = max(low, approach)
                }
            }
            if y < enter {
                high = min(high, enter - 1)
            } else if y >= exit {
                low = max(low, exit)
            } else {
                low = max(low, enter)
                high = min(high, exit - 1)
                if row.isMessage { messages.insert(id) }
                if row.top < (first?.top ?? .infinity) { first = (id, row.top) }
            }
        }
        stableRange = low...high
        if let first { lastAnchor = (first.id, first.top - y) }
        if visibleMessageIDs != messages { visibleMessageIDs = messages }
        guard parkedHeights != parked else { return }
        // A jump can visit an estimated origin several times in one layout.
        // Reveal the text immediately, but wait for the final origin before
        // replacing it. A transient placeholder would report its old height.
        if afterLayout || parked.isEmpty {
            parkedHeights = parked
        } else {
            stableRange = nil
            scheduleRefresh()
        }
    }
}

/// A multi-screen reply can wrap above the viewport even when its own
/// origin stays put. Hold a character in the top line, without selecting
/// it or retaining a detached text view from a recycled row.
@MainActor fileprivate struct ReadingLine {
    weak var host: SelectableMarkdown.TextHost?
    let character: Int
    let offset: CGFloat

    static func capture(in clip: NSClipView) -> ReadingLine? {
        let y = clip.bounds.minY + 2
        func visit(_ view: NSView) -> ReadingLine? {
            if let host = view as? SelectableMarkdown.TextHost {
                let text = host.text
                let frame = text.convert(text.bounds, to: clip)
                guard frame.minY <= y, frame.maxY > y, let manager = text.layoutManager,
                      let container = text.textContainer else { return nil }
                let point = CGPoint(x: 0, y: max(0, y - frame.minY - text.textContainerOrigin.y))
                let character = manager.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
                guard let offset = lineOffset(text, at: character, in: clip) else { return nil }
                return ReadingLine(host: host, character: character, offset: offset)
            }
            for child in view.subviews {
                if let line = visit(child) { return line }
            }
            return nil
        }
        return clip.documentView.flatMap(visit)
    }

    func displacement(in clip: NSClipView) -> CGFloat? {
        guard let host, host.isDescendant(of: clip), host.text.isDescendant(of: host),
              let current = Self.lineOffset(host.text, at: character, in: clip) else { return nil }
        return current - offset
    }

    private static func lineOffset(_ text: MarkdownTextView, at character: Int, in clip: NSClipView) -> CGFloat? {
        guard character < (text.textStorage?.length ?? 0), let manager = text.layoutManager,
              let container = text.textContainer else { return nil }
        let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: character, length: 1), actualCharacterRange: nil)
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        let origin = text.textContainerOrigin
        return text.convert(rect.offsetBy(dx: origin.x, dy: origin.y), to: clip).minY - clip.bounds.minY
    }
}

extension EnvironmentValues {
    @Entry var timelineFindRowID: String?
    @Entry var streamingReply: Namespace.ID?
}

public extension View {
    func trackTimelineDocument(_ positions: TimelineRowPositions,
                               onChange: @escaping (ScrollViewportMetrics) -> Void = { _ in }) -> some View {
        coordinateSpace(name: ObjectIdentifier(positions))
            .onGeometryChange(for: ScrollViewportMetrics?.self) { geometry in
                guard let bounds = geometry.bounds(of: .scrollView) else { return nil }
                return .quantized(contentHeight: geometry.size.height, visibleBounds: bounds)
            } action: { metrics in
                guard let metrics else { return }
                positions.scroll(to: metrics)
                onChange(metrics)
            }
    }

    func trackTimelineRow(_ id: String, in positions: TimelineRowPositions, isMessage: Bool = false) -> some View {
        trackTimelineRow(id, in: positions, isMessage: isMessage, streaming: false)
    }

    private func trackTimelineRow(_ id: String, in positions: TimelineRowPositions, isMessage: Bool, streaming: Bool) -> some View {
        environment(\.timelineFindRowID, id)
            .background { TimelineRowMeasurement(id: id, positions: positions, isMessage: isMessage, streaming: streaming) }
    }

    /// Keep the row's scroll target and measurement even when its live
    /// Markdown is far below the viewport and no longer needs layout.
    func trackTimelineRow(_ row: TimelinePresentation.Row, in positions: TimelineRowPositions) -> some View {
        let streaming = row.isStreamingReply
        return Group {
            // Finishing a reply must not dismantle its selected text view.
            if case .assistant = row.unobservedValue {
                modifier(OffscreenReply(id: row.id, positions: positions, streaming: streaming))
            } else {
                self
            }
        }
        .trackTimelineRow(row.id, in: positions, isMessage: row.isUserMessage, streaming: streaming)
    }
}

private struct OffscreenReply: ViewModifier {
    let id: String
    let positions: TimelineRowPositions
    let streaming: Bool
    @Environment(\.timelineFindQuery) private var query
    @Namespace private var reply
    @State private var selection: ObjectIdentifier?

    func body(content: Content) -> some View {
        // Keep the measurement on a stable parent. A Group distributes its
        // background to the placeholder and the reply, so the outgoing view
        // can unregister the row during a jump back to the live text.
        VStack(alignment: .leading, spacing: 0) {
            if streaming, let parkedHeight = positions.parkedHeights[id], selection == nil, query.isEmpty {
                Color.clear.frame(height: parkedHeight)
            } else {
                content
            }
        }
        .environment(\.streamingReply, streaming ? reply : nil)
        .background {
            if streaming {
                Color.clear
                    .allowsHitTesting(false)
                    // Only the text view that owns the selection can release
                    // it. Other paragraphs may be created as the reply grows.
                    .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { event in
                        guard let text = event.object as? MarkdownTextView, text.streamingReply == reply,
                              !text.isRestoringSelection else { return }
                        let owner = ObjectIdentifier(text)
                        if text.selectedRanges.contains(where: { $0.rangeValue.length > 0 }) {
                            if selection != owner { selection = owner }
                        } else if selection == owner {
                            selection = nil
                        }
                    }
            }
        }
    }
}

private struct TimelineRowMeasurement: View {
    // A reply can finish without changing a single line of text.
    private struct Placement: Equatable {
        let frame: CGRect
        let streaming: Bool
    }

    let id: String
    let positions: TimelineRowPositions
    let isMessage: Bool
    let streaming: Bool
    @Namespace private var owner

    var body: some View {
        // LazyVStack can replay an earlier placement while its estimates
        // settle. The background observes the final layout and also registers
        // a returning row at the same position after it disappeared.
        let owner = self.owner
        let space = ObjectIdentifier(positions)
        GeometryReader { geometry in
            let placement = Placement(frame: geometry.frame(in: .named(space)), streaming: streaming)
            Color.clear
                .onChange(of: placement, initial: true) { _, placement in
                    positions.measure(id, frame: placement.frame, isMessage: isMessage, streaming: placement.streaming, owner: owner)
                }
                .onDisappear { positions.measure(id, frame: nil, isMessage: isMessage, owner: owner) }
        }
        // Observe placement directly. Recomputing a background view can
        // miss the last adjustment to an earlier lazy section's height.
        .onGeometryChange(for: CGRect.self) { geometry in
            geometry.frame(in: .named(space))
        } action: { frame in
            positions.measure(id, frame: frame, isMessage: isMessage, streaming: streaming, owner: owner)
        }
        .allowsHitTesting(false)
    }
}
