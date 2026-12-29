import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct ResetResumeTests {
    @Test func limitedThreadSchedulesAndAutoResumesAfterResetTimestamp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-reset-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = try EngineStore(path: (dir as NSString).appendingPathComponent("host.sqlite"))
        let config = EngineConfig(worktreesRoot: "/tmp/wt", scratchRoot: "/tmp/scratch")
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        let inst = InstanceID("pin_01")
        try await processor.submit(.upsertInstances([
            InstanceRecord(id: inst, driver: "codex", authMode: .vendorCLI, state: .ready,
                           capabilities: Capabilities(permissionModes: [.supervised]), models: []),
        ]))
        let created = try await processor.submit(.createThread(NewThread(projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: inst),
                                                                       initialMessage: MessageInput(text: "Start"))), origin: .local)
        guard case let .thread(threadID, turnID?) = created.result else { Issue.record("no thread"); return }
        try await processor.submit(.workspacePrepared(threadID: threadID, result: .success(PreparedWorkspace(path: "/tmp/scratch/s", branch: nil, isGit: false, baseCheckpoint: nil))))
        let sessionID = try #require(await processor.read { $0.turns[turnID]?.sessionID })
        let resetAt = Date(timeIntervalSinceNow: 120)
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .sessionReady(nativeSessionID: "n1")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .turnStarted(nativeTurnID: "t1")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .turnCompleted(.limited(resetAt: resetAt))),
        ]))

        let limited = try #require(await processor.read { $0.threads[threadID] })
        #expect(limited.status == .limited)
        #expect(limited.limitResetAt == resetAt)
        #expect(limited.resumeAfterResetAt == resetAt)
        #expect(await processor.read { $0.resetResumesDue(at: Date(timeIntervalSinceNow: 60)) } == false)

        try await processor.submit(CommandEnvelope(
            id: .make(),
            origin: .local,
            issuedAt: Date(),
            command: .setResumeAfterReset(threadID: threadID, enabled: false)
        ))
        let disarmed = try #require(await processor.read { $0.threads[threadID] })
        #expect(disarmed.resumeAfterResetAt == nil)
        #expect(disarmed.status == .limited)

        try await processor.submit(CommandEnvelope(
            id: .make(),
            origin: .local,
            issuedAt: Date(timeIntervalSinceNow: 10),
            command: .setResumeAfterReset(threadID: threadID, enabled: true)
        ))
        let armed = try #require(await processor.read { $0 })
        #expect(armed.threads[threadID]?.resumeAfterResetAt == resetAt)
        #expect(!armed.resetResumesDue(at: Date(timeIntervalSinceNow: 60)))
        #expect(armed.resetResumesDue(at: resetAt.addingTimeInterval(1)))

        try await processor.submit(CommandEnvelope(
            id: .make(),
            origin: .system,
            issuedAt: resetAt.addingTimeInterval(1),
            command: .triggerDueResetResumes
        ))
        let resumed = try #require(await processor.read { $0.threads[threadID] })
        #expect(resumed.resumeAfterResetAt == nil)
        #expect(resumed.activeTurnID != nil)
        #expect(resumed.activeTurnID != turnID)
    }

    @Test(arguments: [false, true])
    func queuedFollowUpsWaitForContinuation(alreadyArmed: Bool) throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        let reset = h.clock.addingTimeInterval(120)
        try h.agent(id, #require(initial), .turnCompleted(.limited(resetAt: reset)))
        if alreadyArmed { try h.run(.setResumeAfterReset(threadID: id, enabled: true)) }
        _ = h.takeOutbox()
        let a = try h.run(.sendMessage(threadID: id, message: .init(text: "First"), delivery: .queue, route: nil))
        let b = try h.run(.sendMessage(threadID: id, message: .init(text: "Second"), delivery: .queue, route: nil))
        guard case let .sent(first, _, true) = a.result, case let .sent(second, _, true) = b.result else {
            Issue.record("Expected two queued receipts")
            return
        }
        try h.run(.triggerDueResetResumes, origin: .system)
        #expect(h.thread(id).status == .limited)
        #expect(h.thread(id).statusError?.code == VPErrorCode.providerRateLimited)
        #expect(h.thread(id).resumeAfterResetAt == reset)
        #expect(h.thread(id).queuedTurnIDs == [first, second])
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.takeOutbox().isEmpty)
        #expect(!h.state.resetResumesDue(at: h.clock))
        #expect(h.state.resetResumesDue(at: reset))

        h.clock = reset
        try h.run(.triggerDueResetResumes, origin: .system)
        let resumed = try #require(h.thread(id).activeTurnID)
        let input = try #require(h.turn(resumed).inputItemIDs.first)
        #expect(h.state.items[input]?.notice?.code == "turn.resumed")
        #expect(h.thread(id).queuedTurnIDs == [first, second])
        #expect(h.turn(resumed).ordinal < h.turn(first).ordinal)
        #expect(h.turn(first).ordinal < h.turn(second).ordinal)
        #expect(!h.state.resetResumesDue(at: h.clock))
        try h.agent(id, resumed, .turnStarted(nativeTurnID: "resumed"))
        #expect(h.thread(id).queuedTurnIDs == [first, second])
        try h.agent(id, resumed, .turnCompleted(.completed))
        #expect(h.thread(id).activeTurnID == first)
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(id).activeTurnID == second)
    }

    @Test func disablingResumeAndReorderingDoesNotReleaseQueue() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        let reset = h.clock.addingTimeInterval(60)
        try h.agent(id, #require(initial), .turnCompleted(.quotaExhausted(resetAt: reset)))
        try h.run(.sendMessage(threadID: id, message: .init(text: "A"), delivery: .queue, route: nil))
        try h.run(.setResumeAfterReset(threadID: id, enabled: false))
        try h.run(.sendMessage(threadID: id, message: .init(text: "B"), delivery: .queue, route: nil))
        let messages = h.thread(id).queuedTurnIDs
        let last = try #require(messages.last)
        try h.run(.reorderQueuedTurn(threadID: id, turnID: last, move: .next))
        h.clock = reset
        try h.run(.triggerDueResetResumes, origin: .system)
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.thread(id).status == .limited)
        #expect(h.thread(id).resumeAfterResetAt == nil)
        try h.run(.setResumeAfterReset(threadID: id, enabled: true))
        let resumed = try #require(h.thread(id).activeTurnID)
        #expect(h.thread(id).queuedTurnIDs == Array(messages.reversed()))
        try h.agent(id, resumed, .turnCompleted(.limited(resetAt: nil)))
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.thread(id).status == .limited)
        #expect(h.thread(id).resumeAfterResetAt == h.clock.addingTimeInterval(300))
        try h.run(.interruptTurn(threadID: id))
        #expect(h.thread(id).queuedTurnIDs.isEmpty)
        #expect(h.thread(id).resumeAfterResetAt == nil)
    }

    @Test func resumeKeepsFirstSlotWhenConcurrencyIsFull() throws {
        var h = Harness(globalConcurrency: 1)
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        let reset = h.clock.addingTimeInterval(60)
        try h.run(.sendMessage(threadID: id, message: .init(text: "Later"), delivery: .queue, route: nil))
        let queued = try #require(h.thread(id).queuedTurnIDs.first)
        try h.agent(id, #require(initial), .turnCompleted(.limited(resetAt: reset)))
        let (other, busy) = try h.createThread(project: project)
        h.clock = reset
        try h.run(.triggerDueResetResumes, origin: .system)
        let resume = try #require(h.thread(id).queuedTurnIDs.first)
        try h.run(.reorderQueuedTurn(threadID: id, turnID: queued, move: .next))
        try h.run(.triggerDueResetResumes, origin: .system)
        #expect(h.thread(id).queuedTurnIDs == [resume, queued])
        try h.agent(other, #require(busy), .turnCompleted(.completed))
        #expect(h.thread(id).activeTurnID == resume)
        #expect(h.thread(id).queuedTurnIDs == [queued])
    }

    @Test func interruptWithEmptyQueueCancelsArmedResetResume() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        let reset = h.clock.addingTimeInterval(60)
        try h.agent(id, #require(initial), .turnCompleted(.limited(resetAt: reset)))
        try h.run(.setResumeAfterReset(threadID: id, enabled: true))
        #expect(h.thread(id).resumeAfterResetAt == reset)
        #expect(h.thread(id).queuedTurnIDs.isEmpty)
        #expect(h.thread(id).activeTurnID == nil)

        try h.run(.interruptTurn(threadID: id))
        #expect(h.thread(id).resumeAfterResetAt == nil)
        h.clock = reset
        #expect(!h.state.resetResumesDue(at: h.clock))
        try h.run(.triggerDueResetResumes, origin: .system)
        #expect(h.thread(id).activeTurnID == nil)
    }

    @Test func quotaExhaustedWithoutResetTimeAutoResumesAfterFiveMinutes() throws {
        var h = Harness()
        h.state.config.autoSwitchAccount = false
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        try h.agent(id, #require(initial), .turnCompleted(.quotaExhausted(resetAt: nil)))
        let target = h.clock.addingTimeInterval(300)
        #expect(h.thread(id).status == .limited)
        #expect(h.thread(id).resumeAfterResetAt == target)
        #expect(!h.state.resetResumesDue(at: target.addingTimeInterval(-1)))

        h.clock = target
        try h.run(.triggerDueResetResumes, origin: .system)
        let resumed = try #require(h.thread(id).activeTurnID)
        let input = try #require(h.turn(resumed).inputItemIDs.first)
        #expect(h.state.items[input]?.notice?.code == "turn.resumed")
        #expect(h.thread(id).resumeAfterResetAt == nil)
    }

    @Test func explicitStopBeforeLimitDoesNotArmResetResume() throws {
        var h = Harness()
        h.state.config.autoSwitchAccount = false
        let project = try h.addProject(git: false)
        let (id, initial) = try h.createThread(project: project)
        let turn = try #require(initial)
        try h.agent(id, turn, .turnStarted(nativeTurnID: "t1"))
        try h.run(.interruptTurn(threadID: id))
        let reset = h.clock.addingTimeInterval(60)
        try h.agent(id, turn, .turnCompleted(.limited(resetAt: reset)))
        #expect(h.thread(id).status == .limited)
        #expect(h.thread(id).resumeAfterResetAt == nil)

        h.clock = reset.addingTimeInterval(1)
        #expect(!h.state.resetResumesDue(at: h.clock))
        try h.run(.triggerDueResetResumes, origin: .system)
        #expect(h.thread(id).activeTurnID == nil)
    }
}
