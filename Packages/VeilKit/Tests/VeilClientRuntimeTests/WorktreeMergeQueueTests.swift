import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct WorktreeMergeQueueTests {
    private func tree(_ id: String, branch: String? = nil, head: String? = nil,
                      dirty: Bool = false, canIntegrate: Bool = true) -> VPWorktreeInfo {
        .with {
            $0.threadID = id
            $0.path = "/trees/\(id)"
            $0.branch = branch ?? "veil/\(id)-\(id)"
            $0.head = head ?? "\(id)-commit"
            $0.dirty = dirty
            $0.canIntegrate = canIntegrate
        }
    }

    private func context(hasVerify: Bool = true, verifyDigest: String = "digest-1",
                         baseline: String = "main", baselineHead: String = "base-0",
                         threads: [VPThreadSummary] = [], tasks: [VPTaskSummary] = []) -> WorktreeMergeQueuePlan.Context {
        WorktreeMergeQueuePlan.Context(
            hasVerify: hasVerify,
            verifyDigest: verifyDigest,
            listingLoaded: true,
            baseline: baseline,
            baselineHead: baselineHead,
            projectUnavailable: false,
            threads: Dictionary(uniqueKeysWithValues: threads.map { ($0.id, $0) }),
            tasks: Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        )
    }

    private func thread(_ id: String, status: VPThreadStatus = .idle, roleID: String = "") -> VPThreadSummary {
        .with {
            $0.id = id
            $0.title = "Thread \(id)"
            $0.workspaceMode = .worktree
            $0.status = status
            $0.roleID = roleID
        }
    }

    private func task(_ id: String, threadID: String, title: String) -> VPTaskSummary {
        .with {
            $0.id = id
            $0.threadID = threadID
            $0.title = title
        }
    }

    @Test func blockersExplainWhyAWorktreeCannotBeQueued() {
        let ready = tree("a")
        #expect(WorktreeMergeQueuePlan.blocker(for: ready, context: context()) == nil)
        #expect(WorktreeMergeQueuePlan.blocker(for: ready, context: context(hasVerify: false)) == .noVerify)
        #expect(WorktreeMergeQueuePlan.blocker(for: ready, context: context(baselineHead: "")) == .baselineNotReady)
        #expect(WorktreeMergeQueuePlan.blocker(for: tree("a", dirty: true), context: context()) == .dirty)
        var merged = tree("a", canIntegrate: false)
        merged.mergedAndClean = true
        #expect(WorktreeMergeQueuePlan.blocker(for: merged, context: context()) == .alreadyIntegrated)
        #expect(WorktreeMergeQueuePlan.blocker(for: tree("a", canIntegrate: false), context: context()) == .noCommits)
        #expect(WorktreeMergeQueuePlan.blocker(for: nil, context: context()) == .missingWorktree)
        #expect(WorktreeMergeQueuePlan.blocker(for: ready, context: context(threads: [thread("a", status: .running)])) == .busy)
        #expect(WorktreeMergeQueuePlan.blocker(for: ready, context: context(threads: [thread("a", roleID: "review")])) == .delegatedSubtask)
    }

    @Test func abcConflictStopsAtBAndResumesOnlyBCAfterFixAndRelaunch() throws {
        let suite = "WorktreeMergeQueueTests.abc.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let threadA = thread("a")
        let threadB = thread("b")
        let threadC = thread("c")
        var state = WorktreeMergeQueueState(projectID: "proj")
        for (tree, taskID) in [(tree("a"), "t-a"), (tree("b"), "t-b"), (tree("c"), "t-c")] {
            var entry = WorktreeMergeQueuePlan.entry(
                for: tree,
                context: context(threads: [threadA, threadB, threadC], tasks: [task(taskID, threadID: tree.threadID, title: "Task \(tree.threadID)")])
            )
            entry.taskID = taskID
            state.entries.append(entry)
        }

        // Run A, B, C: A merges, B hits a rebase conflict, C is never attempted.
        state = try #require(WorktreeMergeQueuePlan.prepareRun(
            state,
            members: [tree("a"), tree("b"), tree("c")],
            context: context(threads: [threadA, threadB, threadC]),
            publish: false
        ))
        #expect(state.inFlight == ["a", "b", "c"])
        let response = VPWorkspaceIntegrateResponse.with {
            $0.results = [
                .with { $0.threadID = "a"; $0.step = "done"; $0.exitCode = 0 },
                .with { $0.threadID = "b"; $0.step = "rebase"; $0.conflicts = ["Sources/Search.swift"]; $0.recoveryRef = "refs/veil/recovery/b/1" }
            ]
        }
        state = WorktreeMergeQueuePlan.apply(response: response, to: state)
        WorktreeMergeQueueStorage.save(state, to: defaults)

        // Reopen after refresh / navigating back to thread B.
        let reopened = WorktreeMergeQueueStorage.load(projectID: "proj", from: defaults)
        #expect(reopened.entries.map(\.threadID) == ["b", "c"])
        #expect(reopened.entries.first?.status.failure?.conflicts == ["Sources/Search.swift"])
        #expect(reopened.completed.map(\.threadID) == ["a"])

        // Agent resolves B in its thread (new head B2). Baseline is now A1.
        let members = [tree("a", head: "a-commit"), tree("b", head: "b2-commit"), tree("c", head: "c-commit")]
        let ctx = context(baselineHead: "a1-commit", threads: [threadA, threadB, threadC])
        let reconciled = WorktreeMergeQueuePlan.reconcile(reopened, members: members, context: ctx, advanceOwnBaseline: true)
        #expect(reconciled.notices.contains(.headUpdated("b")))
        #expect(!reconciled.notices.contains(.baselineChanged))
        #expect(reconciled.readyToRun)

        let resume = try #require(WorktreeMergeQueuePlan.prepareRun(reconciled.state, members: members, context: ctx, publish: false))
        #expect(resume.inFlight == ["b", "c"])
        #expect(!resume.inFlight.contains("a"))

        // B now verifies and merges; C fails verification.
        let second = VPWorkspaceIntegrateResponse.with {
            $0.results = [
                .with { $0.threadID = "b"; $0.step = "done"; $0.exitCode = 0 },
                .with { $0.threadID = "c"; $0.step = "verify"; $0.exitCode = 1; $0.terminalID = "term-c" }
            ]
        }
        let final = WorktreeMergeQueuePlan.apply(response: second, to: resume)
        #expect(final.entries.map(\.threadID) == ["c"])
        #expect(final.completed.map(\.threadID) == ["a", "b"])
        #expect(final.entries.first?.status.failure?.terminalID == "term-c")
    }

    @Test func unloadedListingDoesNotMarkQueuedWorktreesMissing() {
        var state = WorktreeMergeQueueState(projectID: "proj")
        state.entries = [WorktreeMergeQueueEntry(threadID: "b", head: "b1")]
        let ctx = WorktreeMergeQueuePlan.Context(
            hasVerify: false, verifyDigest: "", listingLoaded: false,
            baseline: "", baselineHead: "", projectUnavailable: false, threads: [:], tasks: [:]
        )
        let result = WorktreeMergeQueuePlan.reconcile(state, members: [], context: ctx)
        #expect(result.blockers.isEmpty)
        #expect(result.notices.isEmpty)
        #expect(!result.readyToRun)
        #expect(result.state.entries.map(\.threadID) == ["b"])
    }

    @Test func externalBaselineChangeAndVerifyChangeRequireConfirmation() {
        var state = WorktreeMergeQueueState(projectID: "proj")
        state.entries = [WorktreeMergeQueueEntry(threadID: "b", branch: "veil/b-b", head: "b1")]
        state.baseline = "main"
        state.baselineHead = "base-0"
        state.verifyDigest = "digest-1"

        let changed = WorktreeMergeQueuePlan.reconcile(
            state,
            members: [tree("b", head: "b1")],
            context: context(verifyDigest: "digest-2", baselineHead: "base-9")
        )
        #expect(changed.notices.contains(.baselineChanged))
        #expect(changed.notices.contains(.verifyChanged))

        let removed = WorktreeMergeQueuePlan.reconcile(
            state,
            members: [tree("b", head: "b1")],
            context: context(hasVerify: false, verifyDigest: "")
        )
        #expect(removed.notices.contains(.verifyMissing))
        #expect(removed.blockers["b"] == .noVerify)
        #expect(!removed.readyToRun)
    }

    @Test func interruptedRunMarksInFlightItemsUnknownWithoutRetrying() throws {
        let suite = "WorktreeMergeQueueTests.unknown.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var state = WorktreeMergeQueueState(projectID: "proj")
        state.entries = [
            WorktreeMergeQueueEntry(threadID: "a", head: "a1"),
            WorktreeMergeQueueEntry(threadID: "b", head: "b1")
        ]
        state = try #require(WorktreeMergeQueuePlan.prepareRun(
            state,
            members: [tree("a"), tree("b")],
            context: context(),
            publish: true
        ))
        // Simulate relaunch while the RPC outcome is unknown.
        WorktreeMergeQueueStorage.save(state, to: defaults)
        let persisted = WorktreeMergeQueueStorage.load(projectID: "proj", from: defaults)
        let reconciled = WorktreeMergeQueuePlan.reconcile(persisted, members: [tree("a"), tree("b")], context: context())
        #expect(reconciled.state.entries.allSatisfy { $0.status.isUnknown })
        #expect(reconciled.state.inFlight.isEmpty)
        #expect(!reconciled.readyToRun)
        #expect(WorktreeMergeQueuePlan.prepareRun(reconciled.state, members: [tree("a"), tree("b")], context: context(), publish: true) == nil)
        #expect(reconciled.notices.filter { if case .unknownOutcome = $0 { return true }; return false }.count == 2)
        WorktreeMergeQueueStorage.clear(projectID: "proj", from: defaults)
        #expect(WorktreeMergeQueueStorage.load(projectID: "proj", from: defaults).entries.isEmpty)
    }

    @Test func pushSucceededButCreatingPRFailedDoesNotPushAgain() throws {
        let members = [tree("a"), tree("b"), tree("c")]
        let ctx = context()
        let initial = WorktreeMergeQueueState(projectID: "proj", entries: members.map {
            WorktreeMergeQueuePlan.entry(for: $0, context: ctx)
        })
        let started = try #require(WorktreeMergeQueuePlan.prepareRun(initial, members: members, context: ctx, publish: true))
        let response = VPWorkspaceIntegrateResponse.with {
            $0.results = [
                .with { $0.threadID = "a"; $0.step = "done"; $0.pullRequestURL = "https://example.com/pull/1" },
                .with { $0.threadID = "b"; $0.step = "pr" }
            ]
        }
        var partial = WorktreeMergeQueuePlan.apply(response: response, to: started)
        #expect(partial.entries.map(\.threadID) == ["b", "c"])
        partial.confirmNotExecuted("b")
        #expect(WorktreeMergeQueuePlan.prepareRun(partial, members: members, context: ctx, publish: true) == nil)
        partial.confirmPRHandled("b")
        #expect(partial.completed.map(\.threadID) == ["a", "b"])
        #expect(partial.entries.map(\.threadID) == ["c"])
        let next = try #require(WorktreeMergeQueuePlan.prepareRun(partial, members: members, context: ctx, publish: true))
        #expect(next.inFlight == ["c"])
        var published = task("task-a", threadID: "a", title: "A")
        published.integration = .prOpened
        #expect(WorktreeMergeQueuePlan.blocker(for: tree("a"), context: context(tasks: [published])) == .existingPR)
    }

    @Test func missingResponseNeedsExplicitReviewAndFreshInputs() throws {
        let a = tree("a")
        let ctx = context()
        let initial = WorktreeMergeQueueState(projectID: "proj", entries: [.init(threadID: "a")])
        let started = try #require(WorktreeMergeQueuePlan.prepareRun(initial, members: [a], context: ctx, publish: false))
        var unknown = WorktreeMergeQueuePlan.apply(response: VPWorkspaceIntegrateResponse(), to: started)
        #expect(unknown.entries.first?.status.isUnknown == true)
        #expect(!unknown.canSubmit)
        unknown.confirmNotExecuted("a")
        #expect(WorktreeMergeQueuePlan.prepareRun(unknown, members: [tree("a", dirty: true)], context: ctx, publish: false) == nil)
        #expect(WorktreeMergeQueuePlan.prepareRun(unknown, members: [a], context: ctx, publish: false)?.inFlight == ["a"])
    }

    @Test func batchLimitAndCompletedItemsAreCheckedBeforeSending() {
        var queue = WorktreeMergeQueueState(projectID: "proj")
        queue.entries = (1...32).map { WorktreeMergeQueueEntry(threadID: String($0)) }
        #expect(queue.canSubmit)
        queue.entries.append(.init(threadID: "33"))
        #expect(!queue.canSubmit)
        queue.entries.removeLast()
        queue.completed = [.init(threadID: "1")]
        #expect(!queue.canSubmit)
    }

    @Test func pendingPushCannotRunUntilReviewed() {
        let failure = WorktreeMergeFailure(step: "push", terminalID: "verification")
        var queue = WorktreeMergeQueueState(projectID: "proj", entries: [.init(threadID: "b", status: .failed(failure))])
        #expect(!queue.canSubmit)
        queue.confirmPRHandled("b")
        #expect(!queue.canSubmit)
        queue.confirmNotExecuted("b")
        #expect(queue.canSubmit)
    }

    @Test func failedRPCMarksUnknownAndKeepsCompletedHistory() {
        var state = WorktreeMergeQueueState(projectID: "proj")
        state.completed = [WorktreeMergeCompletedEntry(threadID: "a", head: "a1")]
        state.entries = [WorktreeMergeQueueEntry(threadID: "b", head: "b1")]
        state.inFlight = ["b"]
        let failed = WorktreeMergeQueuePlan.failRun(state, errorCode: "connection.closed")
        #expect(failed.entries.map(\.threadID) == ["b"])
        #expect(failed.entries.first?.status.isUnknown == true)
        #expect(failed.completed.map(\.threadID) == ["a"])
        #expect(failed.inFlight.isEmpty)
        #expect(failed.lastErrorCode == "connection.closed")
    }
}

