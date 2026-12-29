import Foundation
import VeilEngine
import VeilProtocol

extension HostContext {
    func threadProgress(_ raw: String) async throws -> VPThreadProgress {
        let id: ThreadID = try Self.id(raw, "thread_id")
        let (row, nodes) = await processor.read { state in
            let workers = state.threads.values.filter { $0.delegation != nil && $0.delegation?.managed != true }
            let children = Dictionary(grouping: workers, by: { $0.parentThreadID })
            var nodes: [VPOrchestrationNode] = []
            func visit(_ parent: ThreadID, _ depth: UInt32) {
                guard depth <= 8 else { return }
                let rows = (children[parent] ?? []).sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
                for child in rows {
                    guard let job = child.delegation else { continue }
                    var node = VPOrchestrationNode()
                    node.thread = VPMap.thread(child, instances: state.instances)
                    node.depth = depth
                    node.dependsOn = job.dependencies.map(\.rawValue)
                    node.waitingReason = state.queueReason(child.id)
                    node.sourceTurnID = job.source.rawValue
                    node.turnID = (child.activeTurnID ?? child.queuedTurnIDs.first ?? child.lastTurnID)?.rawValue ?? ""
                    node.checkpoint = child.lastCheckpoint ?? ""
                    nodes.append(node)
                    visit(child.id, depth + 1)
                }
            }
            visit(id, 1)
            return (state.threads[id], nodes)
        }
        guard let row, row.supportsOrchestration else { throw DomainError(VPErrorCode.threadCannotRun) }
        let run = row.orchestration ?? OrchestrationRun()
        var result = VPThreadProgress()
        result.policy.continuations = UInt32(run.policy.continuations)
        result.policy.parallelism = UInt32(run.policy.parallelism)
        result.policy.constraints = run.policy.constraints
        result.policy.acceptance = run.policy.acceptance
        result.objective = run.objective
        result.latestRequest = run.latest
        result.phase = run.phase
        result.evidence = run.evidence
        result.steps = run.steps.map(\.text)
        result.stepDone = run.steps.map { $0.status == .completed }
        for item in run.remaining where !result.steps.contains(item) {
            result.steps.append(item)
            result.stepDone.append(false)
        }
        result.finished = UInt32(result.stepDone.filter { $0 }.count)
        result.tokens = run.tokens
        result.seconds = UInt32(clamping: run.seconds(at: Date()))
        result.continuations = UInt32(run.continuations)
        result.missingUsage = run.missingUsage
        result.nodes = nodes
        result.children = nodes.filter { $0.depth == 1 }.map(\.thread)
        result.updates = run.updates
        result.checkPassed = run.checkPassed
        result.remaining = run.remaining
        result.policy.requiredCheck = run.policy.requiredCheck
        for turn in try store.turns(in: id).reversed() where turn.rolledBack != true {
            for item in (turn.decisions ?? []).reversed() {
                result.history.append(.with {
                    $0.turnID = turn.id.rawValue
                    $0.ordinal = turn.ordinal
                    $0.action = item.action
                    $0.source = item.source
                    $0.detail = item.detail
                    $0.timeMs = Int64(item.at.timeIntervalSince1970 * 1000)
                    if let score = item.confidence { $0.confidence = score }
                })
            }
        }
        return result
    }

    func setThreadPolicy(_ request: VPThreadPolicyPut, call: CallContext) async throws -> VPEmpty {
        guard call.peer == .macApp, request.hasPolicy else { throw DomainError(VPErrorCode.notAuthorized) }
        let id: ThreadID = try Self.id(request.threadID, "thread_id")
        var policy = OrchestrationPolicy()
        policy.acceptance = request.policy.acceptance
        policy.requiredCheck = request.policy.requiredCheck.trimmingCharacters(in: .whitespacesAndNewlines)
        policy.constraints = request.policy.constraints
        policy.continuations = Int(request.policy.continuations)
        policy.parallelism = Int(request.policy.parallelism)
        _ = try await submit(.orchestrationPolicy(id, policy), commandID: call.commandID, origin: .local)
        return VPEmpty()
    }
}
