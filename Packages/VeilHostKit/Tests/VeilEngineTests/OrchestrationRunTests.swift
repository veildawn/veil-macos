import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct OrchestrationRunTests {
    private func start(_ h: inout Harness, limit: Int = 1) throws -> (ThreadID, TurnID) {
        let project = try h.addProject(git: false)
        let spec = NewThread(projectID: project, workMode: .orchestrated, workspaceMode: .main,
                             selection: .init(instance: h.codex), initialMessage: .init(text: "Complete the example"))
        guard case let .thread(id, tid?) = try h.run(.createThread(spec)).result else { throw CancellationError() }
        var policy = OrchestrationPolicy()
        policy.continuations = limit
        try h.run(.orchestrationPolicy(id, policy))
        try h.agent(id, tid, .sessionReady(nativeSessionID: "primary"), .turnStarted(nativeTurnID: nil))
        return (id, tid)
    }

    private func report(_ h: inout Harness, _ id: ThreadID, _ turn: TurnID, _ verdict: GoalReport.Verdict) throws {
        let value = GoalReport(verdict: verdict, evidence: "Evidence", remaining: verdict == .met ? [] : ["More tests"])
        try h.run(.goalReport(id, turn, h.session(of: turn), value), origin: .agent(id))
    }

    @Test func boundedContinuationAndIdempotentSettlement() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        try report(&h, id, first, .incomplete)
        try h.agent(id, first, .turnCompleted(.completed))
        let next = try #require(h.thread(id).activeTurnID)
        #expect(next != first)
        #expect(h.thread(id).orchestration?.continuations == 1)
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(id).activeTurnID == next)
        try h.agent(id, next, .turnStarted(nativeTurnID: nil))
        try report(&h, id, next, .incomplete)
        try h.agent(id, next, .turnCompleted(.completed))
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.thread(id).queuedTurnIDs.isEmpty)
        #expect(h.thread(id).orchestration?.phase == "incomplete")
        #expect(h.turn(next).decisions?.first?.action == "continuation")
    }

    @Test func failedCheckOutweighsMetAndUpdatedPlanCanFinish() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        try h.agent(id, first, .itemCompleted(.init(nativeID: "test", kind: .command, status: .failed,
                                                      command: .init(command: "swift test", exitCode: 1))))
        try report(&h, id, first, .met)
        try h.agent(id, first, .turnCompleted(.completed))
        let second = try #require(h.thread(id).activeTurnID)
        try h.agent(id, second, .turnStarted(nativeTurnID: nil),
                    .itemCompleted(.init(nativeID: "again", kind: .command, status: .completed,
                                         command: .init(command: "swift test", exitCode: 0))),
                    .planUpdated(.init(steps: [.init(text: "Test", status: .completed)])))
        try report(&h, id, second, .met)
        try h.agent(id, second, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "met")
        #expect(h.thread(id).orchestration?.steps.count == 1)
    }

    @Test func steeringInvalidatesOlderReportAndStopPreventsRecovery() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        try report(&h, id, first, .met)
        try h.run(.sendMessage(threadID: id, message: .init(text: "只分析"), delivery: .steer, route: nil))
        #expect(h.thread(id).orchestration?.latest == "只分析")
        #expect(h.thread(id).orchestration?.report == nil)
        try report(&h, id, first, .incomplete)
        try h.run(.interruptTurn(threadID: id))
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "stopped")
        #expect(h.thread(id).activeTurnID == nil)
    }

    @Test func usageIsCumulativeAndWaitingForHumanPausesClock() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        try h.agent(id, first, .usageUpdated(.init(inputTokens: 40)), .usageUpdated(.init(inputTokens: 50)),
                    .requestOpened(.init(nativeID: "review", kind: .commandApproval, command: "make")))
        let request = try #require(h.state.requests.values.first)
        let elapsed = h.thread(id).orchestration?.seconds(at: h.clock)
        h.clock = h.clock.addingTimeInterval(120)
        try h.run(.respondToRequest(requestID: request.id, decision: .init(kind: .accept)))
        #expect(h.thread(id).orchestration?.seconds(at: h.clock) == elapsed)
        h.clock = h.clock.addingTimeInterval(700_000)
        try h.agent(id, first, .usageUpdated(.init(inputTokens: 1_000_000, outputTokens: 10)))
        try report(&h, id, first, .incomplete)
        try h.agent(id, first, .turnCompleted(.completed))
        let run = try #require(h.thread(id).orchestration)
        #expect(run.tokens == 1_000_010)
        #expect(run.seconds(at: h.clock) >= 700_000)
        #expect(run.continuations == 1)
        #expect(h.thread(id).activeTurnID != nil)
    }

    @Test func noImplicitRetryAndNoAutomaticSuccess() throws {
        var h = Harness()
        let (id, first) = try start(&h, limit: 0)
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "unverified")
        #expect(throws: DomainError.self) { try report(&h, id, first, .met) }
        try h.run(.sendMessage(threadID: id, message: .init(text: "new goal"), delivery: .queue, route: nil))
        let next = try #require(h.thread(id).activeTurnID)
        try h.agent(id, next, .turnStarted(nativeTurnID: nil))
        try report(&h, id, next, .blocked)
        try h.agent(id, next, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.objective == "new goal")
        #expect(h.thread(id).orchestration?.phase == "blocked")
        #expect(h.thread(id).activeTurnID == nil)
    }
}

