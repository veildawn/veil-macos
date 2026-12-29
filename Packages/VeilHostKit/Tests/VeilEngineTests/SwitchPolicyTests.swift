import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("Account selection by quota")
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

    @Test func firstMessageHonorsCooldownAndKeepsOriginalInput() throws {
        var h = Harness()
        h.state.instances[h.codex]?.models[0].efforts = ["high"]
        add(second, to: &h, used: [10])
        add(third, to: &h, used: [5])
        let project = try h.addProject(git: false)
        let (previous, turn) = try h.createThread(project: project)
        try h.agent(previous, #require(turn), .turnCompleted(.quotaExhausted(resetAt: h.clock.addingTimeInterval(600))))
        let selected = ModelSelection(instance: h.codex, options: [VPSelectionOption.effort: "high"])
        let command = Command.createThread(NewThread(projectID: project, workspaceMode: .main, selection: selected,
                                                     initialMessage: MessageInput(text: "Review once")))
        let request = try #require(h.state.initialQuotaRequest(for: command, at: h.clock))
        #expect(request.blocked)
        var envelope = CommandEnvelope(id: .make(), origin: .local, issuedAt: h.clock, command: command)
        let checks = h.state.instances.mapValues { QuotaCheck($0, eligible: true, account: $0.account) }
        envelope.initialQuota = InitialQuota(selection: selected, model: request.model, checks: checks)
        // The highest balance was measured before a login change.
        h.state.instances[third]?.environmentRevision = 1
        let decision = try Decider.decide(envelope, state: h.state)
        guard case let .thread(id, first?) = decision.result else { Issue.record("expected thread"); return }
        let expected = ModelSelection(instance: second, model: "gpt-5", options: selected.options)
        #expect(decision.state.threads[id]?.selection == expected)
        #expect(decision.state.turns[first]?.selection == expected)
        guard case let .startTurn(launch) = decision.outbox.last?.effect else { Issue.record("expected launch"); return }
        #expect(launch.instanceID == second)
        #expect(launch.input.map(\.text) == ["Review once"])
        #expect(launch.handoff == nil)
        envelope = CommandEnvelope(id: .make(), origin: .local, issuedAt: h.clock.addingTimeInterval(601), command: command)
        envelope.initialQuota = InitialQuota(selection: selected, model: request.model, checks: checks)
        let reset = try Decider.decide(envelope, state: h.state)
        guard case let .thread(after, _) = reset.result else { Issue.record("expected thread"); return }
        #expect(reset.state.threads[after]?.selection == selected)
    }

    @Test func firstMessageRequiresConfirmedExhaustionAndAvailableReplacement() throws {
        var h = Harness()
        add(second, to: &h)
        let project = try h.addProject(git: false)
        let (id, _) = try h.createThread(project: project, message: nil)
        let message = MessageInput(text: "Review")
        let command = Command.sendMessage(threadID: id, message: message, delivery: .queue, route: nil)
        let request = try #require(h.state.initialQuotaRequest(for: command, at: h.clock))
        func usage(_ used: Double?) -> AccountInfo? {
            used.map { AccountInfo(kind: "chatgpt", usage: [.init(usedPercent: $0)]) }
        }
        for (used, other) in [(nil, 5), (99.9, 5), (100, nil), (100, 100), (100, 5)] as [(Double?, Double?)] {
            var envelope = CommandEnvelope(id: .make(), origin: .local, issuedAt: h.clock, command: command)
            let checks = h.state.instances.mapValues { QuotaCheck($0, eligible: true, account: usage($0.id == second ? other : used)) }
            envelope.initialQuota = InitialQuota(selection: request.selection, model: request.model, checks: checks)
            let result = try Decider.decide(envelope, state: h.state)
            #expect(result.state.threads[id]?.selection.instance == (used == 100 && other == 5 ? second : h.codex))
            #expect(result.state.initialQuotaRequest(for: command, at: h.clock) == nil)
        }
        let routed = Command.sendMessage(threadID: id, message: message, delivery: .queue, route: request.selection)
        #expect(h.state.initialQuotaRequest(for: routed, at: h.clock) == nil)
        h.state.config.autoSwitchAccount = false
        #expect(h.state.initialQuotaRequest(for: command, at: h.clock) == nil)
        h.state.config.autoSwitchAccount = true
        h.state.instances[second]?.models[0].providerID = "other"
        #expect(h.state.initialQuotaRequest(for: command, at: h.clock) == nil)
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
        #expect(h.thread(id).resumeAfterResetAt == nil)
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
        #expect(h.thread(id).resumeAfterResetAt == h.clock.addingTimeInterval(300))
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
