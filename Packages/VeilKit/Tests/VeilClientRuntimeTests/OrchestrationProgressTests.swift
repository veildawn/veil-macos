import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite @MainActor struct OrchestrationProgressClientTests {
    @Test func panelRequiresAnOrdinaryOrchestratedRootAndCoexistsWithTheReviewPane() {
        var thread = VPThreadSummary()
        #expect(!thread.supportsProgressPanel)
        thread.workMode = .orchestrated
        #expect(thread.supportsProgressPanel)
        let delivery = VPItem.with { $0.kind = .notice; $0.notice.code = "role.returned" }
        #expect(thread.isDeliveryNotice(delivery))
        #expect(!thread.isDeliveryNotice(.with { $0.kind = .userMessage; $0.text = "role.returned" }))
        #expect(!thread.isDeliveryNotice(.with { $0.kind = .notice; $0.notice.code = "orchestration.continue" }))
        thread.parentThreadID = "parent"
        #expect(!thread.supportsProgressPanel)
        #expect(!thread.isDeliveryNotice(delivery))
        thread.parentThreadID = ""
        thread.pipelineTemplate = "pipeline"
        #expect(!thread.supportsProgressPanel)
        thread.pipelineTemplate = ""
        thread.chatKind = .group
        #expect(!thread.supportsProgressPanel)

        var panes = ThreadRightPanes()
        panes.setPane(.tools, for: "lead")
        panes.toggleExpanded(for: "lead")
        panes.togglePane(.orchestration, for: "lead")
        #expect(panes.pane(for: "lead") == .orchestration && !panes.isExpanded(for: "lead"))
        #expect(panes.pane(for: "child") == nil)
        panes.toggleExpanded(for: "lead")
        #expect(!panes.isExpanded(for: "lead"))
        panes.togglePane(.orchestration, for: "lead")
        #expect(panes.pane(for: "lead") == nil)
    }

    @Test func taskFiltersPreserveOrderResolveDependenciesAndHonorDelivery() {
        let completed = VPOrchestrationNode.with {
            $0.thread.id = "a"; $0.thread.title = "Inspect the API"; $0.thread.status = .running
            $0.outcome = "completed"; $0.reopened = true
        }
        let next = VPOrchestrationNode.with {
            $0.thread.id = "b"; $0.thread.roleID = "verify"; $0.thread.status = .queued
            $0.dependsOn = ["a", "missing"]; $0.waitingReason = "parallelism"
        }
        let failed = VPOrchestrationNode.with {
            $0.thread.id = "c"; $0.thread.status = .idle; $0.waitingReason = "dependencyFailed"
            $0.outcome = "failed"
        }
        let active = VPOrchestrationNode.with { $0.thread.id = "d"; $0.thread.status = .running }
        let attention = VPOrchestrationNode.with { $0.thread.id = "e"; $0.thread.status = .waitingAnswer }
        let stopped = VPOrchestrationNode.with { $0.thread.id = "f"; $0.outcome = "cancelled" }
        let model = OrchestrationTasks([completed, next, failed, active, attention, stopped])
        #expect(model["a"] == completed && model["missing"] == nil)
        #expect(model.counts == [.attention: 2, .waiting: 1, .running: 1, .completed: 1, .cancelled: 1])
        #expect(model.pendingIDs == ["b", "d", "e"])
        #expect(model.matching("  api ", status: nil) == [completed, next])
        #expect(model.matching("VERIFY", status: .waiting) == [next])
        #expect(model.matching("验证", status: .waiting, roleName: { $0 == "verify" ? "测试与验证" : $0 }) == [next])
        #expect(model.matching("", status: .attention) == [failed, attention])
        #expect(model.matching("   ", status: .completed) == [completed])
        #expect(model.matching("api", status: .running).isEmpty)
    }

    @Test func aFollowUpOnlyFillsAnEmptyComposer() throws {
        let draft = ThreadDraftModel()
        draft.roleID = "review"
        #expect(!draft.prepareFollowUp("continue") && draft.text.isEmpty && draft.roleID == "review")
        draft.clear()
        draft.route = .with { $0.instanceID = "other" }
        #expect(!draft.prepareFollowUp("continue") && draft.route?.instanceID == "other")
        draft.clear()
        draft.saved = [.init()]
        #expect(!draft.prepareFollowUp("continue") && draft.text.isEmpty)
        draft.saved = []
        #expect(draft.prepareFollowUp("continue") && draft.text == "continue" && draft.pending == nil)
        #expect(!draft.prepareFollowUp("replace") && draft.text == "continue")
        _ = try #require(draft.beginSend(threadID: "thread", delivery: .queue))
        #expect(draft.text.isEmpty && !draft.prepareFollowUp("continue"))
    }

    private func page(_ ids: [UInt32], hasEarlier: Bool = true) -> VPThreadProgress {
        VPThreadProgress.with { value in
            value.history = ids.map { index in .with { $0.ordinal = 7; $0.index = index; $0.turnID = "t" } }
            if hasEarlier, let last = ids.last {
                value.nextHistory = .with { $0.ordinal = 7; $0.index = last }
            }
        }
    }

    @Test func olderHistorySurvivesSmallRefreshesButCannotBridgeAGapOrRollback() throws {
        var history = DecisionHistory()
        history.update(page([5, 4]))
        let before = try #require(history.next)
        history.append(page([3, 2]), before: before)
        history.append(page([3, 2]), before: before)
        history.update(page([6, 5]))
        #expect(history.events.map(\.index) == [6, 5, 4, 3, 2])
        #expect(history.next?.index == 2)
        history.update(page([10, 9]))
        #expect(history.events.map(\.index) == [10, 9])
        #expect(history.next?.index == 9)
        history.update(page([1, 0], hasEarlier: false))
        #expect(history.events.map(\.index) == [1, 0] && history.next == nil)
    }

    @Test func liveHistoryStaysBoundedAndCanResumeFromTheLastVisibleEvent() throws {
        var history = DecisionHistory()
        func feed(_ top: UInt32) -> VPThreadProgress {
            page((0..<60).map { top - UInt32($0) })
        }
        history.update(feed(100))
        for top: UInt32 in 101...1100 { history.update(feed(top)) }
        #expect(history.events.count == 120)
        #expect(history.events.first?.index == 1100 && history.events.last?.index == 981)
        let cursor = try #require(history.next)
        #expect(cursor.ordinal == 7 && cursor.index == 981)
        history.append(feed(980), before: cursor)
        #expect(history.events.map(\.index) == Array((921...1100).reversed()).map(UInt32.init))
        for top: UInt32 in 1101...1300 { history.update(feed(top)) }
        #expect(history.events.count == 180 && history.next?.index == 1121)
        // A disjoint head starts over, including the budget for manually loaded pages.
        for top: UInt32 in 2001...2101 { history.update(feed(top)) }
        #expect(history.events.count == 120 && history.next?.index == 1982)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < end else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func streamingChangesProduceOneTrailingReadAndHistoryIsFetchedOnDemand() async throws {
        let monitor = ThreadProgressMonitor()
        var calls: [VPThreadProgressRequest] = []
        var depth = 0
        var maxDepth = 0
        let observing = Task { @MainActor in
            await monitor.observe(threadID: "lead", interval: .milliseconds(2)) { request in
                calls.append(request)
                depth += 1
                maxDepth = max(depth, maxDepth)
                defer { depth -= 1 }
                if calls.count == 1 {
                    for _ in 0..<500 { monitor.refresh() }
                }
                try await Task.sleep(for: .milliseconds(5))
                if request.hasBefore { return page([1, 0], hasEarlier: false) }
                var result = request.historyLimit == 0 ? VPThreadProgress() : page([3, 2])
                result.phase = "waiting"
                result.seconds = UInt32(calls.count)
                return result
            }
        }
        defer { observing.cancel() }
        try await waitUntil { monitor.snapshot?.seconds == 2 }
        #expect(calls.count == 2 && calls.allSatisfy { $0.historyLimit == 0 && $0.hasHistoryLimit })
        monitor.showHistory(true)
        try await waitUntil { monitor.history.events.count == 2 }
        monitor.loadMore()
        monitor.loadMore()
        try await waitUntil { monitor.history.events.count == 4 }
        #expect(calls.count == 4 && calls[2].historyLimit == 60 && calls[3].before.index == 2)
        #expect(monitor.snapshot?.phase == "waiting" && monitor.snapshot?.seconds == 3)
        #expect(maxDepth == 1 && !monitor.loadingMore)
        observing.cancel()
        await observing.value
        monitor.refresh()
        #expect(calls.count == 4)
    }

    @Test func completedWorkForPreviousGoalsLoadsOnlyOnDemand() async throws {
        let monitor = ThreadProgressMonitor()
        let prior = VPOrchestrationNode.with {
            $0.thread.id = "old"; $0.depth = 1; $0.outcome = "completed"; $0.earlierGoal = true
        }
        let active = VPOrchestrationNode.with {
            $0.thread.id = "new"; $0.depth = 1; $0.thread.status = .running
        }
        var calls: [Bool] = []
        let reader = Task { @MainActor in
            await monitor.observe(threadID: "lead", interval: .zero) { request in
                calls.append(request.currentGoalOnly)
                return .with {
                    $0.earlierTasks = true
                    $0.nodes = request.currentGoalOnly ? [active] : [prior, active]
                    $0.children = $0.nodes.map(\.thread)
                }
            }
        }
        defer { reader.cancel() }
        try await waitUntil { monitor.snapshot != nil }
        #expect(monitor.tasks.nodes == [active] && monitor.allTasks == nil)
        monitor.showEarlierTasks(true)
        try await waitUntil { monitor.allTasks?.nodes.count == 2 }
        #expect(monitor.tasks.nodes == [active] && monitor.tasks.pendingIDs == ["new"])
        #expect(monitor.allTasks?.counts[.completed] == 1)
        #expect(monitor.snapshot?.nodes == [active])
        #expect(monitor.snapshot?.children == [active.thread])
        monitor.showEarlierTasks(false)
        monitor.showHistory(true)
        try await waitUntil { !monitor.loadingHistory }
        #expect(monitor.allTasks == nil && monitor.snapshot?.nodes == [active])
        #expect(calls == [true, false, true])
    }

    @Test func leavingPreviousTasksDoesNotRefetchOrRetainAnInflightPage() async throws {
        let monitor = ThreadProgressMonitor()
        var calls = 0
        let reader = Task { @MainActor in
            await monitor.observe(threadID: "lead", interval: .zero) { request in
                calls += 1
                if !request.currentGoalOnly {
                    monitor.showEarlierTasks(false)
                    return .with {
                        $0.seconds = 1
                        $0.earlierTasks = true
                        $0.nodes = [.with { $0.thread.id = "past"; $0.earlierGoal = true }]
                        $0.children = $0.nodes.map(\.thread)
                    }
                }
                return .with { $0.earlierTasks = true }
            }
        }
        defer { reader.cancel() }
        try await waitUntil { monitor.snapshot?.earlierTasks == true }
        monitor.showEarlierTasks(true)
        try await waitUntil { monitor.snapshot?.seconds == 1 }
        #expect(calls == 2 && monitor.snapshot?.nodes == [] && monitor.allTasks == nil)
        #expect(monitor.snapshot?.children.isEmpty == true)
    }

    @Test func shellOnlyInvalidatesNewerUnfinishedWork() {
        let tasks = OrchestrationTasks([
            .with { $0.thread.id = "new"; $0.thread.updatedAtMs = 40 },
            .with { $0.thread.id = "done"; $0.thread.updatedAtMs = 20; $0.outcome = "completed" },
            .with { $0.thread.id = "unknown" }
        ])
        #expect(tasks.newerPendingUpdates { ["new": 40, "done": 41][$0] }.isEmpty)
        #expect(tasks.newerPendingUpdates { ["new": 39, "done": 42][$0] }.isEmpty)
        #expect(tasks.newerPendingUpdates { ["new": 51, "done": 65][$0] } == ["new": 51])
    }

    @Test func offlineHistoryDoesNotQueueAPageBeforeReconnect() async throws {
        let monitor = ThreadProgressMonitor()
        monitor.showHistory(true)
        #expect(!monitor.loadingHistory)
        let reader = Task { @MainActor in
            await monitor.observe(threadID: "a", interval: .zero) { request in
                #expect(request.historyLimit == 60 && !request.hasBefore)
                return page([3, 2])
            }
        }
        try await waitUntil { monitor.history.next != nil }
        reader.cancel()
        await reader.value
        monitor.loadMore()
        #expect(!monitor.loadingMore && monitor.history.next?.index == 2)
        let reconnect = Task { @MainActor in
            await monitor.observe(threadID: "a", interval: .zero) { request in
                #expect(request.historyLimit == 60 && !request.hasBefore)
                return page([4, 3])
            }
        }
        defer { reconnect.cancel() }
        try await waitUntil { monitor.history.events.first?.index == 4 }
        #expect(!monitor.loadingHistory && !monitor.loadingMore)
    }

    @Test func lastSuccessfulSnapshotSurvivesFailureAndReconnect() async throws {
        let monitor = ThreadProgressMonitor()
        var call = 0
        let reader = Task { @MainActor in
            await monitor.observe(threadID: "a", interval: .zero) { _ in
                call += 1
                if call == 2 { throw URLError(.timedOut) }
                return .with { $0.phase = "running" }
            }
        }
        defer { reader.cancel() }
        try await waitUntil { monitor.snapshot != nil }
        monitor.refresh()
        try await waitUntil { monitor.failure != nil }
        #expect(monitor.snapshot?.phase == "running")
        reader.cancel()
        await reader.value
        let restarted = Task { @MainActor in
            await monitor.observe(threadID: "a", interval: .zero) { _ in .with { $0.phase = "verified" } }
        }
        defer { restarted.cancel() }
        try await waitUntil { monitor.snapshot?.phase == "verified" }
        #expect(monitor.failure == nil)
    }
}
