import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

/// A steer that cannot reach a running turn is queued, never dropped.
@Suite struct SteerFallbackTests {
    private func runningThread(_ h: inout Harness) throws -> (ThreadID, TurnID) {
        let project = try h.addProject(git: false)
        let (thread, turn) = try h.createThread(project: project)
        try h.agent(thread, turn!, .sessionReady(nativeSessionID: "s"), .turnStarted(nativeTurnID: "nt"))
        _ = h.takeOutbox()
        return (thread, turn!)
    }

    private func steerInput(_ effects: [Effect]) -> (TurnID, TurnInput)? {
        for effect in effects { if case let .steerTurn(_, turn, input) = effect { return (turn, input) } }
        return nil
    }

    @Test func automaticDeliveryFollowsTheCurrentSession() throws {
        var h = Harness()
        let (thread, turn) = try runningThread(&h)
        #expect(h.state.canSteer(thread))
        try h.agent(thread, turn, .turnCompleted(.completed))
        #expect(!h.state.canSteer(thread))
    }

    @Test func automaticDeliveryRespectsTheSelectedAgentAndModel() throws {
        var h = Harness()
        let (thread, turn) = try runningThread(&h)
        func select(_ selection: ModelSelection) throws {
            try h.run(.setSelection(threadID: thread, selection: selection, runtimeMode: nil, workMode: nil))
        }
        try select(.init(instance: h.kiro))
        #expect(!h.state.canSteer(thread))
        try select(.init(instance: h.codex, model: "another-model"))
        #expect(!h.state.canSteer(thread))
        try select(.init(instance: h.codex, model: "gpt-5"))
        #expect(h.state.canSteer(thread))
        try h.run(.sendMessage(threadID: thread, message: .init(text: "Continue"), delivery: .automatic, route: nil))
        #expect(steerInput(h.takeOutbox())?.0 == turn)
    }

    @Test func unconfirmedDeliveryDoesNotEnqueueADuplicate() throws {
        var h = Harness()
        let (thread, turn) = try runningThread(&h)
        try h.run(.sendMessage(threadID: thread, message: .init(text: "change"), delivery: .steer, route: nil))
        let (_, input) = try #require(steerInput(h.takeOutbox()))
        try h.agent(thread, turn, .steerUnconfirmed(input.itemID), .steerUnconfirmed(input.itemID), .steerRejected(input))
        #expect(h.state.items[input.itemID]?.status == .failed)
        #expect(h.state.items.values.filter { $0.error?.code == VPErrorCode.turnSteerUnconfirmed }.count == 1)
        #expect(h.thread(thread).queuedTurnIDs.isEmpty)
    }

    @Test func rejectedSteerJoinsTheQueueOnceInOrder() throws {
        var h = Harness()
        let (thread, turn) = try runningThread(&h)
        try h.run(.sendMessage(threadID: thread, message: .init(text: "first"), delivery: .queue, route: nil))
        try h.run(.sendMessage(threadID: thread, message: .init(text: "second"), delivery: .steer, route: nil))
        let (_, input) = try #require(steerInput(h.takeOutbox()))
        try h.agent(thread, turn, .steerRejected(input), .steerRejected(input))
        #expect(h.state.items.values.filter { $0.notice?.code == "turn.steer_queued" }.count == 1)
        let queued = h.thread(thread).queuedTurnIDs
        #expect(queued.flatMap { h.turn($0).pendingInput.map { $0.text } } == ["first", "second"])
        try h.agent(thread, turn, .turnCompleted(.completed))
        #expect(h.thread(thread).activeTurnID == queued.first)
    }

