import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct DelegationTests {
    private func start(_ h: inout Harness, git: Bool = false) throws -> (ThreadID, TurnID) {
        let project = try h.addProject(git: git)
        var spec = NewThread(projectID: project, workMode: .orchestrated, workspaceMode: .main,
                             selection: .init(instance: h.codex), initialMessage: .init(text: "Lead"))
        spec.orchestrationPrompt = "Use roles"
        guard case let .thread(id, turn?) = try h.run(.createThread(spec)).result else { throw CancellationError() }
        try h.agent(id, turn, .sessionReady(nativeSessionID: "lead"), .turnStarted(nativeTurnID: "t1"))
        return (id, turn)
    }

    private func child(_ h: inout Harness, _ parent: ThreadID, _ source: TurnID, isolated: Bool = false,
                       readOnly: Bool = false, maxDepth: Int = 2, fanout: Int = 4, limit: Int? = nil,
                       mode: RuntimeMode = .supervised, dependencies: [ThreadID] = [],
                       concurrency: Int = 1, instance: InstanceID? = nil) throws -> (ThreadID, TurnID) {
        let role = RoleAssignment(id: "code", selection: .init(instance: instance ?? h.codex), ceiling: mode, readOnly: readOnly,
                                  isolated: isolated, instructions: "Test", concurrent: concurrency, fallback: true)
        var spec = NewThread(projectID: h.thread(parent).projectID, title: "Worker", workspaceMode: isolated ? .worktree : .main,
                             selection: role.selection, runtimeMode: mode, initialMessage: .init(text: "Do it"))
        if let limit {
            spec.delegation = Delegation(parent: parent, source: source, role: role, maxSeconds: limit, maxTokens: 500)
        } else {
            spec.delegation = Delegation(parent: parent, source: source, role: role)
        }
        spec.delegation?.dependencies = dependencies
        guard case let .thread(id, turn?) = try h.run(.delegate(spec, maxDepth: maxDepth, maxFanout: fanout), origin: .agent(parent)).result
        else { throw CancellationError() }
        return (id, turn)
    }

    @Test func reloadDelegationsAcrossUpgrade() throws {
        var h = Harness()
        let (parent, source) = try start(&h)
        let (first, _) = try child(&h, parent, source, limit: 60)
        let (second, _) = try child(&h, parent, source, dependencies: [first])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try EngineStore(path: directory.appendingPathComponent("host.sqlite").path)
        try store.pool.write { db in
            try EngineStore.project(.thread(h.thread(first)), into: db)
            try EngineStore.project(.thread(h.thread(second)), into: db)
            // 0.2.39 persisted delegation limits but had no dependency list.
            try db.execute(sql: """
                UPDATE thread SET data = CAST(json_remove(CAST(data AS TEXT), '$.delegation.dependencies') AS BLOB)
                WHERE id = ?
                """, arguments: [first.rawValue])
        }

        let state = try store.load(config: h.state.config, bootID: "upgrade").state
        #expect(state.threads[first]?.delegation == h.thread(first).delegation)
        #expect(state.threads[second]?.delegation == h.thread(second).delegation)
    }

    @Test func permissionsApprovalsSlotsAndSingleReturn() throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        #expect(throws: DomainError.self) { try child(&h, parent, lead, mode: .fullAccess) }
        let (id, first) = try child(&h, parent, lead)
        let (next, second) = try child(&h, parent, lead)
        #expect(h.thread(id).workspace == h.thread(parent).workspace)
        #expect(h.turn(first).status == .starting)
        #expect(h.turn(second).status == .queued)
        #expect(throws: DomainError.self) { try child(&h, parent, lead, fanout: 2) }
        #expect(throws: DomainError.self) { try child(&h, id, first, maxDepth: 1) }
        #expect(throws: DomainError.self) {
            try h.run(.setSelection(threadID: id, selection: nil, runtimeMode: .fullAccess, workMode: nil))
        }
        try h.agent(id, first, .turnStarted(nativeTurnID: nil),
                    .requestOpened(AgentRequest(nativeID: "test", kind: .commandApproval, command: "make")))
        let approval = try #require(h.state.requests.values.first)
        #expect(approval.presentThreadID == parent)
        #expect(approval.threadID == id)
        #expect(approval.sourceLabel == "Worker")
        try h.run(.respondToRequest(requestID: approval.id, decision: .init(kind: .accept)))
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(id).delegation?.returned == true)
        #expect(h.thread(next).activeTurnID == second)
        let returned = try #require(h.thread(parent).queuedTurnIDs.first)
        #expect(h.turn(returned).pendingInput.first?.threadRefs == [id])
        #expect(h.state.items[h.turn(returned).inputItemIDs[0]]?.notice?.code == "role.returned")
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(parent).queuedTurnIDs == [returned])
        try h.agent(parent, lead, .turnCompleted(.completed))
        #expect(h.thread(parent).activeTurnID == returned)
    }

    @Test func oneOffRoleCapsGuardrailAndMCPApprovalsAndDeclineFeedback() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let role = RoleAssignment(id: "verify", selection: .init(instance: h.kiro), ceiling: .supervised, readOnly: false,
                                  isolated: false, instructions: "Review", concurrent: 1, fallback: false)
        var message = MessageInput(text: "Review")
        message.role = role
        let spec = NewThread(projectID: project, workspaceMode: .main, selection: .init(instance: h.codex),
                             runtimeMode: .fullAccess, initialMessage: message)
        guard case let .thread(id, turn?) = try h.run(.createThread(spec)).result else { throw CancellationError() }
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil),
                    .requestOpened(.init(nativeID: "shell", kind: .commandApproval, command: "make", autoApproveAfterGuardrails: true)),
                    .requestOpened(.init(nativeID: "tool", kind: .mcpElicitation, builtinVeilMCP: true)))
        let pending = h.state.openRequests(presentedIn: id)
        #expect(pending.count == 2)
        let shell = try #require(pending.first { $0.nativeID == "shell" })
        try h.run(.respondToRequest(requestID: shell.id, decision: .init(kind: .decline, feedback: "Skip")))
        let followUp = try #require(h.thread(id).queuedTurnIDs.first)
        #expect(h.turn(followUp).isRouted)
        #expect(h.turn(followUp).role == role)
    }

    @Test func stoppedGrandchildReleasesCompletedWorkerOnce() throws {
        var h = Harness()
        let (root, lead) = try start(&h)
        let (worker, first) = try child(&h, root, lead)
        try h.agent(worker, first, .turnStarted(nativeTurnID: nil))
        let (leaf, second) = try child(&h, worker, first)
        try h.agent(root, lead, .turnCompleted(.completed))
        try h.agent(worker, first, .turnCompleted(.completed))
        #expect(h.thread(worker).delegation?.returned == false)
        try h.agent(leaf, second, .turnStarted(nativeTurnID: nil))
        try h.run(.interruptTurn(threadID: leaf))
        try h.agent(leaf, second, .turnCompleted(.interrupted))
        #expect(h.thread(leaf).delegation?.cancelled == true)
        #expect(h.thread(worker).delegation?.returned == true)
        #expect(h.thread(root).activeTurnID != nil)
        #expect(h.state.items.values.filter { $0.notice?.code == "role.returned" }.count == 1)
    }

    @Test func stopInvalidatesAlreadyQueuedAutomaticReturn() throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        let (id, turn) = try child(&h, parent, lead)
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil), .turnCompleted(.completed))
        let pending = try #require(h.thread(parent).queuedTurnIDs.first)
        try h.run(.interruptTurn(threadID: parent))
        try h.agent(parent, lead, .turnCompleted(.interrupted))
        #expect(h.thread(parent).activeTurnID == nil)
        #expect(h.turn(pending).status == .interrupted)
    }

    @Test func cascadeCancelsQueuedJobsAndLateCallbacks() throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        let (id, first) = try child(&h, parent, lead)
        let (queued, second) = try child(&h, parent, lead)
        try h.agent(id, first, .turnStarted(nativeTurnID: nil))
        _ = h.takeOutbox()
        try h.run(.interruptTurn(threadID: parent))
        #expect(h.turn(second).status == .interrupted)
        #expect(h.thread(queued).delegation?.cancelled == true)
        #expect(h.takeOutbox().filter { if case .interruptTurn = $0 { true } else { false } }.count == 2)
        #expect(throws: DomainError.self) { try child(&h, parent, lead) }
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(parent).queuedTurnIDs.isEmpty)
    }

    @Test func isolationWaitsForWorkspaceAndRejectsUncertifiedReadOnly() throws {
        var h = Harness()
        let (parent, lead) = try start(&h, git: true)
        #expect(throws: DomainError.self) { try child(&h, parent, lead, readOnly: true) }
        _ = h.takeOutbox()
        let (id, queued) = try child(&h, parent, lead, isolated: true)
        guard case let .prepareWorkspace(prep)? = h.takeOutbox().first else { throw CancellationError() }
        #expect(prep.parentPath == h.thread(parent).workspace.path)
        #expect(h.turn(queued).status == .queued)
        try h.run(.workspacePrepared(threadID: id, result: .failure(.init(VPErrorCode.workspaceWorktreeFailed))), origin: .system)
        #expect(h.thread(id).delegation?.returned == true)
        #expect(h.thread(parent).queuedTurnIDs.count == 1)
    }

    @Test func readOnlyRoleDeclinesNativeEscalation() throws {
        var h = Harness()
        h.state.instances[h.codex]?.capabilities.supervisedReadOnly = true
        let (parent, lead) = try start(&h)
        let (id, turn) = try child(&h, parent, lead, readOnly: true)
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil),
                    .requestOpened(AgentRequest(nativeID: "p", kind: .permissionApproval)))
        let request = try #require(h.state.requests.values.first)
        #expect(request.resolution?.decision.kind == .decline)
    }

    @Test(arguments: [true, false])
    func budgetWaitsForInterruptAndHumanDecision(tokens: Bool) throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        let (id, first) = try child(&h, parent, lead, limit: 10)
        try h.agent(id, first, .turnStarted(nativeTurnID: nil))
        if tokens {
            try h.agent(id, first, .usageUpdated(Usage(inputTokens: 301, outputTokens: 200)))
        } else {
            h.clock.addTimeInterval(15)
            #expect(h.state.delegationDue(at: h.clock))
            try h.run(.checkDelegationBudgets, origin: .system)
        }
        #expect(h.state.requests.isEmpty)
        try h.agent(id, first, .turnCompleted(.interrupted))
        let gate = try #require(h.state.requests.values.first)
        #expect(gate.presentThreadID == parent)
        #expect(gate.reason == (tokens ? "role.tokens" : "role.timeout"))
        #expect(h.thread(parent).queuedTurnIDs.isEmpty)
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.state.requests[gate.id]?.status == .open)
        #expect(h.thread(id).delegation?.limitRequest == gate.id)
        let current = try #require(h.thread(id).delegation?.limitRequest)
        #expect(h.state.requests.values.filter { $0.status == .open }.map(\.id) == [current])
        try h.run(.respondToRequest(requestID: current, decision: .init(kind: tokens ? .accept : .decline)))
        #expect((h.thread(id).activeTurnID != nil) == tokens)
        #expect(h.thread(id).delegation?.cancelled == !tokens)
        #expect(h.thread(id).delegation?.limitRequest == nil)
    }
}

