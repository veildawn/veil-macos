import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

/// Opt-in baseline benchmarks for VeilEngine & EngineStore hot paths (`VEIL_PERF_BASELINE=1`).
@Suite struct EnginePerformanceBaselineTests {
    private static let enabled = ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"

    private static func millis(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    /// Reproduce the former all-turn read and the first history page against
    /// the same warm database. Times exclude setup, encoding and rendering.
    @Test(.enabled(if: enabled))
    func orchestrationDecisionHistoryPage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("veil-perf-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let instance = InstanceRecord(id: .make(), driver: "codex", authMode: .vendorCLI, state: .ready,
                                      capabilities: Capabilities(permissionModes: [.supervised]), models: [])
        let thread = ThreadRecord(id: .make(), projectID: nil, lifecycle: .active, pinned: false, workMode: .orchestrated,
                                  workspaceMode: .scratch, workspace: .ready(path: root.path, branch: nil, isGit: false),
                                  selection: .init(instance: instance.id), runtimeMode: .supervised,
                                  createdAt: now, updatedAt: now, nextItemOrdinal: 1, nextTurnOrdinal: 1025)
        try store.pool.write { db in
            try EngineStore.project(.instance(instance), into: db)
            try EngineStore.project(.thread(thread), into: db)
            for n in 1...1024 {
                var turn = TurnRecord(id: .make(), threadID: thread.id, ordinal: UInt32(n), status: .completed,
                                      selection: thread.selection, isRouted: false, inputItemIDs: [],
                                      queuedAt: now, startedAt: now, completedAt: now)
                turn.decisions = (0..<8).map { OrchestrationEvent(at: now, action: "plan", detail: "Review \(n)-\($0)") }
                if n % 64 == 0 { turn.rolledBack = true }
                try EngineStore.project(.turn(turn), into: db)
            }
        }
        var full: [Double] = [], recent: [Double] = []
        for sample in 0...20 {
            let start = ContinuousClock.now
            let turns = try store.turns(in: thread.id)
            let middle = ContinuousClock.now
            let page = try store.decisions(in: thread.id, before: nil, limit: 61)
            let end = ContinuousClock.now
            if sample == 0 {
                let expected = turns.reversed().filter { $0.rolledBack != true }.flatMap { ($0.decisions ?? []).reversed() }
                #expect(page.map(\.event) == Array(expected.prefix(61)))
                #expect(page.first?.ordinal == 1023 && page.first?.index == 7)
            } else {
                full.append(Self.millis(start.duration(to: middle)))
                recent.append(Self.millis(middle.duration(to: end)))
            }
        }
        full.sort()
        recent.sort()
        print(String(format: "BASELINE Orchestration history (1024 turns, 8192 events, 20 samples) full p50=%.3fms p95=%.3fms page61 p50=%.3fms p95=%.3fms",
                     Self.percentile(full, 0.5), Self.percentile(full, 0.95),
                     Self.percentile(recent, 0.5), Self.percentile(recent, 0.95)))
    }

    /// One command touching one thread must not cost more as history grows:
    /// `decide` gets a copy of the state, so resident maps must not be copied whole (§6.3).
    @Test(.enabled(if: enabled))
    func decideCostDoesNotGrowWithResidentThreads() throws {
        func perCommandMillis(threads count: Int) throws -> Double {
            var state = EngineState(config: EngineConfig(worktreesRoot: "/tmp/w", scratchRoot: "/tmp/s"), bootID: "perf")
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            var target: ThreadID?
            for index in 0..<count {
                let record = ThreadRecord(id: .make(), lifecycle: .active, pinned: false, workMode: .direct, workspaceMode: .scratch,
                                          workspace: .preparing, selection: ModelSelection(instance: .make()), runtimeMode: .supervised,
                                          createdAt: now, updatedAt: now)
                state.put(thread: record)
                if index == count / 2 { target = record.id }
            }
            let thread = try #require(target)
            let rounds = 200
            let start = ContinuousClock.now
            for round in 0..<rounds {
                let envelope = CommandEnvelope(id: .make(), origin: .local, issuedAt: now.addingTimeInterval(Double(round)),
                                               command: .setLifecycle(threadID: thread, lifecycle: .active, pinned: round.isMultiple(of: 2)))
                state = try Decider.decide(envelope, state: state).state
            }
            return Self.millis(start.duration(to: .now)) / Double(rounds)
        }
        let small = try perCommandMillis(threads: 1_000)
        let large = try perCommandMillis(threads: 20_000)
        print(String(format: "BASELINE decide per command: 1k threads=%.4fms 20k threads=%.4fms (ratio=%.1fx)", small, large, large / max(small, 0.0001)))
        // A whole-map copy made this ratio about 20x (linear in threads).
        #expect(large < small * 5)
    }