extension OrchestrationRunTests {
    @Test func approvalDenialAndRestartBothPreventAutomaticRetry() throws {
        for restart in [true, false] {
            var h = Harness()
            let (id, first) = try start(&h)
            try report(&h, id, first, .incomplete)
            if restart {
                try h.run(.recoverAfterRestart, origin: .system)
            } else {
                try h.agent(id, first, .requestOpened(.init(nativeID: "review", kind: .commandApproval, command: "make")))
                let request = try #require(h.state.requests.values.first)
                try h.run(.respondToRequest(requestID: request.id, decision: .init(kind: .decline)))
                try h.agent(id, first, .turnCompleted(.completed))
            }
            #expect(h.thread(id).orchestration?.phase == "stopped")
            #expect(h.thread(id).activeTurnID == nil)
            #expect(h.thread(id).queuedTurnIDs.isEmpty)
        }
    }

    @Test func lateEvidenceCannotApproveNextTurnInSameSession() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        try report(&h, id, first, .incomplete)
        try h.agent(id, first, .turnCompleted(.completed))
        let next = try #require(h.thread(id).activeTurnID)
        try h.agent(id, next, .turnStarted(nativeTurnID: nil))
        #expect(h.session(of: first) == h.session(of: next))
        #expect(throws: DomainError.self) { try report(&h, id, first, .met) }
        #expect(h.thread(id).orchestration?.remaining == ["More tests"])
        try h.agent(id, next, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "unverified")
    }

    @Test func policyAndReportRequireAuthorizedWriters() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        let policy = OrchestrationPolicy()
        #expect(throws: DomainError.self) { try h.run(.orchestrationPolicy(id, policy), origin: .agent(id)) }
        let report = GoalReport(verdict: .met, evidence: "Tests passed", remaining: [])
        let command = Command.goalReport(id, first, h.session(of: first), report)
        #expect(throws: DomainError.self) { try h.run(command, origin: .agent(.make())) }
        #expect(throws: DomainError.self) { try h.run(command, origin: .local) }
        #expect(h.thread(id).orchestration?.report == nil)
    }

    @Test func rollbackKeepsUsageButClearsSupersededEvidence() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        try report(&h, id, first, .met)
        try h.agent(id, first, .usageUpdated(.init(inputTokens: 44)), .turnCompleted(.completed))
        try h.run(.recordRollback(threadID: id, targetTurnID: first, restoredCheckpoint: nil, safetyCheckpoint: nil))
        let run = try #require(h.thread(id).orchestration)
        #expect(run.phase == "idle")
        #expect(run.objective.isEmpty && run.evidence.isEmpty)
        #expect(run.tokens == 44 && run.policy.continuations == 1)
    }
}

extension OrchestrationRunTests {
    @Test(arguments: ["manual", "criteria", "disable", "resume"])
    func onlyDispatchedContinuationsCountTowardLimit(_ action: String) throws {
        var h = Harness(globalConcurrency: 1)
        let (id, first) = try start(&h)
        let (other, waiting) = try h.createThread(project: h.thread(id).projectID)
        let blocker = try #require(waiting)
        try report(&h, id, first, .incomplete)
        try h.agent(id, first, .turnCompleted(.completed))
        let queued = try #require(h.thread(id).queuedTurnIDs.first)
        #expect(h.thread(id).orchestration?.continuations == 0)
        if action == "manual" {
            try h.run(.sendMessage(threadID: id, message: .init(text: "New request"), delivery: .queue, route: nil))
        } else if action != "resume" {
            var policy = try #require(h.thread(id).orchestration?.policy)
            if action == "criteria" { policy.acceptance = "Review only" }
            else { policy.continuations = 0 }
            try h.run(.orchestrationPolicy(id, policy))
        }
        try h.agent(other, blocker, .turnCompleted(.completed))
        if action == "resume" {
            #expect(h.thread(id).activeTurnID == queued)
            #expect(h.thread(id).orchestration?.continuations == 1)
        } else {
            #expect(h.turn(queued).status == .interrupted)
            #expect(h.thread(id).orchestration?.continuations == 0)
            #expect((h.thread(id).activeTurnID != nil) == (action == "manual"))
        }
    }

