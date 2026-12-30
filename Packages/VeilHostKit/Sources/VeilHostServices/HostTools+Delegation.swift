import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces

extension HostToolCatalog {
    /// MA-30/53. An ACP client can ask the user before the host sees the
    /// arguments. Advertise only the fields the calling thread can use.
    static func delegation(inChat: Bool) -> Tool {
        var fields: [String: JSON] = [
            "task": ["type": "string", "minLength": 1],
            "title": ["type": "string", "maxLength": 80, "description": "Short task name. Defaults to the first line."],
        ]
        let target: String
        if inChat {
            target = "Set member to the teammate’s name or ID to assign the work. Omit it only for an intentional self-assignment. Veil assigns an isolated workspace."
            fields["member"] = ["type": "string"]
        } else {
            target = "Specify a role or an instance_id with an optional model. Give each independent worker a distinct scope and expected evidence."
            fields["depends_on"] = ["type": "array", "items": ["type": "string"], "maxItems": 32,
                                    "description": "Earlier sibling thread IDs from this turn. Start only after all succeed. Their results are included as references."]
            fields["role"] = ["type": "string"]
            fields["instance_id"] = ["type": "string"]
            fields["model"] = ["type": "string"]
            fields["workspace"] = ["type": "string", "enum": ["shared", "worktree", "readOnly"],
                                   "description": "Use readOnly for inspection. An explicit instance defaults to a separate Git worktree, or readOnly outside Git. Non-Git writes require explicit shared access. Roles retain their configured restrictions."]
        }
        return Tool(name: "veil_delegate_task",
                    description: "Start an interactive child task. " + target + " Dispatch independent tasks before ending your turn. Results return automatically.",
                    schema: obj(fields, required: ["task"]), readOnly: false)
    }

    static let chatDelegation = delegation(inChat: true)
}