    @Test(.enabled(if: enabled))
    func storeStreamingTextThroughput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("veil-perf-text-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let thread = ThreadRecord(
            id: .make(), lifecycle: .active, pinned: false, workMode: .direct,
            workspaceMode: .scratch, workspace: .preparing,
            selection: ModelSelection(instance: .make()), runtimeMode: .supervised,
            createdAt: now, updatedAt: now
        )
        let itemSingle = ItemRecord(
            id: .make(), threadID: thread.id, turnID: nil, ordinal: 1,
            kind: .assistantMessage, status: .inProgress, textLength: 0,
            createdAt: now, updatedAt: now
        )
        let itemBatch = ItemRecord(
            id: .make(), threadID: thread.id, turnID: nil, ordinal: 2,
            kind: .assistantMessage, status: .inProgress, textLength: 0,
            createdAt: now, updatedAt: now
        )
        try store.pool.write { db in
            try EngineStore.project(.thread(thread), into: db)
            try EngineStore.project(.item(itemSingle), into: db)
            try EngineStore.project(.item(itemBatch), into: db)
        }

        let deltaText = "chunk-payload-text-0123456789abcdef\n"

        // 1. 1,000 sequential single-transaction TextOp writes (simulating 1 commit per token chunk)
        let singleStart = ContinuousClock.now
        for _ in 0..<1_000 {
            try store.pool.write { db in
                try EngineStore.project(.text(TextOp(itemID: itemSingle.id, threadID: thread.id, text: deltaText, replace: false)), into: db)
            }
        }
        var finalizedSingle = itemSingle
        finalizedSingle.status = .completed
        try store.pool.write { db in
            try EngineStore.project(.item(finalizedSingle), into: db)
        }
        let singleMs = Self.millis(singleStart.duration(to: .now))

        // 2. 1 batched transaction of 1,000 TextOp writes + consolidation
        let batchStart = ContinuousClock.now
        try store.pool.write { db in
            for _ in 0..<1_000 {
                try EngineStore.project(.text(TextOp(itemID: itemBatch.id, threadID: thread.id, text: deltaText, replace: false)), into: db)
            }
            var finalizedBatch = itemBatch
            finalizedBatch.status = .completed
            try EngineStore.project(.item(finalizedBatch), into: db)
        }
        let batchMs = Self.millis(batchStart.duration(to: .now))

