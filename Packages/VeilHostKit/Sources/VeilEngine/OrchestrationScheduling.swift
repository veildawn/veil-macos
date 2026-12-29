import Foundation
import VeilProtocol

extension EngineState {
    /// Reorder only slots already belonging to workers of the same root.
    /// The assigned instance, role, permissions and other threads' FIFO order stay fixed.
    func balancedQueue(_ fifo: [(ThreadID, TurnRecord)]) -> [(ThreadID, TurnRecord)] {
        guard fifo.count > 1 else { return fifo }
        var groups: [ThreadID: [Int]] = [:]
        for (index, candidate) in fifo.enumerated() {
            if let root = orchestrationRoot(candidate.0), root != candidate.0 {
                groups[root, default: []].append(index)
            }
        }
        guard groups.values.contains(where: { $0.count > 1 }) else { return fifo }
        let active = turns.values.filter { $0.status.isActive }
        let load = Dictionary(grouping: active, by: { $0.selection.instance }).mapValues(\.count)
        var result = fifo
        for slots in groups.values where slots.count > 1 {
            let ordered = slots.sorted { a, b in
                (load[fifo[a].1.selection.instance, default: 0], a) <
                (load[fifo[b].1.selection.instance, default: 0], b)
            }
            for (index, source) in zip(slots, ordered) { result[index] = fifo[source] }
        }
        return result
    }

    func dependencyWait(_ job: Delegation) -> String? {
        var pending = false
        for ref in job.dependencies {
            guard let row = threads[ref], let predecessor = row.delegation,
                  !predecessor.cancelled else { return "dependencyFailed" }
            if !predecessor.returned { pending = true; continue }
            guard let id = row.lastTurnID, let last = turns[id], last.status == .completed,
                  last.rolledBack != true, !row.workspace.isGit || last.checkpointAfter != nil
            else { return "dependencyFailed" }
        }
        return pending ? "dependency" : nil
    }

    func workerWait(_ id: ThreadID) -> String? {
        guard let row = threads[id], let job = row.delegation, !job.returned,
              let root = orchestrationRoot(id) else { return nil }
        if let reason = dependencyWait(job) { return reason }
        guard !job.role.readOnly, let path = row.workspace.path else { return nil }
        // A worker may delegate to its own descendants. Serialize only independent writers.
        return threads.values.contains { other in
            guard other.id != id, other.activeTurnID != nil || other.settlingTurnID != nil,
                  other.delegation?.role.readOnly == false, other.workspace.path == path,
                  orchestrationRoot(other.id) == root else { return false }
            return !ancestor(id, of: other.id) && !ancestor(other.id, of: id)
        } ? "workspace" : nil
    }

    private func ancestor(_ parent: ThreadID, of child: ThreadID) -> Bool {
        var cursor = child
        for _ in 0..<8 {
            guard let next = threads[cursor]?.delegation?.parent else { break }
            if next == parent { return true }
            cursor = next
        }
        return false
    }

    package func queueReason(_ id: ThreadID) -> String {
        guard let row = threads[id] else { return "" }
        if let last = row.lastTurnID, turns[last]?.error?.args["reason"] == "dependencyFailed" { return "dependencyFailed" }
        guard row.activeTurnID == nil, !row.queuedTurnIDs.isEmpty else { return "" }
        if let reason = workerWait(id) { return reason }
        if !hasOrchestrationSlot(id) { return "parallelism" }
        return "queued"
    }
}

extension DecisionContext {
    /// Fail closed before provider dispatch, including transitive dependents. Each
    /// pass drains at least one queue and its failure goes through normal delivery.
    mutating func failBlockedDependents() -> Bool {
        let blocked = state.threads.values.filter { row in
            guard let job = row.delegation, !job.returned, !job.dependencies.isEmpty,
                  row.activeTurnID == nil, !row.queuedTurnIDs.isEmpty else { return false }
            return state.dependencyWait(job) == "dependencyFailed"
        }.sorted { $0.id < $1.id }
        for var row in blocked {
            for id in row.queuedTurnIDs {
                guard var turn = state.turns[id] else { continue }
                turn.status = .failed
                turn.completedAt = now
                turn.pendingInput = []
                turn.error = DomainError(VPErrorCode.threadCannotRun, ["reason": "dependencyFailed"])
                put(turn)
            }
            row.lastTurnID = row.queuedTurnIDs.last
            row.queuedTurnIDs = []
            put(row)
        }
        if !blocked.isEmpty { scheduleAfterSettlement = true }
        return !blocked.isEmpty
    }
}
