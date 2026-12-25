import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct SidebarPlanTests {
    private func project(_ id: String) -> VPProject {
        .with { $0.id = id; $0.name = id }
    }

    private func thread(_ id: String, project: String = "", group: VPThreadGroup = .inProgress, status: VPThreadStatus = .running,
                        pendingRequests: UInt32 = 0, pinned: Bool = false, title: String? = nil, createdAtMs: Int64 = 0) -> VPThreadSummary {
        .with {
            $0.id = id
            $0.projectID = project
            $0.group = group
            $0.status = status
            $0.pendingRequests = pendingRequests
            $0.pinned = pinned
            $0.title = title ?? id
            $0.createdAtMs = createdAtMs
        }
    }

    @Test func attentionRowsAreNotRepeated() {
        let waiting = thread("t", project: "p", group: .needsYou, status: .waitingApproval, pendingRequests: 1)
        let plan = SidebarPlan(threads: [waiting], projects: [project("p")], query: "", filter: .all, expandedProjects: ["p"])
        #expect(plan.waiting.map(\.id) == ["t"])
        #expect(plan.projects["p"]?.rows.isEmpty == true)
        #expect(plan.recent.isEmpty)
        #expect(!plan.showsRecentSection)
    }

    @Test func expandedProjectsOwnOrdinaryRows() {
        let ordinary = thread("t", project: "p")
        let plan = SidebarPlan(threads: [ordinary], projects: [project("p")], query: "", filter: .all, expandedProjects: ["p"])
        #expect(plan.waiting.isEmpty)
        #expect(plan.projects["p"]?.rows.map(\.id) == ["t"])
        #expect(plan.recent.isEmpty)
        #expect(!plan.showsRecentSection)
    }

    @Test func collapsedProjectsLeaveOrdinaryRowsInRecent() {
        let ordinary = thread("t", project: "p")
        let plan = SidebarPlan(threads: [ordinary], projects: [project("p")], query: "", filter: .all, expandedProjects: [])
        #expect(plan.projects["p"]?.count == 1)
        #expect(plan.projects["p"]?.rows.isEmpty == true)
        #expect(plan.recent.map(\.id) == ["t"])
        #expect(plan.showsRecentSection)
    }

    @Test func recentLimitAppliesAfterGroupingAndKeepsSelection() {
        let rows = [thread("pin", pinned: true), thread("new", createdAtMs: 3),
                    thread("middle", createdAtMs: 2), thread("old", createdAtMs: 1),
                    thread("waiting", group: .needsYou), thread("expanded", project: "p")]
        func plan(_ limit: Int) -> SidebarPlan {
            SidebarPlan(threads: rows, projects: [project("p")], query: "", filter: .all,
                        expandedProjects: ["p"], recentLimit: limit, selectedThread: "old")
        }
        let first = plan(2)
        #expect(first.recentCount == 4)
        #expect(first.recent.map(\.id) == ["pin", "old"])
        #expect(first.visible.count == rows.count)
        #expect(first.waiting.map(\.id) == ["waiting"])
        #expect(first.projects["p"]?.rows.map(\.id) == ["expanded"])
        #expect(plan(4).recent.map(\.id) == ["pin", "new", "middle", "old"])
    }

    @Test func expandedProjectsPageIndependentlyWithoutLeakingIntoRecent() {
        let rows = ["a", "b", "c"].flatMap { id in
            (1...4).map { thread("\(id)\($0)", project: id, createdAtMs: Int64($0)) }
        }
        let plan = SidebarPlan(threads: rows, projects: [project("a"), project("b"), project("c")],
                               query: "", filter: .all, expandedProjects: ["a", "b"], recentLimit: 2,
                               projectLimit: 2, projectLimits: ["a": 4], selectedThread: "b1")
        #expect(plan.projects["a"]?.rows.map(\.id) == ["a4", "a3", "a2", "a1"])
        #expect(plan.projects["b"]?.rows.map(\.id) == ["b4", "b1"])
        #expect(plan.projects["b"]?.count == 4)
        #expect(plan.recentCount == 4)
        #expect(plan.recent.map(\.id) == ["c4", "c3"])
    }

    @Test func scratchRowsStayInRecent() {
        let scratch = thread("scratch")
        let plan = SidebarPlan(threads: [scratch], projects: [project("p")], query: "", filter: .all, expandedProjects: ["p"])
        #expect(plan.projects["p"]?.rows.isEmpty == true)
        #expect(plan.recent.map(\.id) == ["scratch"])
    }

    @Test func searchCanUseTheDisplayedTitle() {
        let untitled = thread("t", title: "")
        let plan = SidebarPlan(threads: [untitled], projects: [], query: "untitled", filter: .all, expandedProjects: []) { thread in
            thread.title.isEmpty ? "Untitled" : thread.title
        }
        #expect(plan.visible.map(\.id) == ["t"])
    }

    @Test func mixedProjectRowsKeepOrderCountsAndSearchMatches() {
        let rows = [
            thread("old", project: "a", createdAtMs: 1),
            thread("wait", project: "b", group: .needsYou),
            thread("missing", project: "removed", createdAtMs: 4),
            thread("collapsed", project: "b", createdAtMs: 3),
            thread("pin", project: "a", pinned: true),
            thread("request", project: "a", pendingRequests: 1, pinned: true),
            thread("new", project: "a", createdAtMs: 5)
        ]
        let plan = SidebarPlan(threads: rows, projects: [project("a"), project("b"), project("c")],
                               query: "body", filter: .all, expandedProjects: ["a", "removed"],
                               searchMatches: Set(rows.map(\.id)))
        #expect(plan.waiting.map(\.id) == ["request", "wait"])
        #expect(plan.projects["a"]?.count == 3)
        #expect(plan.projects["a"]?.rows.map(\.id) == ["pin", "new", "old"])
        #expect(plan.projects["b"]?.count == 1)
        #expect(plan.projects["b"]?.rows.isEmpty == true)
        #expect(plan.projects["c"]?.count == 0)
        #expect(plan.recent.map(\.id) == ["missing", "collapsed"])
    }

    @Test func activityDoesNotMoveRows() {
        var busy = thread("busy", createdAtMs: 1)
        busy.updatedAtMs = 9
        let plan = SidebarPlan(threads: [busy, thread("new", createdAtMs: 2)], projects: [], query: "", filter: .all, expandedProjects: [])
        #expect(plan.recent.map(\.id) == ["new", "busy"])
    }
}
