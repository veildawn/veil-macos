import Foundation
import VeilProtocol

/// The sidebar filter shared by the Mac thread list.
public enum SidebarFilter: String, CaseIterable, Sendable {
    case all, needsYou, running

    func includes(_ thread: VPThreadSummary) -> Bool {
        switch self {
        case .all: true
        case .needsYou: thread.group == .needsYou || thread.pendingRequests > 0
        case .running: [.starting, .running, .queued, .preparing, .waitingApproval, .waitingAnswer].contains(thread.status)
        }
    }
}

extension VPThreadSummary {
    var isHiddenSidebarChild: Bool {
        pipelineTemplate.isEmpty && !roleID.isEmpty && !parentThreadID.isEmpty && !pinned
    }

    var isSidebarWaiting: Bool { group == .needsYou || (pinned && pendingRequests > 0) }
}

/// The thread rows of the Mac sidebar. Attention rows take priority; rows in
/// expanded projects come next; everything else remains in Recent, so one
/// thread never appears in two sections at once.
public struct SidebarPlan: Sendable, Equatable {
    public var visible: [VPThreadSummary] = []
    public var waiting: [VPThreadSummary] = []

    public struct ProjectRows: Sendable, Equatable {
        public var count = 0
        public var rows: [VPThreadSummary] = []

        public init() {}

        public init(count: Int, rows: [VPThreadSummary]) {
            self.count = count
            self.rows = rows
        }
    }

    public var projects: [String: ProjectRows] = [:]
    public var recent: [VPThreadSummary] = []

    public private(set) var recentCount = 0

    public init() {}

    public init(threads: [VPThreadSummary], projects: [VPProject], query: String, filter: SidebarFilter,
                expandedProjects: Set<String>, searchMatches: Set<String> = [], recentLimit: Int = .max,
                projectLimit: Int = .max, projectLimits: [String: Int] = [:], selectedThread: String? = nil,
                title: (VPThreadSummary) -> String = { $0.title }) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Team chats have a page of their own (MA-50).
        visible = threads.filter { thread in
            !TeamPlan.isChat(thread) && filter.includes(thread)
                && (!needle.isEmpty || filter != .all || !thread.isHiddenSidebarChild)
                && (needle.isEmpty || searchMatches.contains(thread.id) || title(thread).localizedCaseInsensitiveContains(needle)
                    || thread.branch.localizedCaseInsensitiveContains(needle))
        }
        // Read each sort key once. The generated getters are too slow to call from every comparison.
        let keys = visible.map { ($0.pinned ? 1 : 0, $0.createdAtMs, $0.id) }
        visible = visible.indices.sorted { keys[$0] > keys[$1] }.map { visible[$0] }

        func include(_ thread: VPThreadSummary, in rows: inout [VPThreadSummary], limit: Int) {
            if rows.count < limit {
                rows.append(thread)
            } else if limit > 0, thread.id == selectedThread {
                // Keep a selection opened via search visible within the page budget.
                rows[limit - 1] = thread
            }
        }

        // Group once in display order. Collapsed projects need their count,
        // but the rows themselves stay in Recent (as do removed projects).
        for project in projects { self.projects[project.id] = ProjectRows() }
        for thread in visible {
            if thread.isSidebarWaiting {
                waiting.append(thread)
                continue
            }
            let projectID = thread.projectID
            if self.projects[projectID] != nil {
                self.projects[projectID]?.count += 1
                if expandedProjects.contains(projectID) {
                    let limit = projectLimits[projectID] ?? projectLimit
                    include(thread, in: &self.projects[projectID, default: ProjectRows()].rows, limit: limit)
                    continue
                }
            }
            recentCount += 1
            include(thread, in: &recent, limit: recentLimit)
        }
    }

    /// Recent only disappears when every matching row already has a home above it.
    public var showsRecentSection: Bool { recentCount > 0 || visible.isEmpty }
}