    @Test func laterOpenStepPreventsPrematureSuccess() throws {
        var h = Harness()
        let (id, turn) = try start(&h, limit: 0)
        var steps = (1...32).map { PlanDetails.Step(text: "Step \($0)", status: .completed) }
        steps.append(.init(text: "Verify", status: .pending))
        try h.agent(id, turn, .planUpdated(.init(steps: steps)))
        try report(&h, id, turn, .met)
        try h.agent(id, turn, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "incomplete")
        #expect(h.thread(id).orchestration?.steps.last?.text == "Verify")
    }

    @Test func repeatedCommandCompletionDoesNotInvalidateNewerEvidence() throws {
        var h = Harness()
        let (id, turn) = try start(&h)
        let completed = AgentEvent.itemCompleted(.init(nativeID: "check", kind: .command, status: .completed,
                                                       command: .init(command: "swift test", exitCode: 0)))
        try h.agent(id, turn, completed)
        try report(&h, id, turn, .met)
        try h.agent(id, turn, completed, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "met")
        #expect(h.turn(turn).decisions?.filter { $0.action == "checkPassed" }.count == 1)
    }
}

extension OrchestrationRunTests {
    @Test(arguments: [true, false])
    func repeatedCheckFailureAndStagnationPauseWithNotice(retryCheck: Bool) throws {
        var h = Harness()
        let (id, first) = try start(&h, limit: 8)
        var turn = first
        for round in 0...2 {
            if round > 0 {
                turn = try #require(h.thread(id).activeTurnID)
                try h.agent(id, turn, .turnStarted(nativeTurnID: nil))
            }
            if round == 0 || retryCheck {
                let failed = AgentEvent.itemCompleted(.init(nativeID: "test", kind: .command, status: .failed,
                                                            command: .init(command: "swift test", exitCode: 1)))
                try h.agent(id, turn, failed, failed)
            }
            try report(&h, id, turn, .incomplete)
            try h.agent(id, turn, .turnCompleted(.completed))
        }
        let phase = retryCheck ? "repeatedFailure" : "stalled"
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.thread(id).queuedTurnIDs.isEmpty)
        #expect(h.thread(id).orchestration?.phase == phase)
        #expect(h.turn(turn).decisions?.last?.action == phase)
        try h.agent(id, turn, .turnCompleted(.completed))
        #expect(h.state.items.values.filter { $0.notice?.code == "orchestration." + phase }.count == 1)

        try h.run(.sendMessage(threadID: id, message: .init(text: "Try a different approach"), delivery: .queue, route: nil))
        let manual = try #require(h.thread(id).activeTurnID)
        try h.agent(id, manual, .turnStarted(nativeTurnID: nil))
        try report(&h, id, manual, .incomplete)
        try h.agent(id, manual, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.continuations == 3)
    }

    @Test func newProgressBreaksStagnationStreak() throws {
        var h = Harness()
        let (id, first) = try start(&h, limit: 8)
        try report(&h, id, first, .incomplete)
        try h.agent(id, first, .turnCompleted(.completed))
        for step in [0, 1, 1, 2] {
            let next = try #require(h.thread(id).activeTurnID)
            let steps = (1...3).map { PlanDetails.Step(text: "Step \($0)", status: $0 <= step ? .completed : .pending) }
            try h.agent(id, next, .turnStarted(nativeTurnID: nil), .planUpdated(.init(steps: steps)), .turnCompleted(.completed))
        }
        #expect(h.thread(id).orchestration?.continuations == 5)
    }
}

extension OrchestrationRunTests {
    @Test func revisionsPreserveUpdatesAndUndoDoesNotResurrectEvidence() throws {
        var run = OrchestrationRun()
        run.receive("First", steer: false)
        run.receive("Keep it local", steer: true)
        run.receive("Add tests", steer: true)
        run.checkPassed = true
        run.receive("新目标：Second", steer: true)
        #expect(run.updates.isEmpty && run.objective == "Second")
        #expect(run.receive("撤销上次目标修改", steer: true) == "undoGoal")
        #expect(run.objective == "First" && run.updates == ["Keep it local", "Add tests"])
        #expect(!run.checkPassed)
        run.receive("undo goal change", steer: false)
        #expect(run.updates == ["Keep it local"])
    }

