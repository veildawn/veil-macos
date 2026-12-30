import Foundation
import VeilProtocol

extension EngineState {
    fileprivate func canSchedule(_ thread: ThreadRecord) -> Bool {
        thread.lifecycle != .archived && thread.lifecycle != .done && !thread.queuedTurnIDs.isEmpty
            && thread.activeTurnID == nil && thread.settlingTurnID == nil && thread.workspace.isReady
            && !waitsForReset(thread)
    }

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
    /// Starts queued turns, oldest first, within the concurrency limits (MA-01).
    mutating func schedule() {
        // THR-13 / §8.7: queued user messages take priority over an unstarted
        // compaction turn ahead of them — drop leading compaction turns so
        // the real message starts without wasting a maintenance round.
        for threadID in state.threads.keys.sorted() {
            discardStaleAutomation(threadID)
            guard var thread = state.threads[threadID],
                  state.canSchedule(thread),
                  thread.queuedTurnIDs.contains(where: { state.turns[$0]?.compaction == false }) else { continue }
            var changed = false
            while let firstID = thread.queuedTurnIDs.first,
                  var firstTurn = state.turns[firstID],
                  firstTurn.compaction {
                thread.queuedTurnIDs.removeFirst()
                firstTurn.status = .interrupted
                firstTurn.completedAt = now
                firstTurn.pendingInput = []
                put(firstTurn)
                preserveSyncAcrossUnrunCompaction(in: thread, turn: firstTurn)
                if let handoffID = firstTurn.handoffItemID, var item = state.items[handoffID], item.status == .inProgress {
                    item.status = .interrupted
                    item.updatedAt = now
                    put(item)
                }
                changed = true
            }
            if changed { put(thread) }
        }
        let candidates = state.threads.values
            .filter(state.canSchedule)
            .compactMap { thread in state.turns[thread.queuedTurnIDs[0]].map { (thread.id, $0) } }
            .sorted { ($0.1.queuedAt, $0.1.id) < ($1.1.queuedAt, $1.1.id) }
        for (threadID, turn) in state.balancedQueue(candidates) {
            guard state.activeTurnCount < config.globalConcurrency else { break }
            if let projectID = state.threads[threadID]?.projectID, state.activeTurnCount(projectID: projectID) >= config.perProjectConcurrency { continue }
            guard state.workerWait(threadID) == nil, state.hasOrchestrationSlot(threadID), roleSlotAvailable(turn) else { continue }
            start(threadID, turn.id)
            startOrchestrationClock(threadID, turn: turn.id)
        }
    }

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