    @Test func aSteerThatMissesTheTurnBecomesAFollowUpTurn() throws {
        var h = Harness()
        let (thread, turn) = try runningThread(&h)
        let sent = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "use pnpm", clientMessageID: "c1"), delivery: .steer, route: nil))
        guard case let .sent(_, item, false) = sent.result, let (target, input) = steerInput(h.takeOutbox()) else {
            Issue.record("expected a steer"); return
        }
        // The turn ends before the effect runs; the session layer reports the miss.
        try h.agent(thread, turn, .turnCompleted(.completed))
        _ = h.takeOutbox()
        try h.run(.steerFailed(turnID: target, input: input), origin: .system)

        let moved = h.state.items[item]!
        #expect(moved.turnID != turn)
        #expect(moved.clientMessageID == "c1")
        let followUp = h.turn(moved.turnID!)
        #expect(followUp.inputItemIDs == [item])
        #expect(followUp.selection == h.turn(turn).selection)
        #expect(h.thread(thread).activeTurnID == followUp.id || h.thread(thread).queuedTurnIDs == [followUp.id])
        // A duplicate report does not send the message twice.
        let turns = h.state.turns.count
        try h.run(.steerFailed(turnID: target, input: input), origin: .system)
        #expect(h.state.turns.count == turns)
    }

    @Test func aFailedSteerWaitsBehindTheStillRunningTurn() throws {
        var h = Harness()
        let (thread, turn) = try runningThread(&h)
        try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "use pnpm"), delivery: .steer, route: nil))
        guard let (target, input) = steerInput(h.takeOutbox()) else { Issue.record("expected a steer"); return }
        try h.run(.steerFailed(turnID: target, input: input), origin: .system)
        #expect(h.thread(thread).activeTurnID == turn)
        #expect(h.thread(thread).queuedTurnIDs.count == 1)
        #expect(h.turn(h.thread(thread).queuedTurnIDs[0]).pendingInput == [input])
    }

    @Test func steeringAStartingOrIdleThreadQueuesInstead() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, turn) = try h.createThread(project: project)
        _ = h.takeOutbox()
        #expect(h.turn(turn!).status == .starting)
        let early = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "one"), delivery: .steer, route: nil))
        guard case let .sent(queuedTurn, _, true) = early.result else { Issue.record("expected queued"); return }
        #expect(h.thread(thread).queuedTurnIDs == [queuedTurn])
        #expect(h.takeOutbox().allSatisfy { $0.name != "steerTurn" })

        var idle = Harness()
        let (idleThread, idleTurn) = try runningThread(&idle)
        try idle.agent(idleThread, idleTurn, .turnCompleted(.completed))
        _ = idle.takeOutbox()
        let late = try idle.run(.sendMessage(threadID: idleThread, message: MessageInput(text: "two"), delivery: .steer, route: nil))
        guard case let .sent(next, _, _) = late.result else { Issue.record("expected sent"); return }
        #expect(next != idleTurn)
        #expect(idle.takeOutbox().allSatisfy { $0.name != "steerTurn" })
    }

    @Test func aStoppedTurnTakesNoMoreSteers() throws {
        var h = Harness()
        let (thread, turn) = try runningThread(&h)
        let queued = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "later"), delivery: .queue, route: nil))
        guard case let .sent(queuedTurn, _, true) = queued.result else { Issue.record("expected queued"); return }
        try h.run(.interruptTurn(threadID: thread))
        _ = h.takeOutbox()
        let sent = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "wait"), delivery: .steer, route: nil))
        guard case let .sent(next, _, true) = sent.result else { Issue.record("expected queued"); return }
        #expect(next != turn)
        #expect(throws: DomainError(VPErrorCode.threadNotRunning, ["thread": thread.rawValue])) {
            try h.run(.cancelQueuedTurn(threadID: thread, turnID: queuedTurn, steer: true))
        }
        #expect(h.takeOutbox().allSatisfy { $0.name != "steerTurn" })
    }

    @Test func aMessageQueuedForAnotherModelIsNotSteeredIntoTheRunningOne() throws {
        var h = Harness()
        let (thread, _) = try runningThread(&h)
        let other = ModelSelection(instance: h.codex, model: "gpt-5", options: ["effort": "high"])
        try h.run(.setSelection(threadID: thread, selection: other, runtimeMode: nil, workMode: nil))
        let queued = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "later", clientMessageID: "c2"), delivery: .queue, route: nil))
        guard case let .sent(queuedTurn, _, true) = queued.result else { Issue.record("expected queued"); return }
        #expect(throws: DomainError(VPErrorCode.turnSteerUnsupported, ["driver": "codex"])) {
            try h.run(.cancelQueuedTurn(threadID: thread, turnID: queuedTurn, steer: true))
        }
        #expect(h.turn(queuedTurn).status == .queued)
    }

    @Test func aQueuedMessageKeepsItsClientIDWhenSteered() throws {
        var h = Harness()
        let (thread, turn) = try runningThread(&h)
        let queued = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "later", clientMessageID: "c3"), delivery: .queue, route: nil))
        guard case let .sent(queuedTurn, _, true) = queued.result else { Issue.record("expected queued"); return }
        try h.run(.cancelQueuedTurn(threadID: thread, turnID: queuedTurn, steer: true))
        let steered = h.state.items.values.filter { $0.turnID == turn && $0.status == .completed && $0.clientMessageID == "c3" }
        #expect(steered.count == 1)
    }
}