        #expect(try store.itemText(itemSingle.id)?.utf8.count == 1_000 * deltaText.utf8.count)
        #expect(try store.itemText(itemBatch.id)?.utf8.count == 1_000 * deltaText.utf8.count)
        print(String(
            format: "BASELINE EngineStore 1000 TextOps: single_tx=%.2fms (%.2fms/op) batched_tx=%.2fms (ratio=%.1fx)",
            singleMs, singleMs / 1000.0, batchMs, singleMs / max(batchMs, 0.001)
        ))
    }

    @Test(.enabled(if: enabled))
    func storeColdLoadLargeDatabase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("veil-perf-load-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let instanceID = InstanceID.make()
        let instance = InstanceRecord(
            id: instanceID, driver: "codex", authMode: .vendorCLI, state: .ready,
            capabilities: Capabilities(permissionModes: [.supervised, .autoAcceptEdits]), models: []
        )

        try store.pool.write { db in
            try EngineStore.project(.instance(instance), into: db)
            for tIdx in 0..<100 {
                let tID = ThreadID.make()
                let trn1 = TurnID.make()
                let trn2 = TurnID.make()
                let thread = ThreadRecord(
                    id: tID, projectID: nil, lifecycle: .active, pinned: false, workMode: .direct,
                    workspaceMode: .scratch, workspace: .ready(path: "/tmp/\(tIdx)", branch: nil, isGit: false),
                    selection: ModelSelection(instance: instanceID), runtimeMode: .supervised,
                    createdAt: now, updatedAt: now, nextItemOrdinal: 101, nextTurnOrdinal: 3, lastTurnID: trn2
                )
                try EngineStore.project(.thread(thread), into: db)
                let turn1 = TurnRecord(
                    id: trn1, threadID: tID, ordinal: 1, status: .completed,
                    selection: ModelSelection(instance: instanceID), isRouted: false,
                    inputItemIDs: [], queuedAt: now, startedAt: now, completedAt: now
                )
                let turn2 = TurnRecord(
                    id: trn2, threadID: tID, ordinal: 2, status: .completed,
                    selection: ModelSelection(instance: instanceID), isRouted: false,
                    inputItemIDs: [], queuedAt: now, startedAt: now, completedAt: now
                )
                try EngineStore.project(.turn(turn1), into: db)
                try EngineStore.project(.turn(turn2), into: db)
                for iIdx in 0..<100 {
                    let turnForItem = iIdx < 50 ? trn1 : trn2
                    let item = ItemRecord(
                        id: .make(), threadID: tID, turnID: turnForItem, ordinal: UInt64(iIdx + 1),
                        kind: iIdx % 2 == 0 ? .userMessage : .assistantMessage, status: .completed,
                        textLength: 120, createdAt: now, updatedAt: now
                    )
                    try EngineStore.project(.item(item), into: db)
                }
                if tIdx < 50 {
                    let req = RequestRecord(
                        id: .make(), threadID: tID, presentThreadID: tID, turnID: trn2,
                        itemID: nil, sessionID: nil, nativeID: "r-\(tIdx)", kind: .commandApproval,
                        risk: .low, status: tIdx < 5 ? .open : .resolved, command: "ls", cwd: "/tmp",
                        reason: nil, paths: [], options: [], questions: [], createdAt: now
                    )
                    try EngineStore.project(.request(req), into: db)
                }
            }
        }

        let cfg = EngineConfig(worktreesRoot: root.path + "/wt", scratchRoot: root.path + "/scratch")
        var durations: [Double] = []
        for idx in 0..<5 {
            let t0 = ContinuousClock.now
            let loaded = try store.load(config: cfg, bootID: "bench-\(idx)")
            durations.append(Self.millis(t0.duration(to: .now)))
            #expect(loaded.state.threads.count == 100)
            #expect(loaded.state.turns.count == 100)
            #expect(loaded.state.items.count == 5000)
        }
        durations.sort()
        print(String(
            format: "BASELINE EngineStore cold load (100 threads, 10k items): p50=%.2fms p95=%.2fms",
            Self.percentile(durations, 0.50), Self.percentile(durations, 0.95)
        ))
    }

    @Test(.enabled(if: enabled))
    func deciderStreamingThroughput() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        var targetThread: ThreadID!
        var targetTurn: TurnID!

        // Populate 100 threads, 200 turns, 2,000 items
        for tIdx in 0..<100 {
            let (tid, turnOpt) = try h.createThread(project: project, message: "Thread \(tIdx)")
            let trn = try #require(turnOpt)
            try h.agent(tid, trn, .sessionReady(nativeSessionID: "s-\(tIdx)"), .turnStarted(nativeTurnID: "nt-\(tIdx)"))
            for itemIdx in 0..<18 {
                try h.agent(tid, trn, .itemCompleted(AgentItem(
                    nativeID: "it-\(tIdx)-\(itemIdx)", kind: .assistantMessage, status: .completed, text: "Item body \(itemIdx)"
                )))
            }
            if tIdx == 99 {
                targetThread = tid
                targetTurn = trn
            } else {
                try h.agent(tid, trn, .turnCompleted(.completed))
            }
        }
        let targetSession = h.session(of: targetTurn)

        var state = h.state
        var clock = h.clock
        let iterations = 2_000
        let start = ContinuousClock.now
        for i in 0..<iterations {
            clock = clock.addingTimeInterval(0.01)
            let env = CommandEnvelope(
                id: .make(), origin: .system, issuedAt: clock,
                command: .agentEvents([
                    AgentEventEnvelope(
                        threadID: targetThread, sessionID: targetSession, turnID: targetTurn,
                        event: .textDelta(nativeItemID: "stream-1", kind: .assistantMessage, text: "tok\(i) ")
                    ),
                ])
            )
            let decision = try Decider.decide(env, state: state)
            state = decision.state
        }
        let totalMs = Self.millis(start.duration(to: .now))
        print(String(
            format: "BASELINE Decider.decide (2000 textDeltas, 100 threads/2000 items): total=%.2fms (%.2fus/call)",
            totalMs, (totalMs * 1000.0) / Double(iterations)
        ))
    }
}

