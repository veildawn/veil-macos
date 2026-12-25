import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("Account selection after quota exhaustion")
struct SwitchPolicyTests {
    let second = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bf")
    let third = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bg")

    func add(_ id: InstanceID, to h: inout Harness, used: [Double] = []) {
        var record = h.state.instances[h.codex]!
        record.id = id
        record.checkedAt = h.clock
        record.account = AccountInfo(kind: "chatgpt", usage: used.map { .init(usedPercent: $0) })
        h.state.instances[id] = record
    }

    @Test func bestAccountContinuesOnceAndCannotCycle() throws {
        var h = Harness()
        add(second, to: &h, used: [5, 97])
        add(third, to: &h, used: [35, 28])
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        let turn = try #require(initial)
        try h.agent(id, turn, .turnCompleted(.quotaExhausted(resetAt: h.clock.addingTimeInterval(900))))
        #expect(h.thread(id).selection == ModelSelection(instance: third, model: "gpt-5"))
        guard case let .startTurn(launch) = h.takeOutbox().last else { Issue.record("expected continuation"); return }
        #expect(launch.instanceID == third)
        #expect(launch.input.count == 1)
        #expect(launch.input.first?.text.hasPrefix("Continue the interrupted task") == true)
        #expect(launch.handoff != nil)
        #expect(h.thread(id).limitResetAt == nil)
        #expect(h.turn(turn).selection.instance == h.codex)
        #expect(h.state.items.values.contains { $0.notice?.code == "quota.switched" })
        let next = try #require(h.thread(id).activeTurnID)
        #expect(h.turn(next).selection.instance == third)
        try h.agent(id, next, .turnCompleted(.quotaExhausted(resetAt: nil)))
        #expect(h.thread(id).selection.instance == second)
        let last = try #require(h.thread(id).activeTurnID)
        h.clock = h.clock.addingTimeInterval(1800)
        try h.agent(id, last, .turnCompleted(.quotaExhausted(resetAt: nil)))
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.state.items.values.filter { $0.notice?.code == "quota.continue" }.count == 2)
        #expect(h.state.items.values.contains { $0.notice?.code == "quota.exhausted" })
    }

    @Test func disabledLeavesOriginalLimitBehavior() throws {
        var h = Harness()
        add(second, to: &h)
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        try h.run(.updateHostSettings(globalConcurrency: nil, perProjectConcurrency: nil, replyLanguage: nil, autoSwitchAccount: false))
        try h.agent(id, #require(initial), .turnCompleted(.quotaExhausted(resetAt: nil)))
        #expect(h.thread(id).selection.instance == h.codex)
        #expect(h.thread(id).status == .limited)
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.state.items.values.allSatisfy { $0.notice?.code.hasPrefix("quota.") != true })
        #expect(h.state.accountCooldowns.isEmpty)
    }

    @Test(arguments: [true, false]) func explicitStopWinsOverLateQuotaRefusal(beforeStart: Bool) throws {
        var h = Harness()
        add(second, to: &h)
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        let turn = try #require(initial)
        if beforeStart { try h.run(.interruptTurn(threadID: id)) }
        try h.agent(id, turn, .turnStarted(nativeTurnID: "first"))
        if !beforeStart { try h.run(.interruptTurn(threadID: id)) }
        try h.agent(id, turn, .turnCompleted(.quotaExhausted(resetAt: nil)))
        #expect(h.thread(id).selection.instance == h.codex)
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.thread(id).queuedTurnIDs.isEmpty)
    }

    @Test func queuedMessageTakesPriorityOverAutomaticContinuation() throws {
        var h = Harness()
        add(second, to: &h)
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        let sent = try h.run(.sendMessage(threadID: id, message: .init(text: "Review only"), delivery: .queue, route: nil))
        guard case let .sent(queued, _, _) = sent.result else { Issue.record("expected queued turn"); return }
        try h.agent(id, #require(initial), .turnCompleted(.quotaExhausted(resetAt: nil)))
        #expect(h.thread(id).activeTurnID == queued)
        #expect(h.turn(queued).selection.instance == second)
        #expect(h.thread(id).queuedTurnIDs.isEmpty)
        #expect(!h.state.items.values.contains { $0.notice?.code == "quota.continue" })
    }

    @Test func noFallbackForThrottleOrFailures() throws {
        for outcome in [TurnOutcome.limited(resetAt: nil), .failed(DomainError("provider.error"))] {
            var h = Harness()
            add(second, to: &h, used: [1])
            let project = try h.addProject(git: false)
            let (id, initial) = try h.createThread(project: project)
            try h.agent(id, #require(initial), .turnCompleted(outcome))
            #expect(h.thread(id).selection.instance == h.codex)
            #expect(!h.state.items.values.contains { $0.notice?.code.hasPrefix("quota.") == true })
        }
    }

    @Test func exhaustedAccountsNeverCrossProviders() throws {
        var h = Harness()
        add(second, to: &h, used: [100, 3])
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        try h.agent(id, #require(initial), .turnCompleted(.quotaExhausted(resetAt: nil)))
        #expect(h.thread(id).selection.instance == h.codex)
        #expect(h.thread(id).status == .limited)
        #expect(h.state.items.values.contains { $0.notice?.code == "quota.exhausted" })
    }

    @Test func incompatibleAccountsAreUnavailable() throws {
        var h = Harness()
        add(second, to: &h)
        add(third, to: &h)
        h.state.instances[second]?.models = [ModelInfo(id: "another")]
        h.state.instances[third]?.capabilities.permissionModes = []
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        try h.agent(id, #require(initial), .turnCompleted(.quotaExhausted(resetAt: nil)))
        #expect(h.thread(id).selection.instance == h.codex)
        #expect(h.state.items.values.contains { $0.notice?.code == "quota.unavailable" })
    }

    @Test func manualSelectionDuringTurnWins() throws {
        var h = Harness()
        add(second, to: &h, used: [1])
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        let manual = ModelSelection(instance: h.kiro)
        try h.run(.setSelection(threadID: id, selection: manual, runtimeMode: nil, workMode: nil))
        try h.agent(id, #require(initial), .turnCompleted(.quotaExhausted(resetAt: nil)))
        #expect(h.thread(id).selection == manual)
        #expect(!h.state.items.values.contains { $0.notice?.code.hasPrefix("quota.") == true })
    }

    @Test func preservesOptionsAndSkipsDuplicates() throws {
        var h = Harness()
        h.state.instances[h.codex]?.models[0].efforts = ["high"]
        add(second, to: &h, used: [1])
        add(third, to: &h)
        let project = try h.addProject(git: false)
        let (id, _) = try h.createThread(project: project, message: nil)
        let selected = ModelSelection(instance: h.codex, model: "gpt-5", options: [VPSelectionOption.effort: "high"])
        try h.run(.setSelection(threadID: id, selection: selected, runtimeMode: nil, workMode: nil))
        try h.run(.sendMessage(threadID: id, message: .init(text: "Check"), delivery: .queue, route: nil))
        let turn = try #require(h.thread(id).activeTurnID)
        var event = AgentEventEnvelope(threadID: id, sessionID: h.session(of: turn), turnID: turn,
                                       event: .turnCompleted(.quotaExhausted(resetAt: nil)))
        let duplicate = AccountInfo(kind: "chatgpt", usage: [.init(usedPercent: 1)], accountName: "dev@example.com")
        event.quotaChecks = h.state.instances.mapValues {
            QuotaCheck($0, eligible: true, account: $0.id == third ? nil : duplicate)
        }
        try h.run(.agentEvents([event]), origin: .system)
        #expect(h.thread(id).selection.instance == third)
        #expect(h.thread(id).selection.options == selected.options)
        #expect(h.state.instances[second]?.account?.accountName == nil)
    }

    @Test func expiredAndSupplementalLimits() {
        let now = Date()
        let bonus = AccountInfo(kind: "plan", usage: [.init(usedPercent: 100), .init(usedPercent: 50, isBonus: true)])
        #expect(bonus.remaining(at: now) == 50)
        let reset = AccountInfo(kind: "plan", usage: [.init(usedPercent: 100, resetsAt: now)])
        #expect(reset.remaining(at: now) == nil)
    }
}
