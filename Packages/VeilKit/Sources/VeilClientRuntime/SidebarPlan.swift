import Foundation
import VeilProtocol

/// The sidebar filter shared by the Mac thread list.
public enum SidebarFilter: String, CaseIterable, Sendable {
    case all, needsYou, running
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

    public init() {}

    public init(threads: [VPThreadSummary], projects: [VPProject], query: String, filter: SidebarFilter, expandedProjects: Set<String>, searchMatches: Set<String> = [], title: (VPThreadSummary) -> String = { $0.title }) {
        let needle = query.trimmingCharacters(in: .whitespaces)
        // Team chats have a page of their own (MA-50).
        visible = threads
            .filter { !TeamPlan.isChat($0) }
            .filter { $0.pipelineTemplate.isEmpty && !$0.roleID.isEmpty && !$0.parentThreadID.isEmpty ? !needle.isEmpty || filter != .all || $0.pinned : true }
            .filter { thread in
                switch filter {
                case .all: true
                case .needsYou: thread.group == .needsYou || thread.pendingRequests > 0
                case .running: [.starting, .running, .queued, .preparing, .waitingApproval, .waitingAnswer].contains(thread.status)
                }
            }
            .filter { needle.isEmpty || searchMatches.contains($0.id) || title($0).localizedCaseInsensitiveContains(needle) || $0.branch.localizedCaseInsensitiveContains(needle) }
        // Read each sort key once. The generated getters are too slow to call from every comparison.
        let keys = visible.map { ($0.pinned ? 1 : 0, $0.createdAtMs, $0.id) }
        visible = visible.indices.sorted { keys[$0] > keys[$1] }.map { visible[$0] }

        // Group once in display order. Collapsed projects need their count,
        // but the rows themselves stay in Recent (as do removed projects).
        for project in projects { self.projects[project.id] = ProjectRows() }
        for thread in visible {
            if thread.group == .needsYou || (thread.pinned && thread.pendingRequests > 0) {
                waiting.append(thread)
                continue
            }
            let projectID = thread.projectID
            if self.projects[projectID] != nil {
                self.projects[projectID]?.count += 1
                if expandedProjects.contains(projectID) {
                    self.projects[projectID]?.rows.append(thread)
                    continue
                }
            }
            recent.append(thread)
        }
    }

    /// Recent only disappears when every matching row already has a home above it.
    public var showsRecentSection: Bool { !recent.isEmpty || visible.isEmpty }
}