@Suite struct TaskVerificationPresentationTests {
    @Test func summaryLevelsMapToConsistentAcceptanceStatuses() {
        let cases: [(VPTaskEvidenceLevel, TaskVerificationStatus)] = [
            (.hostVerified, .passed),
            (.hostVerifyFailed, .failed),
            (.turnCommands, .turnCommandsOnly),
            (.selfReport, .selfReportOnly),
            (.none, .missing),
            (.unspecified, .missing)
        ]
        for (level, expected) in cases {
            let summary = VPTaskDeliverySummary.with { $0.evidenceLevel = level }
            #expect(TaskVerificationStatus(summary: summary) == expected)
        }
    }

    @Test func commandSuccessIsNotProjectVerification() {
        let delivery = VPTaskDelivery.with {
            $0.summary = "All good"
            $0.commandEvidence = [.with { $0.command = "swift test"; $0.exitCode = 0 }]
        }
        #expect(TaskVerificationStatus(delivery: delivery) == .turnCommandsOnly)
        #expect(!TaskVerificationStatus(delivery: delivery).isVerified)
    }

    @Test func invalidatedVerificationIsExpiredEvenWithZeroExit() {
        let delivery = VPTaskDelivery.with {
            $0.hostVerification = .with { $0.exitCode = 0; $0.invalidated = true }
        }
        #expect(TaskVerificationStatus(delivery: delivery) == .expired)
        #expect(!TaskVerificationStatus(delivery: delivery).isVerified)
    }

