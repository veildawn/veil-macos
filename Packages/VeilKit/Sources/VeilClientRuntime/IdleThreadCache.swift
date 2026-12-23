import VeilProtocol

/// Applied newest first, only to unmounted conversations. Cost approximates
/// retained payloads and per-item metadata, without serializing the timeline.
public struct IdleThreadCacheBudget {
    private var slots: Int
    private var bytes: Int

    public init(slots: Int = 4, bytes: Int = 8 << 20) {
        self.slots = slots
        self.bytes = bytes
    }

    public mutating func keep(_ model: ThreadModel, summary: VPThreadSummary?) -> Bool {
        // A shell update can lead the detail subscription. Preserve either
        // side's pending work until the other side catches up.
        if let summary {
            guard summary.pendingRequests == 0 else { return true }
            switch summary.status {
            case .idle, .failed, .limited, .cannotRun, .interrupted: break
            default: return true
            }
        }
        guard !model.turns.values.contains(where: {
            [.queued, .starting, .running, .waitingRequest].contains($0.status)
        }), !model.requests.values.contains(where: {
            $0.status == .open || ($0.resolution.hasReceipt && $0.resolution.receipt.delivery == .pending)
        }), !model.recentDecisions.contains(where: { $0.delivery == .pending }) else { return true }

        guard slots > 0 else { return false }
        var cost = model.items.count * 1024 + model.turns.count * 512
        guard cost <= bytes else { return false }
        for item in model.items.values {
            cost += item.text.utf8.count
            if item.hasCommand { cost += item.command.outputSummary.utf8.count + item.command.command.utf8.count }
            if item.hasToolCall { cost += item.toolCall.argumentsSummary.utf8.count + item.toolCall.resultSummary.utf8.count }
            guard cost <= bytes else { return false }
        }
        bytes -= cost
        slots -= 1
        return true
    }
}