extension EnginePerformanceBaselineTests {
    /// Keep the same working set while growing resident history. Exercise both the
    /// worker queue and the primary's clock and dependency bookkeeping.
    @Test(.enabled(if: enabled))
    func orchestrationCostWithResidentHistory() throws {
        func sample(_ history: Int) throws -> (queue: Double, usage: Double, finish: Double, dispatch: Double) {
            var h = Harness(globalConcurrency: 8, perProject: 2)
            h.state.instances[h.codex]?.capabilities.supervisedReadOnly = true
            let project = try h.addProject(git: false)
            let spec = NewThread(projectID: project, workMode: .orchestrated, workspaceMode: .main,
                                 selection: .init(instance: h.codex), initialMessage: .init(text: "Orchestrate"))
            guard case let .thread(root, lead?) = try h.run(.createThread(spec)).result else { throw CancellationError() }
            try h.agent(root, lead, .turnStarted(nativeTurnID: nil))
            let role = RoleAssignment(id: "review", selection: spec.selection, ceiling: .supervised, readOnly: true,
                                      isolated: false, instructions: "", concurrent: 4, fallback: false)
            for _ in 0..<8 {
                var child = NewThread(projectID: project, workspaceMode: .main, selection: role.selection,
                                      runtimeMode: .supervised, initialMessage: .init(text: "Review"))
                child.delegation = Delegation(parent: root, source: lead, role: role)
                try h.run(.delegate(child, maxDepth: 2, maxFanout: 8), origin: .agent(root))
            }
            // Keep the previous answer, approval and resumable session resident throughout the sample.
            for _ in 0..<history {
                let id = ThreadID.make(), turn = TurnID.make()
                let session = SessionRecord(id: .make(), threadID: id, instanceID: h.codex, driver: "codex",
                                            nativeSessionID: "parked", status: .parked, lastSyncedOrdinal: 2,
                                            lastSyncedTurnOrdinal: 1, createdAt: h.clock)
                h.state.put(session: session)
                h.state.put(thread: ThreadRecord(id: id, lifecycle: .active, pinned: false, workMode: .direct,
                    workspaceMode: .main, workspace: .ready(path: "/tmp/w", branch: nil, isGit: false), selection: spec.selection,
                    runtimeMode: .supervised, createdAt: h.clock, updatedAt: h.clock, lastTurnID: turn, activeSessionID: session.id))
                h.state.turns[turn] = TurnRecord(id: turn, threadID: id, ordinal: 1, status: .completed, selection: spec.selection,
                                                isRouted: false, inputItemIDs: [], sessionID: session.id, queuedAt: h.clock)
                let item = ItemRecord(id: .make(), threadID: id, turnID: turn, ordinal: 1,
                                      kind: .assistantMessage, status: .completed, textLength: 80, createdAt: h.clock, updatedAt: h.clock)
                h.state.put(item: item)
                let approval = RequestRecord(id: .make(), threadID: id, presentThreadID: id,
                    turnID: turn, itemID: nil, sessionID: session.id, nativeID: "cmd", kind: .commandApproval, risk: .low,
                    status: .resolved, command: "make check", cwd: "/tmp", reason: nil, paths: [], options: [], questions: [], createdAt: h.clock)
                h.state.put(request: approval)
            }
            let rounds = 24
            let start = ContinuousClock.now
            for _ in 0..<rounds { try h.run(.updateLimits(globalConcurrency: 8, perProjectConcurrency: 2)) }
            let middle = ContinuousClock.now
            for index in 1...rounds { try h.agent(root, lead, .usageUpdated(.init(inputTokens: UInt64(index)))) }
            let end = ContinuousClock.now
            #expect(h.state.activeTurnCount == 2)
            #expect(h.thread(root).orchestration?.tokens == UInt64(rounds))

            let settling = ContinuousClock.now
            for _ in 0..<rounds {
                var attempt = h
                try attempt.agent(root, lead, .turnCompleted(.completed))
                #expect(attempt.thread(root).orchestration?.phase == "waiting")
            }
            let finished = ContinuousClock.now
            var evicted = h.state
            evicted.evictCold()
            print(String(format: "BASELINE resident maintenance (%d threads) %.3fms",
                         history, Self.millis(ContinuousClock.now - finished)))
            #expect(evicted.activeTurnCount == h.state.activeTurnCount)
            #expect(evicted.items.count == h.state.items.count)
            let dispatch = ContinuousClock.now
            for _ in 0..<rounds {
                var attempt = h
                try attempt.run(.updateLimits(globalConcurrency: 8, perProjectConcurrency: 3))
                #expect(attempt.state.activeTurnCount == 3)
            }
            return (Self.millis(middle - start) / Double(rounds), Self.millis(end - middle) / Double(rounds),
                    Self.millis(finished - settling) / Double(rounds), Self.millis(ContinuousClock.now - dispatch) / Double(rounds))
        }
        let small = try sample(1_000)
        let large = try sample(10_000)
        print(String(format: "BASELINE orchestration ms (1k/10k) queue %.4f/%.4f usage %.4f/%.4f finish %.4f/%.4f dispatch %.4f/%.4f",
                     small.queue, large.queue, small.usage, large.usage, small.finish, large.finish, small.dispatch, large.dispatch))
        #expect(large.queue < max(0.5, small.queue * 5))
        #expect(large.usage < max(0.5, small.usage * 5))
        #expect(large.finish < max(1, small.finish * 5))
        #expect(large.dispatch < max(1, small.dispatch * 5))
    }
}