extension DelegationTests {
    @Test func nestedWorkersReportUsageWithoutInterruptingOrAskingForAnExtension() throws {
        var h = Harness()
        let (root, lead) = try start(&h)
        let (worker, first) = try child(&h, root, lead)
        try h.agent(root, lead, .turnCompleted(.completed))
        try h.agent(worker, first, .turnStarted(nativeTurnID: nil), .usageUpdated(.init(inputTokens: 250_000)))
        let (leaf, second) = try child(&h, worker, first)
        try h.agent(worker, first, .turnCompleted(.completed))
        try h.agent(leaf, second, .turnStarted(nativeTurnID: nil), .usageUpdated(.init(inputTokens: 300_000)))
        h.clock.addTimeInterval(90_000)
        #expect(!h.state.delegationDue(at: h.clock))
        try h.run(.checkDelegationBudgets, origin: .system)
        #expect(h.turn(second).stopRequested != true)
        #expect(h.thread(leaf).delegation?.limitReason == nil)
        try h.agent(leaf, second, .turnCompleted(.completed))
        let returned = try #require(h.thread(worker).activeTurnID)
        try h.agent(worker, returned, .turnStarted(nativeTurnID: nil), .turnCompleted(.completed))
        #expect(h.state.requests.isEmpty)
        #expect(h.thread(root).activeTurnID != nil)
        #expect(h.thread(root).orchestration?.tokens == 550_000)
    }

