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
    func balancedQueue(_ fifo: [(ThreadID, TurnRecord)], active: [TurnRecord]) -> [(ThreadID, TurnRecord)] {
        guard fifo.count > 1 else { return fifo }
        var groups: [ThreadID: [Int]] = [:]
        for (index, candidate) in fifo.enumerated() {
            if let root = orchestrationRoot(candidate.0), root != candidate.0 {
                groups[root, default: []].append(index)
            }
        }
        guard groups.values.contains(where: { $0.count > 1 }) else { return fifo }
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

    package func hasCompletedResult(_ ref: ThreadID) -> Bool {
        guard let child = threads[ref], let job = child.delegation, job.returned, !job.cancelled,
              let id = job.returnedTurnID ?? child.lastTurnID, let turn = turns[id],
              turn.threadID == ref, turn.status == .completed, turn.rolledBack != true else { return false }
        return !child.workspace.isGit || turn.checkpointAfter != nil
    }

    func dependencyWait(_ job: Delegation) -> String? {
        var pending = false
        for ref in job.dependencies {
            guard let row = threads[ref], let predecessor = row.delegation,
                  !predecessor.cancelled else { return "dependencyFailed" }
            if !predecessor.returned { pending = true; continue }
            guard predecessor.returnedTurnID == nil || predecessor.returnedTurnID == row.lastTurnID,
                  hasCompletedResult(ref)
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
        return busyThreadIDs.contains { otherID in
            guard otherID != id, let other = threads[otherID],
                  other.delegation?.role.readOnly == false, other.workspace.path == path,
                  orchestrationRoot(other.id) == root else { return false }
            return !ancestor(id, of: other.id) && !ancestor(other.id, of: id)
        } ? "workspace" : nil
    }

    /// An all-read-only batch needs one synthesis. A successful prerequisite
    /// also has a consumer already scheduled. Keep the references in the queue
    /// without taking a turn slot. Never hold back failures or user messages.
    func collectingResults(_ parent: ThreadRecord, _ turn: TurnRecord) -> Bool {
        guard parent.queuedTurnIDs.count == 1, automaticNotice(turn.id) == "role.returned",
              orchestrationRoot(parent.id) != nil, let first = turn.pendingInput.first?.threadRefs.first,
              let source = threads[first]?.delegation?.source else { return false }
        var readOnly = true
        var returned = Set<ThreadID>()
        for input in turn.pendingInput {
            guard let ref = input.threadRefs.first, let job = threads[ref]?.delegation,
                  job.source == source, hasCompletedResult(ref) else { return false }
            returned.insert(ref)
            readOnly = readOnly && job.role.readOnly
        }
        var pending = false, downstream = false
        for id in pendingChildren(of: parent.id) {
            guard let child = threads[id], let job = child.delegation, job.source == source else { continue }
            guard job.limitRequest == nil, instances[job.role.selection.instance]?.state.isRunnable == true,
                  child.queuedTurnIDs.first.flatMap({ turns[$0]?.blockedBy }) == nil else { return false }
            pending = true
            readOnly = readOnly && job.role.readOnly
            downstream = downstream || !returned.isDisjoint(with: job.dependencies)
        }
        return pending && (readOnly || downstream)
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
        if !row.workspace.isReady { return "preparing" }
        if waitsForReset(row) { return "rateLimit" }
        let active = activeTurns
        if !hasOrchestrationSlot(id, active: active) { return "parallelism" }
        if let next = row.queuedTurnIDs.first.flatMap({ turns[$0] }),
           !roleSlotAvailable(next, active: active) { return "roleLimit" }
        if let project = row.projectID,
           active.count(where: { threads[$0.threadID]?.projectID == project }) >= config.perProjectConcurrency { return "projectLimit" }
        if active.count >= config.globalConcurrency { return "hostLimit" }
        return "queued"
    }
}

extension DecisionContext {
    /// Queue housekeeping still runs when every provider slot is occupied.
    private mutating func prepareQueuedThreads() {
        for threadID in state.queuedThreadIDs.sorted() {
            discardStaleAutomation(threadID)
            guard var thread = state.threads[threadID], let head = thread.queuedTurnIDs.first else { continue }
            if let job = thread.delegation, let effect = job.deferredWorkspace, !job.returned,
               state.dependencyWait(job) == nil {
                thread.delegation?.deferredWorkspace = nil
                put(thread)
                enqueue(.prepareWorkspace(effect), lane: threadID)
                continue
            }
            // THR-13: user messages take priority over unstarted compactions.
            guard state.turns[head]?.compaction == true, state.canSchedule(thread),
                  thread.queuedTurnIDs.dropFirst().contains(where: { state.turns[$0]?.compaction == false }) else { continue }
            while let firstID = thread.queuedTurnIDs.first,
                  var firstTurn = state.turns[firstID],
                  firstTurn.compaction {
                thread.queuedTurnIDs.removeFirst()
                firstTurn.status = .interrupted
                firstTurn.completedAt = now
                firstTurn.pendingInput = []
                put(firstTurn)
                if let handoffID = firstTurn.handoffItemID, var item = state.items[handoffID], item.status == .inProgress {
                    item.status = .interrupted
                    item.updatedAt = now
                    put(item)
                }
            }
            put(thread)
        }
    }

    /// Starts queued turns, oldest first, within the concurrency limits (MA-01).
    mutating func schedule() {
        guard !state.queuedThreadIDs.isEmpty else { return }
        prepareQueuedThreads()
        var active = state.activeTurns
        guard active.count < config.globalConcurrency else { return }
        let candidates = state.queuedThreadIDs.compactMap { id -> (ThreadID, TurnRecord)? in
            guard let thread = state.threads[id], state.canSchedule(thread),
                  let turn = state.turns[thread.queuedTurnIDs[0]] else { return nil }
            return (id, turn)
        }.sorted { ($0.1.queuedAt, $0.1.id) < ($1.1.queuedAt, $1.1.id) }
        for (threadID, turn) in state.balancedQueue(candidates, active: active) {
            guard active.count < config.globalConcurrency else { break }
            guard let thread = state.threads[threadID], !state.collectingResults(thread, turn) else { continue }
            if let projectID = thread.projectID,
               active.count(where: { state.threads[$0.threadID]?.projectID == projectID }) >= config.perProjectConcurrency { continue }
            guard state.workerWait(threadID) == nil, state.hasOrchestrationSlot(threadID, active: active),
                  state.roleSlotAvailable(turn, active: active) else { continue }
            start(threadID, turn.id)
            guard let started = state.turns[turn.id], started.status.isActive else { continue }
            active.append(started)
            startOrchestrationClock(threadID, turn: turn.id)
        }
    }

    /// Fail closed before provider dispatch, including transitive dependents. Each
    /// pass drains at least one queue and its failure goes through normal delivery.
    mutating func failBlockedDependents() -> Bool {
        let blocked = state.pendingWorkerIDs.compactMap { id -> ThreadRecord? in
            guard let row = state.threads[id], let job = row.delegation, !job.dependencies.isEmpty,
                  row.activeTurnID == nil, !row.queuedTurnIDs.isEmpty,
                  state.dependencyWait(job) == "dependencyFailed" else { return nil }
            return row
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
            if row.delegation?.deferredWorkspace != nil {
                row.delegation?.deferredWorkspace = nil
                row.workspace = .failed(.init(VPErrorCode.threadCannotRun, ["reason": "dependencyFailed"]))
            }
            put(row)
        }
        if !blocked.isEmpty { scheduleAfterSettlement = true }
        return !blocked.isEmpty
    }
}
