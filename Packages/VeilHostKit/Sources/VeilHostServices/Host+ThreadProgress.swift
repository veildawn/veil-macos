import Foundation
import VeilEngine
import VeilProtocol

extension HostContext {
    func threadProgress(_ raw: String, historyLimit: UInt32 = 60,
                        before: VPThreadDecisionCursor? = nil, currentGoalOnly: Bool = false) async throws -> VPThreadProgress {
        let id: ThreadID = try Self.id(raw, "thread_id")
        let (row, nodes, cold, earlierTasks) = await processor.read { state in
            let row = state.threads[id]
            let goal = row?.orchestration?.goalItemID
            var earlierTasks = false
            var nodes: [VPOrchestrationNode] = []
            var cold: [Int: TurnID] = [:]
            func visit(_ parent: ThreadID, _ depth: UInt32, earlier: Bool = false) {
                guard depth <= 8 else { return }
                let rows = state.childThreads(of: parent)
                    .filter { child in
                        guard let job = child.delegation, job.managed != true else { return false }
                        // Pending work still consumes slots and may require an approval.
                        if depth == 1 && job.returned && job.goalItemID != goal {
                            earlierTasks = true
                            return !currentGoalOnly
                        }
                        return true
                    }
                    .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
                for child in rows {
                    guard let job = child.delegation else { continue }
                    var node = VPOrchestrationNode()
                    node.thread = VPMap.thread(child, instances: state.instances)
                    node.depth = depth
                    node.earlierGoal = earlier || (depth == 1 && job.returned && job.goalItemID != goal)
                    node.dependsOn = job.dependencies.map(\.rawValue)
                    node.waitingReason = job.returned ? "" : state.queueReason(child.id)
                    node.sourceTurnID = job.source.rawValue
                    let latest = child.activeTurnID ?? child.queuedTurnIDs.first ?? child.lastTurnID
                    let delivery = job.returnedTurnID ?? latest
                    node.turnID = delivery?.rawValue ?? ""
                    node.reopened = delivery != latest
                    if job.cancelled {
                        node.outcome = "cancelled"
                    } else if job.returned, let delivery {
                        if let turn = state.turns[delivery] {
                            Self.applyDelivery(turn, to: &node)
                        } else {
                            cold[nodes.count] = delivery
                        }
                    } else {
                        node.checkpoint = child.lastCheckpoint ?? ""
                    }
                    nodes.append(node)
                    visit(child.id, depth + 1, earlier: node.earlierGoal)
                }
            }
            if before == nil, row?.supportsOrchestration == true { visit(id, 1) }
            return (row, nodes, cold, earlierTasks)
        }
        guard let row, row.supportsOrchestration else { throw DomainError(VPErrorCode.threadCannotRun) }
        var result = VPThreadProgress()
        if historyLimit > 0 {
            let limit = min(200, Int(historyLimit))
            let page = try store.decisions(in: id, before: before.map { ($0.ordinal, $0.index) }, limit: limit + 1)
            result.history = page.prefix(limit).map { entry in
                let item = entry.event
                return .with {
                    $0.turnID = entry.turnID.rawValue
                    $0.ordinal = entry.ordinal
                    $0.index = entry.index
                    $0.itemID = item.itemID?.rawValue ?? ""
                    $0.action = item.action
                    $0.source = item.source
                    $0.detail = item.detail
                    $0.timeMs = Int64(item.at.timeIntervalSince1970 * 1000)
                    if let score = item.confidence { $0.confidence = score }
                }
            }
            if page.count > limit, let last = result.history.last {
                result.nextHistory = .with { $0.ordinal = last.ordinal; $0.index = last.index }
            }
        }
        if before != nil { return result }

        let run = row.orchestration ?? OrchestrationRun()
        result.policy.continuations = UInt32(run.policy.continuations)
        result.policy.parallelism = UInt32(run.policy.parallelism)
        result.policy.constraints = run.policy.constraints
        result.policy.acceptance = run.policy.acceptance
        result.policy.requiredCheck = run.policy.requiredCheck
        result.objective = run.objective
        result.earlierTasks = earlierTasks
        result.canUndoGoal = run.canUndoGoal
        result.latestRequest = run.latest
        result.phase = run.phase
        result.evidence = run.evidence
        result.steps = run.steps.map(\.text)
        // A final report may reopen a step that was ticked off in an older plan.
        let open = Set(run.remaining)
        result.stepDone = run.steps.map { $0.status == .completed && !open.contains($0.text) }
        result.activeSteps = run.steps.indices.compactMap { run.steps[$0].status == .inProgress ? UInt32($0) : nil }
        var known = Set(result.steps)
        for item in run.remaining where known.insert(item).inserted {
            result.steps.append(item)
            result.stepDone.append(false)
        }
        result.finished = UInt32(result.stepDone.filter { $0 }.count)
        result.tokens = run.tokens
        result.seconds = UInt32(clamping: run.seconds(at: Date()))
        result.active = run.isActive
        result.continuations = UInt32(run.continuations)
        result.missingUsage = run.missingUsage
        result.nodes = nodes
        // A reopened child's delivered turn may have left the hot set after a restart.
        if !cold.isEmpty {
            let turns = try store.turns(ids: cold.values)
            let lookup = Dictionary(uniqueKeysWithValues: turns.map { ($0.id, $0) })
            for (index, id) in cold {
                if let turn = lookup[id] { Self.applyDelivery(turn, to: &result.nodes[index]) }
                else { result.nodes[index].outcome = "unavailable" }
            }
        }
        result.children = result.nodes.filter { $0.depth == 1 }.map(\.thread)
        result.updates = run.updates
        result.checkPassed = run.checkPassed
        if let last = run.lastRequiredCheck {
            result.requiredCheckItemID = last.itemID.rawValue
            result.requiredCheckStatus = last.status == "running" && !run.isActive ? "" : last.status
        }
        result.failedCheckCount = UInt32(clamping: run.failedChecks.count)
        result.failedCheckItemIds = run.failedChecks.compactMap { run.failedCheckItems?[$0]?.rawValue }.sorted(by: >)
        result.remaining = run.remaining
        return result
    }

    private static func applyDelivery(_ turn: TurnRecord, to node: inout VPOrchestrationNode) {
        guard turn.threadID.rawValue == node.thread.id, turn.rolledBack != true else {
            node.outcome = "unavailable"
            return
        }
        node.outcome = turn.status.rawValue
        node.checkpoint = turn.checkpointAfter ?? ""
        if turn.error?.args["reason"] == "dependencyFailed" { node.waitingReason = "dependencyFailed" }
    }

    static func threadPolicy(_ input: VPThreadPolicy) -> OrchestrationPolicy {
        var policy = OrchestrationPolicy()
        policy.acceptance = input.acceptance
        policy.requiredCheck = input.requiredCheck.trimmingCharacters(in: .whitespacesAndNewlines)
        policy.constraints = input.constraints
        policy.continuations = Int(input.continuations)
        policy.parallelism = Int(input.parallelism)
        return policy
    }

    func setThreadPolicy(_ request: VPThreadPolicyPut, call: CallContext) async throws -> VPEmpty {
        guard call.peer == .macApp, request.hasPolicy else { throw DomainError(VPErrorCode.notAuthorized) }
        let id: ThreadID = try Self.id(request.threadID, "thread_id")
        let policy = Self.threadPolicy(request.policy)
        let expected = request.hasExpected ? Self.threadPolicy(request.expected) : nil
        _ = try await submit(.orchestrationPolicy(id, policy, expected: expected), commandID: call.commandID, origin: .local)
        return VPEmpty()
    }
}