    @Test func parentAndWorkersShareSlotsAndReportCombinedUsage() throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        var policy = OrchestrationPolicy()
        policy.parallelism = 1
        try h.run(.orchestrationPolicy(parent, policy))
        let (id, job) = try child(&h, parent, lead)
        #expect(h.turn(job).status == .queued)
        try h.agent(parent, lead, .usageUpdated(.init(inputTokens: 50)), .turnCompleted(.completed))
        #expect(h.turn(job).status == .starting)
        #expect(h.thread(parent).orchestration?.activeSince == h.clock)
        try h.agent(id, job, .turnStarted(nativeTurnID: nil), .usageUpdated(.init(inputTokens: 70)), .turnCompleted(.completed))
        #expect(h.thread(parent).orchestration?.tokens == 120)
        let returned = try #require(h.thread(parent).activeTurnID)
        #expect(h.turn(returned).decisions?.first?.action == "child")
    }
}

extension DelegationTests {
    @Test(arguments: [true, false])
    func prerequisitesAndQueuedResults(_ succeeds: Bool) throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        #expect(throws: DomainError.self) { try child(&h, parent, lead, dependencies: [parent]) }
        let (first, a) = try child(&h, parent, lead, concurrency: 4)
        let (second, b) = try child(&h, parent, lead, dependencies: [first], concurrency: 4)
        let (third, c) = try child(&h, parent, lead, dependencies: [second], concurrency: 4)
        #expect(h.state.queueReason(second) == "dependency")
        try h.agent(first, a, .turnStarted(nativeTurnID: nil),
                    .turnCompleted(succeeds ? .completed : .failed(DomainError(VPErrorCode.providerProcessExited))))
        if succeeds {
            #expect(h.turn(b).status == .starting)
            try h.agent(second, b, .turnStarted(nativeTurnID: nil), .turnCompleted(.completed))
            #expect(h.turn(c).status == .starting)
            try h.agent(third, c, .turnStarted(nativeTurnID: nil), .turnCompleted(.completed))
        } else {
            #expect(h.turn(b).status == .failed && h.turn(c).status == .failed)
            #expect(h.turn(c).startedAt == nil && h.state.queueReason(third) == "dependencyFailed")
        }
        let queued = try #require(h.thread(parent).queuedTurnIDs.first)
        #expect(h.thread(parent).queuedTurnIDs == [queued])
        #expect(h.turn(queued).pendingInput.flatMap(\.threadRefs) == [first, second, third])
    }

    @Test func sharedWritersSerializeAndLoadBreaksTiesWithoutSwitchingAccounts() throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        let (first, a) = try child(&h, parent, lead, concurrency: 4)
        let (second, b) = try child(&h, parent, lead, concurrency: 4)
        let (third, c) = try child(&h, parent, lead, concurrency: 4, instance: h.kiro)
        #expect(h.state.queueReason(second) == "workspace")
        #expect(h.state.queueReason(third) == "workspace")
        try h.agent(first, a, .turnStarted(nativeTurnID: nil), .turnCompleted(.completed))
        #expect(h.turn(c).status == .starting && h.turn(b).status == .queued)
        #expect(h.turn(c).selection.instance == h.kiro)
        try h.agent(third, c, .turnStarted(nativeTurnID: nil), .turnCompleted(.completed))
        #expect(h.turn(b).status == .starting)
    }
}
