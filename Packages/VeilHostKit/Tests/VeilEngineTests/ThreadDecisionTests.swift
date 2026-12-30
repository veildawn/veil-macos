import Foundation
import Testing
@testable import VeilEngine

@Suite struct ThreadDecisionTests {
    @Test func onlyOrdinaryPrimaryTurnsAreEligible() throws {
        for mode in [WorkMode.direct, .orchestrated] {
            for route in ["normal", "role", "instance"] {
                var h = Harness()
                let project = try h.addProject(git: false)
                var input = MessageInput(text: "Task")
                if route == "role" {
                    input.role = RoleAssignment(id: "verify", selection: .init(instance: h.codex), ceiling: .supervised,
                                                readOnly: false, isolated: false, instructions: "Verify", concurrent: 1, fallback: false)
                }
                var spec = NewThread(projectID: project, workMode: mode, workspaceMode: .main,
                                     selection: .init(instance: h.codex), initialMessage: input)
                if route == "instance" { spec.initialRoute = .init(instance: h.kiro) }
                try h.run(.createThread(spec))
                let launch = try #require(h.takeOutbox().compactMap { effect -> StartTurnEffect? in
                    if case .startTurn(let launch) = effect { return launch }
                    return nil
                }.first)
                #expect(launch.decisionTrigger == (mode == .orchestrated && route == "normal" ? .user : nil))
            }
        }
    }

    @Test func localConstraintsAndPrivacy() throws {
        let decision = ThreadDecision(trigger: .user, goal: "只分析，暂时别改 /private/example.swift fake-secret",
                                      pendingChildren: 0, returnedFailure: false, hasChanges: false)
        #expect(decision.advisory(.split) == nil)
        #expect(decision.advisory(.wait) == nil)
        let json = String(decoding: try JSONEncoder().encode(decision), as: UTF8.self)
        #expect(json.contains("analysisOnly"))
        #expect(!json.contains("example") && !json.contains("secret"))
        let constrained = ThreadDecision(trigger: .continuation, goal: "verify", constraints: "不要委派 example-private",
                                         pendingChildren: 0, returnedFailure: false, hasChanges: false)
        #expect(!constrained.actions.contains(.split))
        #expect(!String(decoding: try JSONEncoder().encode(constrained), as: UTF8.self).contains("example-private"))
        let followUp = ThreadDecision(trigger: .user, goal: "continue", previousGoal: "do not delegate",
                                      pendingChildren: 0, returnedFailure: false, hasChanges: false)
        #expect(followUp.resolve(.split, confidence: 1).advice == nil)
        #expect(followUp.resolve(.proceed, confidence: 0.69).label == "uncertain")
        #expect(followUp.resolve(.proceed, confidence: 0.7).advice != nil)
        let child = ThreadDecision(trigger: .child, goal: "check", pendingChildren: 1, returnedFailure: true, hasChanges: true)
        #expect(child.actions.contains(.wait))
        #expect(child.advisory(.synthesize) == nil)
        #expect(child.advisory(.investigate) != nil)
    }
}

extension ThreadDecisionTests {
    @Test func rulesRespectConstraintsAndReviewMergedResults() {
        func choice(_ goal: String, _ trigger: ThreadDecision.Trigger, _ pending: Int, _ failed: Bool) -> ThreadDecision.Action {
            ThreadDecision(trigger: trigger, goal: goal, pendingChildren: pending,
                           returnedFailure: failed, hasChanges: false).localChoice
        }
        #expect(choice("并行验证", .user, 0, false) == .split)
        #expect(choice("修复并发 bug", .user, 0, false) == .proceed)
        #expect(choice("独立完成并行任务", .user, 0, false) == .proceed)
        #expect(choice("Run in parallel without subagents", .user, 0, false) == .proceed)
        #expect(choice("不要委派，并行验证", .user, 0, false) == .proceed)
        #expect(choice("Review", .child, 1, false) == .wait)
        #expect(choice("Review", .child, 0, true) == .investigate)
        #expect(choice("Review", .child, 0, false) == .synthesize)
    }

    @Test func externalSuggestionsRespectOpenStepsAndVerificationFailures() {
        var context = ThreadDecision(trigger: .child, goal: "Verify", pendingChildren: 0, returnedFailure: false, hasChanges: false)
        context.unfinishedSteps = 1
        #expect(context.resolve(.synthesize, confidence: 1).label == "unavailable")
        #expect(context.localChoice == .investigate)
        context.unfinishedSteps = 0
        context.verificationFailures = 1
        #expect(context.resolve(.synthesize, confidence: 1).label == "unavailable")
        var retry = ThreadDecision(trigger: .continuation, goal: "Delegate", pendingChildren: 0, returnedFailure: false, hasChanges: false)
        retry.verificationFailures = 1
        #expect(retry.resolve(.split, confidence: 1).label == "unavailable")
    }
}