    @Test(arguments: ["exact", "different", "edited", "overlap", "failed"])
    func acceptanceRequiresFreshIndependentEvidence(_ condition: String) throws {
        var h = Harness()
        let (id, initial) = try start(&h, limit: 0)
        try h.agent(id, initial, .turnCompleted(.completed))
        var policy = OrchestrationPolicy()
        policy.requiredCheck = "make acceptance"
        try h.run(.orchestrationPolicy(id, policy))
        try h.run(.sendMessage(threadID: id, message: .init(text: "Verify"), delivery: .queue, route: nil))
        let turn = try #require(h.thread(id).activeTurnID)
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil))
        if condition == "overlap" {
            try h.agent(id, turn, .itemStarted(.init(nativeID: "cmd", kind: .command, status: .inProgress,
                                                     command: .init(command: policy.requiredCheck))))
            try h.agent(id, turn, .itemCompleted(.init(nativeID: "edit", kind: .fileChange, status: .completed)))
        }
        let command = (condition == "different" ? "echo " : "") + policy.requiredCheck
        try h.agent(id, turn, .itemCompleted(.init(nativeID: "cmd", kind: .command, status: .completed,
                                                   command: .init(command: command, exitCode: condition == "failed" ? 1 : 0))))
        try report(&h, id, turn, .met)
        if condition == "edited" {
            try h.agent(id, turn, .itemCompleted(.init(nativeID: "edit", kind: .fileChange, status: .completed)))
            #expect(h.thread(id).orchestration?.evidence == "")
            try report(&h, id, turn, .met)
        }
        try h.agent(id, turn, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == (condition == "exact" ? "verified" : "incomplete"))
    }

    @Test func correctiveSteerIsBoundedAndNeverRequeued() throws {
        var h = Harness()
        let (id, tid) = try start(&h)
        for n in 1...2 {
            try h.agent(id, tid, .itemCompleted(.init(nativeID: "c\(n)", kind: .command, status: .failed,
                                                      command: .init(command: "make check", exitCode: 2))))
        }
        let hints = h.takeOutbox().compactMap { effect -> TurnInput? in
            if case let .steerTurn(_, _, input) = effect { return input }
            return nil
        }
        #expect(hints.count == 1)
        let hint = try #require(hints.first)
        try h.run(.steerFailed(turnID: tid, input: hint), origin: .system)
        #expect(h.thread(id).queuedTurnIDs.isEmpty)
        #expect(h.thread(id).orchestration?.updates == [])
    }

    @Test(arguments: [true, false])
    func safeStartRetryOnlyBeforeAcceptance(_ transient: Bool) throws {
        var h = Harness()
        let (id, initial) = try start(&h, limit: 3)
        try h.agent(id, initial, .turnCompleted(.completed))
        try h.run(.sendMessage(threadID: id, message: .init(text: "Start"), delivery: .queue, route: nil))
        let first = try #require(h.thread(id).activeTurnID)
        let failure = DomainError(transient ? VPErrorCode.providerProcessExited : VPErrorCode.providerNotLoggedIn)
        try h.run(.turnStartFailed(turnID: first, error: failure), origin: .system)
        if transient {
            let retry = try #require(h.thread(id).activeTurnID)
            #expect(retry != first)
            try h.run(.turnStartFailed(turnID: retry, error: failure), origin: .system)
        }
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.thread(id).orchestration?.phase == "blocked")
    }
}

extension OrchestrationRunTests {
    @Test func applyingReviewedPatchInvalidatesEarlierVerdict() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        try report(&h, id, first, .met)
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "met")
        #expect(throws: DomainError.self) { try h.run(.delegationApplied(id), origin: .agent(id)) }
        try h.run(.delegationApplied(id), origin: .system)
        #expect(h.thread(id).orchestration?.phase == "unverified")
        #expect(h.thread(id).orchestration?.evidence == "")
        #expect(h.turn(first).decisions?.last?.action == "invalidated")
    }

    @Test func lateStartupErrorCannotRetryAnAcknowledgedTurn() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        try h.run(.turnStartFailed(turnID: first, error: .init(VPErrorCode.providerProcessExited)), origin: .system)
        #expect(h.thread(id).activeTurnID == nil)
        #expect(h.turn(first).providerAccepted == true)
        #expect(h.thread(id).orchestration?.phase == "blocked")
    }
}

extension OrchestrationRunTests {
    @Test func rejectedSteerDeliversUndoExactlyOnce() throws {
        var h = Harness()
        let (id, first) = try start(&h)
        for text in ["one", "two", "undo goal change"] {
            try h.run(.sendMessage(threadID: id, message: .init(text: text), delivery: .steer, route: nil))
        }
        let inputs = h.takeOutbox().compactMap { effect -> TurnInput? in
            if case let .steerTurn(_, _, input) = effect { return input }
            return nil
        }
        let rejected = try #require(inputs.last)
        try h.run(.steerFailed(turnID: first, input: rejected), origin: .system)
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(id).activeTurnID != nil)
        #expect(h.thread(id).orchestration?.updates == ["one"])
    }
}
