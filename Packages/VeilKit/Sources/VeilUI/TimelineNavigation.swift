import Foundation
import VeilProtocol

/// The visual ticks can be coarser than the individual selectable turns.
public struct TimelineScale: Sendable {
    public let count: Int
    public let height: CGFloat
    public let marks: Int

    public init(count: Int, availableHeight: CGFloat) {
        self.count = max(0, count)
        height = min(CGFloat(max(0, count - 1)) * 10, max(0, availableHeight - 16))
        marks = min(self.count, max(2, Int(height / 5) + 1))
    }

    public func index(at y: CGFloat) -> Int {
        guard height > 0, count > 1 else { return 0 }
        return Int((max(0, min(y, height)) / height * CGFloat(count - 1)).rounded())
    }

    public func mark(for index: Int) -> Int {
        guard count > 1 else { return 0 }
        return Int((CGFloat(max(0, min(index, count - 1))) * CGFloat(marks - 1) / CGFloat(count - 1)).rounded())
    }

    public func y(for mark: Int) -> CGFloat {
        height * CGFloat(mark) / CGFloat(max(1, marks - 1))
    }
}

/// Pure policy for imperceptible upward paging: fetch the next history page well
/// before the reader reaches the top of loaded rows, and pause while a prepend or
/// an initial restore owns the scroll position.
public enum HistoryPrefetch {
    /// Points of history above the viewport top that should stay loaded ahead of the reader.
    public static func threshold(viewportHeight: CGFloat) -> CGFloat {
        max(560, viewportHeight * 1.2)
    }

    public static func shouldLoad(
        metrics: ScrollViewportMetrics,
        hasMoreBefore: Bool,
        isFollowingBottom: Bool,
        isRestoring: Bool,
        isLoading: Bool = false,
        backoffUntil: ContinuousClock.Instant? = nil,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard hasMoreBefore, !isRestoring, !isLoading, metrics.viewportHeight > 0, metrics.contentHeight > 0 else { return false }
        if let backoffUntil, now < backoffUntil { return false }
        // While following the latest reply, the top is also visible on a
        // short page. Use the range so a transient initial offset of zero
        // on a long page doesn't cause a read before the bottom jump.
        if isFollowingBottom { return metrics.scrollRange <= 1 }
        return metrics.visibleMinY < threshold(viewportHeight: metrics.viewportHeight)
    }

    /// Folded tools can fill a whole page without changing the measured
    /// height. Recheck after layout instead of waiting for another scroll.
    @MainActor
    public static func loadWhileNeeded(shouldLoad: () -> Bool, loadPage: () async -> Bool) async {
        var failures = 0
        while !Task.isCancelled, shouldLoad() {
            let loaded = await loadPage()
            guard !Task.isCancelled, shouldLoad() else { return }
            failures = loaded ? 0 : failures + 1
            let delay: Duration = loaded ? .milliseconds(32) : retryDelay(consecutiveFailures: failures)
            do { try await Task.sleep(for: delay) } catch { return }
        }
    }

    /// Exponential retry delay after failed or contended automatic pages (1s … 8s).
    public static func retryDelay(consecutiveFailures: Int) -> Duration {
        let delays: [Double] = [1, 2, 4, 8]
        let index = max(0, min(consecutiveFailures - 1, delays.count - 1))
        return .seconds(delays[index])
    }
}

extension TimelinePresentation {
    public func isHistoryStep(_ rowID: String) -> Bool {
        foldTurnID(for: rowID)?.hasPrefix("history:") == true
    }

    /// A prepend may supply the missing prompt and fold the old first row.
    public func readingRowID(for id: String, expandedTurns: Set<String>) -> String? {
        guard let row = scrollRowID(for: id) else { return nil }
        guard let turn = foldTurnID(for: row), !expandedTurns.contains(turn) else { return row }
        return fold(for: turn)?.id
    }

    /// Resolve on hover so a streamed token never invalidates the whole rail.
    public func answerPreview(after id: String) -> String? {
        guard let index = rowOffset(for: id) else { return nil }
        let tail = rows[(index + 1)...].prefix { !$0.isUserMessage }
        // Observe only the final nonempty reply and any newer empty replies.
        // Updating a tool step should not redraw the preview.
        for row in tail.reversed() where row.messageOrdinal != nil {
            if case let .assistant(item) = row.value, !item.text.isEmpty { return item.text }
        }
        return nil
    }
}

extension TimelinePresentation {
    /// Avoid laying out a large partial exchange before its prompt is loaded.
    /// The next page starts at the retained ordinal, so every earlier
    /// item stays reachable. Never shorten the oldest page or a live turn.
    @discardableResult
    public static func alignHistoryPage(_ page: inout VPThreadPageResponse) -> Bool {
        guard page.hasMoreBefore_p, page.items.allSatisfy({ $0.turnID.isEmpty }) else { return true }
        guard let start = page.items.firstIndex(where: { $0.kind == .userMessage && $0.historyAnswers.isEmpty })
        else { return false }
        if start >= 32 { page.items.removeFirst(start) }
        return true
    }

    // Imported items have no provider turn IDs. Derive presentation-only groups
    // from consecutive prompts, keeping cards and the final reply visible.
    static func foldHistory(_ rows: ArraySlice<Row>, folds: inout [String: TurnFold], hidden: inout [String: String]) {
        var prompt: VPItem?
        var steps = [String]()
        var reply: VPItem?
        func finish() {
            guard let prompt, let reply else { return }
            steps.removeAll { $0 == reply.id }
            guard let anchor = steps.first else { return }
            let id = "history:" + prompt.id
            let elapsed = reply.createdAtMs > prompt.createdAtMs
            folds[anchor] = TurnFold(turnID: id, anchorRowID: anchor, hiddenRowIDs: Set(steps),
                                     startedAtMs: elapsed ? prompt.createdAtMs : 0,
                                     completedAtMs: reply.createdAtMs, interrupted: false)
            for step in steps { hidden[step] = id }
        }
        for row in rows {
            if row.startsHistoryPrompt || !row.turnID.isEmpty {
                finish()
                prompt = nil
                reply = nil
                steps.removeAll(keepingCapacity: true)
                if row.turnID.isEmpty, case let .user(user) = row.unobservedValue { prompt = user }
            } else if prompt != nil {
                switch row.unobservedValue {
                case let .assistant(item) where item.attachments.isEmpty && !item.text.hasPrefix("> [!"):
                    steps.append(item.id)
                    reply = item
                case .activity:
                    steps.append(row.id)
                default: break
                }
            }
        }
        finish()
    }
}

extension TimelinePresentation.Row {
    // A tool question's typed answer stays visible within the ongoing exchange.
    var startsHistoryPrompt: Bool {
        guard case let .user(item) = unobservedValue else { return false }
        return item.turnID.isEmpty && item.historyAnswers.isEmpty
    }
}
