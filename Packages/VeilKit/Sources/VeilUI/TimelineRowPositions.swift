import SwiftUI

/// Measure rows in document coordinates. Only the document observes scrolling.
/// The scrubber observes membership changes, never individual pixel offsets.
@MainActor @Observable
public final class TimelineRowPositions {
    private struct Row {
        let top: CGFloat
        let bottom: CGFloat
        let isMessage: Bool
    }

    @ObservationIgnored private var rows: [String: Row] = [:]
    @ObservationIgnored private var viewport: ScrollViewportMetrics?
    @ObservationIgnored private var first: (id: String, top: CGFloat)?
    @ObservationIgnored private var lastAnchor: (id: String, offset: CGFloat)?
    @ObservationIgnored private var stableRange: ClosedRange<CGFloat>?
    @ObservationIgnored private var scheduled = false
    public private(set) var visibleMessageIDs: Set<String> = []

    public init() {}

    public func reset() {
        rows.removeAll()
        viewport = nil
        first = nil
        lastAnchor = nil
        stableRange = nil
        visibleMessageIDs = []
    }

    public var readingAnchor: (id: String, offset: CGFloat)? {
        if stableRange == nil { refresh() }
        if let first, let viewport { return (first.id, first.top - viewport.visibleMinY) }
        // The page can disappear after all its children have unmounted.
        return lastAnchor
    }

    public func visibleOffset(for id: String) -> CGFloat? {
        guard let row = rows[id], let viewport,
              row.bottom > viewport.visibleMinY, row.top < viewport.visibleMaxY else { return nil }
        return row.top - viewport.visibleMinY
    }

    /// Offset from the viewport top for any still-mounted row, including one
    /// nudged just past an edge while lazy rows above it finish measuring.
    public func rowOffset(for id: String) -> CGFloat? {
        guard let row = rows[id], let viewport else { return nil }
        return row.top - viewport.visibleMinY
    }

    #if os(macOS)
    /// Pin a still-mounted row's top to `screenOffset` points below the top of
    /// `clip`, using live AppKit clip coordinates rather than a cached geometry
    /// snapshot. Lazy stacks can revise offscreen row heights (changing total
    /// bottom distance) without moving the pinned row on screen.
    /// Returns false when the row is not currently mounted/measured.
    @discardableResult
    public func pinRow(_ id: String, screenOffset: CGFloat, in clip: NSClipView) -> Bool {
        guard let row = rows[id] else { return false }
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

    func measure(_ id: String, frame: CGRect?, isMessage: Bool) {
        rows[id] = frame.flatMap { $0.isEmpty ? nil : Row(top: $0.minY, bottom: $0.maxY, isMessage: isMessage) }
        if let first, let viewport { lastAnchor = (first.id, first.top - viewport.visibleMinY) }
        stableRange = nil
        // Batch layout changes, including lazy row replacement and prepends.
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async {
            self.scheduled = false
            if self.stableRange == nil { self.refresh() }
        }
    }

    private func refresh() {
        guard let viewport else { return }
        let y = viewport.visibleMinY
        let height = viewport.visibleMaxY - y
        var low = -CGFloat.infinity
        var high = CGFloat.infinity
        var messages = Set<String>()
        first = nil
        // Metrics are quantized to whole points. Until an edge crosses a row
        // boundary the first row and the highlighted prompts stay unchanged.
        for (id, row) in rows {
            let enter = floor(row.top - height) + 1
            let exit = ceil(row.bottom)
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
    }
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
        // LazyVStack may retain the geometry of an offscreen child. Register
        // again on appearance even if it returns at exactly the same position.
        background {
            GeometryReader { geometry in
                let frame = geometry.frame(in: .named(ObjectIdentifier(positions)))
                Color.clear
                    .onAppear { positions.measure(id, frame: frame, isMessage: isMessage) }
                    .onChange(of: frame) { positions.measure(id, frame: frame, isMessage: isMessage) }
                    .onDisappear { positions.measure(id, frame: nil, isMessage: isMessage) }
            }
            .allowsHitTesting(false)
        }
    }
}
