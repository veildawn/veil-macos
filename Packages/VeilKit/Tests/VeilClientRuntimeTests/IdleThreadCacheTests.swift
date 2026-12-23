import Testing
import VeilProtocol
import VeilClientRuntime

struct IdleThreadCacheTests {
    @Test func largeHistoriesDoNotEvictEverySmallerConversation() {
        var budget = IdleThreadCacheBudget(slots: 2, bytes: 4096)
        var model = ThreadModel()
        func keep(_ model: ThreadModel, summary: VPThreadSummary?) -> Bool { budget.keep(model, summary: summary) }
        model.items["item"] = .with { $0.text = String(repeating: "界", count: 1025) }
        #expect(!keep(model, summary: nil))
        model.items["item"] = .with { $0.command.outputSummary = String(repeating: "a", count: 1024) }
        #expect(keep(model, summary: nil))
        model.items["item"] = .with { $0.toolCall.resultSummary = String(repeating: "b", count: 1025) }
        #expect(!keep(model, summary: nil))
        model.items["item"] = .with { $0.text = "short" }
        #expect(keep(model, summary: nil))
        #expect(!keep(ThreadModel(), summary: nil))
    }

    @Test func pressureProtectsPendingWorkAndAllowsResolvedHistoryToLeave() {
        var budget = IdleThreadCacheBudget(slots: 0)
        var model = ThreadModel()
        func keep(_ model: ThreadModel, summary: VPThreadSummary?) -> Bool { budget.keep(model, summary: summary) }
        let idle = VPThreadSummary.with { $0.status = .idle }
        #expect(keep(model, summary: .with { $0.status = .running }))
        #expect(keep(model, summary: .with { $0.status = .idle; $0.pendingRequests = 1 }))
        model.turns["t"] = .with { $0.status = .queued }
        #expect(keep(model, summary: idle))
        model.turns["t"]?.status = .running
        #expect(keep(model, summary: idle))
        model.turns.removeAll()
        model.requests["r"] = .with { $0.status = .open }
        #expect(keep(model, summary: idle))
        model.requests["r"]?.status = .resolved
        #expect(!keep(model, summary: idle))
        model.requests["r"]?.resolution.receipt.delivery = .pending
        #expect(keep(model, summary: idle))
    }
}