    @Test func supersededDeliveryAndChangedCommandCannotShowGreen() {
        let summary = VPTaskDeliverySummary.with { $0.evidenceLevel = .hostVerified; $0.superseded = true }
        #expect(TaskVerificationStatus(summary: summary) == .expired)
        var delivery = VPTaskDelivery.with {
            $0.hostVerification = .with { $0.commandDigest = "old"; $0.exitCode = 0 }
        }
        #expect(TaskVerificationStatus(delivery: delivery, currentVerifyDigest: "old") == .passed)
        #expect(TaskVerificationStatus(delivery: delivery, currentVerifyDigest: "new") == .expired)
        #expect(TaskVerificationStatus(delivery: delivery, currentVerifyDigest: "") == .expired)
        delivery.superseded = true
        #expect(TaskVerificationStatus(delivery: delivery) == .expired)
    }

    @Test func deliveryDistinguishesPassedFailedAndSelfReport() {
        let passed = VPTaskDelivery.with { $0.hostVerification = .with { $0.exitCode = 0 } }
        let failed = VPTaskDelivery.with { $0.hostVerification = .with { $0.exitCode = 2 } }
        let report = VPTaskDelivery.with { $0.finalReplyText = "Done" }
        let empty = VPTaskDelivery()
        #expect(TaskVerificationStatus(delivery: passed) == .passed)
        #expect(TaskVerificationStatus(delivery: failed) == .failed)
        #expect(TaskVerificationStatus(delivery: report) == .selfReportOnly)
        #expect(TaskVerificationStatus(delivery: empty) == .missing)
    }
}
