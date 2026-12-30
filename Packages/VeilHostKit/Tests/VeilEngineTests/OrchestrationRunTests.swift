import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct OrchestrationRunTests {
    @Test func creationInstallsValidatedRulesBeforeStartingThePrimaryTurn() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        var spec = NewThread(projectID: project, workMode: .orchestrated, workspaceMode: .main,
                             selection: .init(instance: h.codex), initialMessage: .init(text: "Fix the retries"))
        var policy = OrchestrationPolicy()
        policy.requiredCheck = "swift test"
        policy.parallelism = 1
        policy.constraints = "Keep the API stable"
        spec.initialPolicy = policy
        let count = h.state.threads.count
        #expect(throws: DomainError.self) { try h.run(.createThread(spec), origin: .agent(.make())) }
        spec.workMode = .direct
        #expect(throws: DomainError.self) { try h.run(.createThread(spec)) }
        spec.workMode = .orchestrated
        spec.initialRoute = spec.selection
        #expect(throws: DomainError.self) { try h.run(.createThread(spec)) }
        spec.initialRoute = nil
        spec.initialPolicy?.parallelism = 17
        #expect(throws: DomainError.self) { try h.run(.createThread(spec)) }
        spec.initialPolicy = policy
        spec.initialPolicy?.requiredCheck = "swift test\nmake"
        #expect(throws: DomainError.self) { try h.run(.createThread(spec)) }
        spec.initialPolicy = policy
        spec.initialPolicy?.acceptance = String(repeating: "测", count: 1366)
        #expect(throws: DomainError.self) { try h.run(.createThread(spec)) }
        #expect(h.state.threads.count == count)
        spec.initialPolicy = policy
        guard case let .thread(id, first?) = try h.run(.createThread(spec)).result else { throw CancellationError() }
        #expect(h.thread(id).orchestration?.policy == policy)
        try h.agent(id, first, .sessionReady(nativeSessionID: "start"), .turnStarted(nativeTurnID: nil))
        try report(&h, id, first, .met)
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "incomplete")
    }

    @Test func failedCommandsKeepOnlyCurrentReferencesAndClearOnReplacement() throws {
        var h = Harness()
        let (id, turn) = try start(&h, limit: 0)
        for (index, command) in ["swift test", "make check", "swift test"].enumerated() {
            try h.agent(id, turn, .itemCompleted(.init(nativeID: "failure\(index)", kind: .command, status: .failed,
                                                      command: .init(command: command, exitCode: 1))))
        }
        var run = try #require(h.thread(id).orchestration)
        let links = try #require(h.turn(turn).decisions).compactMap(\.itemID)
        #expect(links.count == 3)
        #expect(run.failedChecks.count == 2)
        let pending = try #require(run.failedCheckItems)
        #expect(Set(pending.values) == Set(links.suffix(2)))
        try h.agent(id, turn, .itemCompleted(.init(nativeID: "ok", kind: .command, status: .completed,
                                                  command: .init(command: "swift test", exitCode: 0))))
        run = try #require(h.thread(id).orchestration)
        #expect(run.failedChecks.count == 1)
        #expect(run.failedCheckItems?.values.first == links[1])
        _ = run.receive("New goal: replace", steer: true)
        #expect(run.failedCheckItems == nil && run.failedChecks.isEmpty)
    }

    @Test(arguments: ["继续当前目标", "繼續目前目標", "続行してください", "계속 진행하세요", "Continue the current goal"])
    func localizedFollowUpPreservesStoppedGoal(_ text: String) {
        var run = OrchestrationRun()
        run.objective = "Keep this goal"
        run.phase = "stopped"
        #expect(run.receive(text, steer: false) == "appendGoal")
        #expect(run.objective == "Keep this goal")
        #expect(run.updates == [text])
    }

    @Test(arguments: [
        ["Add:", "New goal:", "Undo goal change"],
        ["补充：", "新目标：", "撤销上次目标修改"],
        ["補充：", "新目標：", "撤銷上次目標修改"],
        ["追加：", "新しい目標：", "前回の目標変更を取り消す"],
        ["추가:", "새 목표:", "지난 목표 변경 취소"]
    ])
    func localizedRevisionCommandsPreserveGoalBoundaries(_ commands: [String]) {
        var run = OrchestrationRun()
        run.receive("First", steer: false)
        run.phase = "verified"
        #expect(run.receive(commands[0] + " A", steer: false) == "appendGoal")
        #expect(run.objective == "First" && run.canUndoGoal)
        #expect(run.receive(commands[1] + " Second", steer: false) == "replaceGoal")
        #expect(run.objective == "Second" && run.updates.isEmpty)
        #expect(run.receive(commands[2], steer: false) == "undoGoal")
        #expect(run.objective == "First" && run.updates.count == 1)
        #expect(run.receive(commands[2], steer: false) == "undoGoal")
        #expect(run.objective == "First" && run.updates.isEmpty && !run.canUndoGoal)
    }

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

    @Test(arguments: [true, false])
    func resumedPrimaryKeepsGoalAndAcceptsFreshEvidence(restart: Bool) throws {
        var h = Harness()
        let (id, initial) = try start(&h, limit: 0)
        try report(&h, id, initial, .met)
        if restart {
            try h.run(.recoverAfterRestart, origin: .system)
            try h.run(.resumeAfterRestart(id, initial, "prior context"))
        } else {
            let reset = h.clock.addingTimeInterval(120)
            try h.agent(id, initial, .turnCompleted(.limited(resetAt: reset)))
            h.clock = reset
            try h.run(.triggerDueResetResumes, origin: .system)
        }
        let next = try #require(h.thread(id).activeTurnID)
        let run = try #require(h.thread(id).orchestration)
        #expect(run.objective == "Complete the example")
        #expect(run.updates.isEmpty && run.continuations == 0)
        #expect(run.evaluating == next && run.evidence.isEmpty && run.report == nil)
        try h.agent(id, next, .turnStarted(nativeTurnID: nil))
        try report(&h, id, next, .met)
        try h.agent(id, next, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "met")
    }

    @Test func quotaSwitchKeepsTheGoalAndRequiresNewEvidence() throws {
        var h = Harness()
        let (id, initial) = try start(&h, limit: 0)
        var spare = try #require(h.state.instances[h.codex])
        spare.id = .make()
        spare.checkedAt = h.clock
        spare.account = AccountInfo(kind: "chatgpt", usage: [.init(usedPercent: 5)])
        h.state.instances[spare.id] = spare
        try report(&h, id, initial, .met)
        try h.agent(id, initial, .turnCompleted(.quotaExhausted(resetAt: h.clock.addingTimeInterval(600))))
        let next = try #require(h.thread(id).activeTurnID)
        #expect(h.turn(next).selection.instance == spare.id)
        let run = try #require(h.thread(id).orchestration)
        #expect(run.evaluating == next && run.objective == "Complete the example")
        #expect(run.continuations == 0 && run.evidence.isEmpty && run.report == nil)
        try h.agent(id, next, .turnStarted(nativeTurnID: nil))
        try report(&h, id, next, .met)
        try h.agent(id, next, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "met")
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

    @Test(arguments: ["exact", "different", "edited", "overlap", "failed", "lateMetadata", "steered"])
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
        if condition == "edited" || condition == "lateMetadata" || condition == "steered" {
            if condition == "steered" {
                try h.run(.sendMessage(threadID: id, message: .init(text: "Add the missing regression test"),
                                       delivery: .steer, route: nil))
            } else {
                try h.agent(id, turn, .itemCompleted(.init(nativeID: "edit", kind: .fileChange, status: .completed)))
            }
            if condition != "edited" {
                // Late enrichment of the old process is not a new execution.
                let cwd = h.thread(id).workspace.path
                try h.agent(id, turn, .itemCompleted(.init(nativeID: "cmd", kind: .command, status: .completed,
                                                           command: .init(command: command, cwd: cwd, exitCode: 0))))
            }
            #expect(h.thread(id).orchestration?.evidence == "")
            try report(&h, id, turn, .met)
        }
        try h.agent(id, turn, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == (condition == "exact" ? "verified" : "incomplete"))
    }

    @Test(arguments: ["failed", "unknown", "passed", "fresh"])
    func overlappingChecksCannotHideAFailure(_ outcome: String) throws {
        var h = Harness()
        let (id, initial) = try start(&h, limit: 0)
        try h.agent(id, initial, .turnCompleted(.completed))
        var policy = OrchestrationPolicy()
        policy.requiredCheck = "make acceptance"
        try h.run(.orchestrationPolicy(id, policy))
        try h.run(.sendMessage(threadID: id, message: .init(text: "Verify"), delivery: .queue, route: nil))
        let turn = try #require(h.thread(id).activeTurnID)
        func started(_ name: String) -> AgentEvent {
            .itemStarted(.init(nativeID: name, kind: .command, status: .inProgress,
                               command: .init(command: policy.requiredCheck)))
        }
        func finished(_ name: String, _ exit: Int32?) -> AgentEvent {
            .itemCompleted(.init(nativeID: name, kind: .command, status: exit == 1 ? .failed : .completed,
                                 command: .init(command: policy.requiredCheck, exitCode: exit)))
        }
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil), started("earlier"), started("later"),
                    finished("later", outcome == "unknown" ? nil : outcome == "passed" ? 0 : 1))
        #expect(h.thread(id).orchestration?.checkPassed == false)
        let last = try #require(h.thread(id).orchestration?.lastRequiredCheck)
        #expect(h.state.items[last.itemID]?.nativeID == (outcome == "passed" ? "earlier" : "later"))
        if outcome == "passed" { #expect(last.status == "running") }
        if outcome == "unknown" { #expect(last.status == "missingExit") }
        try h.agent(id, turn, finished("earlier", 0))
        if outcome == "fresh" {
            try h.agent(id, turn, started("retry"), finished("retry", 0))
        }
        try report(&h, id, turn, .met)
        try h.agent(id, turn, .turnCompleted(.completed))
        let expected = outcome == "fresh" || outcome == "passed" ? "verified" : "incomplete"
        #expect(h.thread(id).orchestration?.phase == expected)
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

    @Test(arguments: ["rg test", "cat build.log", "git show HEAD:verify", "echo 'swift test'", "ls scripts/test.sh",
                      "test -f optional.json", "/bin/zsh -lc 'test -d .git'", "/usr/bin/test -x ./tool"])
    func searchingForTestsIsNotRunningThem(_ line: String) throws {
        var h = Harness()
        let (id, turn) = try start(&h)
        try report(&h, id, turn, .met)
        try h.agent(id, turn, .itemCompleted(.init(nativeID: "read", kind: .command, status: .failed,
                                                   command: .init(command: line, exitCode: 1))), .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "met")
        #expect(h.thread(id).activeTurnID == nil)
    }

    @Test func acceptanceAllowsOnlyTheExactShellArgument() {
        // Canonically equivalent Swift strings can be different process arguments.
        #expect(!OrchestrationCheck.matches("printf café", required: "printf cafe\u{301}"))
        #expect(!OrchestrationCheck.matches("/bin/zsh -lc 'printf café'", required: "printf cafe\u{301}"))
        let required = "make check"
        #expect(OrchestrationCheck.matches("/bin/zsh -lc 'make check'", required: required))
        #expect(OrchestrationCheck.matches(#"/bin/zsh -lc "swift test --filter 'Foo'""#, required: "swift test --filter 'Foo'"))
        #expect(!OrchestrationCheck.matches(#"/bin/zsh -lc "echo $PATH""#, required: "echo $PATH"))
        #expect(OrchestrationCheck.matches("/bin/sh -c make", required: "make"))
        #expect(OrchestrationCheck.matches(#"/bin/bash -lc 'echo '\''ok'\'''"#, required: "echo 'ok'"))
        for line in ["echo 'make check'", "/tmp/zsh -lc 'make check'", "/bin/zsh -lc make check",
                     "/bin/zsh -lc 'make check' || true", "/bin/zsh -lc 'make check || true'",
                     "/bin/zsh -lc 'make check' >/dev/null", "/bin/zsh -lc 'make check' extra",
                     "/bin/zsh -lc 'make check;'", "/bin/zsh -lc 'make check'\ntrue"] {
            #expect(!OrchestrationCheck.matches(line, required: required))
        }
    }

    @Test(arguments: ["swift test --filter A", "make check", "npm run test:unit", "python3 -m pytest", "env CI=1 swift test",
                      "/bin/zsh -lc 'xcodebuild -scheme Example test'", "./scripts/check-ci.sh", "./test", "git diff --check"])
    func commonChecksStillBlockCompletionOnFailure(_ line: String) throws {
        var h = Harness()
        let (id, turn) = try start(&h, limit: 0)
        try h.agent(id, turn, .itemCompleted(.init(nativeID: "check", kind: .command, status: .failed,
                                                   command: .init(command: line, exitCode: 1))))
        try report(&h, id, turn, .met)
        try h.agent(id, turn, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "incomplete")
    }

    @Test(arguments: ["missingExit", "otherDirectory", "lateCompletion", "inProgress"])
    func checkCannotReuseInvalidEvidence(_ condition: String) throws {
        var h = Harness()
        let (id, initial) = try start(&h, limit: 0)
        try h.agent(id, initial, .turnCompleted(.completed))
        var policy = OrchestrationPolicy()
        policy.requiredCheck = "make acceptance"
        try h.run(.orchestrationPolicy(id, policy))
        try h.run(.sendMessage(threadID: id, message: .init(text: "Verify"), delivery: .queue, route: nil))
        let next = try #require(h.thread(id).activeTurnID)
        let check = policy.requiredCheck
        try h.agent(id, next, .turnStarted(nativeTurnID: nil),
                    .itemCompleted(.init(nativeID: "first", kind: .command, status: .completed,
                                         command: .init(command: check, exitCode: 0))),
                    .itemStarted(.init(nativeID: "again", kind: .command, status: .inProgress,
                                       command: .init(command: check, cwd: condition == "otherDirectory" ? "/tmp" : nil))))
        #expect(h.thread(id).orchestration?.checkPassed == false)
        if condition == "lateCompletion" {
            try h.agent(id, next, .itemCompleted(.init(nativeID: "edit", kind: .fileChange, status: .completed)),
                        .itemCompleted(.init(nativeID: "again", kind: .command, status: .failed,
                                             command: .init(command: check, exitCode: 1))))
        }
        if condition != "inProgress" {
            try h.agent(id, next, .itemCompleted(.init(nativeID: "again", kind: .command, status: .completed,
                                                       command: .init(command: check, exitCode: condition == "missingExit" ? nil : 0))))
        }
        if condition == "otherDirectory" || condition == "missingExit" {
            let action = condition == "otherDirectory" ? "wrongWorkspace" : "missingExit"
            let entry = try #require(h.turn(next).decisions?.last)
            #expect(entry.action == action && entry.detail == check)
            #expect(entry.itemID == h.thread(id).orchestration?.lastRequiredCheck?.itemID)
        }
        try report(&h, id, next, .met)
        try h.agent(id, next, .turnCompleted(.completed))
        #expect(h.thread(id).orchestration?.phase == "incomplete")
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