extension HostToolDispatcher {
    func delegationTool(_ name: String, _ args: JSON, _ id: ThreadID, _ session: SessionID?) async throws -> HostToolResult {
        let context = try await processor.read { state -> (ThreadRecord, TurnRecord, [InstanceID: InstanceRecord]) in
            guard let session, let parent = state.threads[id], let active = parent.activeTurnID,
                  let turn = state.turns[active], turn.sessionID == session, turn.status.isActive else {
                throw DomainError(VPErrorCode.notAuthorized)
            }
            return (parent, turn, state.instances)
        }
        let (parent, turn, instances) = context
        if name == "veil_task_status" {
            let target = args["thread_id"]?.string
            let children = await processor.read { state in
                state.childThreads(of: id).filter { target == nil || $0.id.rawValue == target }
                    .sorted { $0.createdAt > $1.createdAt }.prefix(50).map { child in
                        (child, child.taskID.flatMap { state.tasks[$0] })
                    }
            }
            let rows = try children.map { child, resident -> JSON in
                var row: [String: JSON] = [
                    "thread_id": JSON(child.id.rawValue), "task_id": child.taskID.map { JSON($0.rawValue) } ?? .null,
                    "role": JSON(child.delegation?.role.id ?? ""),
                    "depends_on": .array((child.delegation?.dependencies ?? []).map { JSON($0.rawValue) }),
                    "status": JSON(child.status.rawValue), "instance_id": JSON(child.selection.instance.rawValue),
                    "model": JSON(child.selection.model ?? ""), "fallback": JSON(child.delegation?.role.fallback ?? false),
                    "checkpoint": JSON(child.lastCheckpoint ?? ""), "files": JSON(child.changeStats.files),
                ]
                // Terminal tasks leave the resident projection. Keep their verdict visible after eviction.
                if let taskID = child.taskID, let task = try resident ?? store.task(taskID) {
                    row["task_stage"] = JSON(task.stage.rawValue)
                    row["task_substate"] = JSON(task.substate.rawValue)
                    row["review_assigned_to_this_turn"] = JSON(task.leadReview?.chatID == id && task.leadReview?.turnID == turn.id)
                    if let delivery = task.currentDelivery, !delivery.superseded {
                        row["delivery_id"] = JSON(delivery.id.rawValue)
                    }
                }
                return .object(row)
            }
            return jsonResult(["ok": true, "children": .array(rows)])
        }
        guard parent.allowsDelegation(from: turn) else {
            return errorResult(turn.role?.member?.canDelegate == false ? "member_cannot_delegate" : "invalid_delegation")
        }
        if parent.chat != nil || (parent.taskID != nil && turn.role?.member != nil) {
            return try await teamDelegation(args, id, parent: parent, turn: turn, instances: instances)
        }
        let textFields: Set<String> = ["role", "instance_id", "model", "task", "title", "workspace"]
        guard let fields = args.object, Set(fields.keys).isSubset(of: textFields.union(["depends_on"])),
              textFields.allSatisfy({ fields[$0] == nil || fields[$0]?.string != nil }),
              let task = args["task"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !task.isEmpty, task.utf8.count <= 65536 else { return errorResult("invalid_delegation") }
        let config = OrchestrationStore(store: store, resolver: RoleResolver(instances: instances, now: Date()))
        var root = parent
        while let next = root.parentThreadID, let row = try store.thread(next) { root = row }
        let profile = try config.effectiveProfile(thread: root)
        let mode = min(parent.runtimeMode, parent.delegation?.role.ceiling ?? .fullAccess)
        var role: VPRoleProfile
        if let roleID = args["role"]?.string {
            guard args["instance_id"] == nil, args["model"] == nil,
                  let configured = profile.roles.first(where: { $0.id == roleID }) else { return errorResult("unknown_role") }
            role = configured
        } else {
            guard let instance = args["instance_id"]?.string else { return errorResult("missing_role_or_instance") }
            role = .with {
                $0.id = "explicit"
                if instance == turn.selection.instance.rawValue, args["model"] == nil {
                    $0.selection = VPMap.selection(turn.selection)
                } else {
                    $0.selection.instanceID = instance
                    $0.selection.model = args["model"]?.string ?? ""
                }
                $0.ceiling = VPMap.mode(mode)
                $0.workspace = parent.workspace.isGit ? .worktree : .readOnly
                // An explicit target has no configured role semaphore. The
                // engine applies fan-out, host, project, root and writer limits.
                $0.maxConcurrent = UInt32(EngineConfig.limitRange.upperBound)
            }
        }
        if let value = args["workspace"]?.string {
            switch value {
            case "readOnly" where role.workspace != .toolFree: role.workspace = .readOnly
            case "shared" where role.workspace == .shared: break
            case "shared" where args["role"] == nil:
                // Outside a repository, an explicit target can only share the parent.
                if parent.workspace.isGit { return errorResult("workspace_policy") }
                role.workspace = .shared
            case "worktree" where !parent.workspace.isGit: return errorResult("worktree_requires_git")
            case "worktree" where role.workspace == .shared || role.workspace == .worktree: role.workspace = .worktree
            default: return errorResult("workspace_policy")
            }
        }
        guard role.workspace != .worktree || parent.workspace.isGit else { return errorResult("worktree_requires_git") }
        let assignment: RoleAssignment
        do { assignment = try config.resolver.resolve(role, parent: mode) }
        catch let failure as DomainError {
            // Never silently add the orchestrator to the candidate list.
            guard role.workspace != .toolFree, !profile.primary.instanceID.isEmpty,
                  !([role.selection] + role.fallbacks).contains(profile.primary) else { throw failure }
            var proposal = role
            proposal.fallbacks.append(profile.primary)
            guard let candidate = try? config.resolver.resolve(proposal, parent: mode),
                  try await confirmDelegation(id, reason: "role.unavailable", role: role.id, target: candidate) else { throw failure }
            assignment = candidate
        }
        var job = Delegation(parent: id, source: turn.id, role: assignment)
        if let value = args["depends_on"] {
            guard case let .array(values) = value, values.count <= 32 else { return errorResult("invalid_dependency") }
            for item in values {
                guard let raw = item.string, let dependency = ThreadID(validating: raw) else { return errorResult("invalid_dependency") }
                job.dependencies.append(dependency)
            }
        }
        let title = args["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = (title.isEmpty ? task : title).prefix(while: { !$0.isNewline }).prefix(80)
        var spec = NewThread(projectID: parent.projectID, title: String(label),
                             workspaceMode: assignment.isolated ? .worktree : .main,
                             selection: assignment.selection, runtimeMode: assignment.ceiling,
                             initialMessage: MessageInput(text: task, threadRefs: job.dependencies))
        spec.delegation = job
        let depth = profile.hasMaxDepth ? Int(profile.maxDepth) : 2
        let fanout = profile.hasMaxFanout ? Int(profile.maxFanout) : 4
        let receipt: CommandReceipt
        do {
            receipt = try await processor.submit(.delegate(spec, maxDepth: depth, maxFanout: fanout), origin: .agent(id))
        } catch let error as DomainError where error.code == VPErrorCode.threadBusy {
            guard let limit = error.args["limit"],
                  try await confirmDelegation(id, reason: "role." + limit, role: role.id, target: assignment)
            else { throw error }
            receipt = try await processor.submit(.delegate(spec, maxDepth: limit == "depth" ? min(8, depth + 1) : depth,
                                                                maxFanout: limit == "fanout" ? min(32, fanout + 1) : fanout), origin: .agent(id))
        }
        guard case let .thread(child, _) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return jsonResult(["ok": true, "thread_id": JSON(child.rawValue), "role": JSON(role.id),
                           "instance_id": JSON(assignment.selection.instance.rawValue), "model": JSON(assignment.selection.model ?? ""),
                           "workspace": JSON(assignment.readOnly ? "readOnly" : assignment.isolated ? "worktree" : "shared"),
                           "fallback": JSON(assignment.fallback)])
    }

    private func confirmDelegation(_ thread: ThreadID, reason: String, role: String, target: RoleAssignment) async throws -> Bool {
        let sub = processor.bus.subscribe()
        defer { processor.bus.unsubscribe(sub.id) }
        let receipt = try await processor.submit(.openHostRequest(
            threadID: thread, nativeID: "delegate-" + UUID().uuidString, kind: .switchSuggestion,
            command: nil, cwd: nil, reason: reason, paths: [role, target.selection.instance.rawValue, target.selection.model ?? ""]),
            origin: .agent(thread))
        guard case let .request(id) = receipt.result else { return false }
        let result = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await note in sub.stream {
                    for event in note.events {
                        if case let .request(request) = event.payload, request.id == id, request.status != .open {
                            return request.resolution?.decision.kind == .accept
                        }
                    }
                }
                return false
            }
            group.addTask { try? await Task.sleep(for: .seconds(120)); return false }
            let first = await group.next()
            group.cancelAll()
            return first == true
        }
        if !result {
            _ = try? await processor.submit(.respondToRequest(requestID: id, decision: .init(kind: .cancel)))
        }
        return result
    }
}
