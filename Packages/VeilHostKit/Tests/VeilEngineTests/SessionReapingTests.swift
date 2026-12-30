import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct SessionReapingTests {
    @Test func idleProcessBudgetTracksRecencyAndProtectsSharedAndUnrecoverableSessions() throws {
        var h = Harness()
        h.state.instances[h.kiro]?.capabilities.resume = true
        let project = try h.addProject(git: false)
        var ids: [SessionID] = []
        for (index, instance) in [h.kiro, h.kiro, h.kiro, h.codex, h.codex, h.codex].enumerated() {
            let (thread, created) = try h.createThread(project: project, instance: instance)
            let turn = try #require(created)
            ids.append(h.session(of: turn))
            try h.agent(thread, turn, .sessionReady(nativeSessionID: "native-\(index)"),
                        .turnStarted(nativeTurnID: "turn-\(index)"), .turnCompleted(.completed))
        }
        _ = h.takeOutbox()
        // The oldest session was just reused. The second session is now the LRU.
        h.state.sessionLastActivity[ids[0]] = h.clock
        try h.run(.reapIdleSessions(activeCutoff: .distantPast, parkedCutoff: .distantPast,
                                    budget: .init(perInstance: 2, sharedDrivers: ["codex"])), origin: .system)
        #expect(h.takeOutbox() == [.closeSession(sessionID: ids[1])])
        #expect(h.state.sessions[ids[1]]?.nativeSessionID == "native-1")
        #expect(h.state.liveSessions.count == 5)

        // A pressure sweep includes pooled sessions but never loses a live-only conversation.
        h.state.instances[h.kiro]?.capabilities.resume = false
        var session = try #require(h.state.sessions[ids[3]])
        session.nativeSessionID = nil
        h.state.put(session: session)
        try h.run(.reapIdleSessions(activeCutoff: h.clock, parkedCutoff: h.clock, budget: .init(global: 0)), origin: .system)
        #expect(h.state.liveSessions == Set([ids[0], ids[2], ids[3]]))
        #expect(h.takeOutbox().count == 2)
    }

    @Test func globalBudgetCountsDedicatedFallbackAcrossInstances() throws {
        var h = Harness()
        h.state.instances[h.kiro]?.capabilities.resume = true
        let project = try h.addProject(git: false)
        var ids: [SessionID] = []
        for (index, instance) in [h.kiro, h.codex, h.codex].enumerated() {
            let (thread, created) = try h.createThread(project: project, instance: instance)
            let turn = try #require(created)
            ids.append(h.session(of: turn))
            try h.agent(thread, turn, .sessionReady(nativeSessionID: "native-\(index)"),
                        .turnStarted(nativeTurnID: "turn-\(index)"), .turnCompleted(.completed))
        }
        _ = h.takeOutbox()
        h.state.sessionLastActivity[ids[0]] = h.clock.addingTimeInterval(-10)
        let budget = IdleProcessBudget(perInstance: 2, global: 1, sharedDrivers: ["codex"], dedicatedSessions: [ids[1]])
        try h.run(.reapIdleSessions(activeCutoff: .distantPast, parkedCutoff: .distantPast, budget: budget), origin: .system)
        #expect(h.takeOutbox() == [.closeSession(sessionID: ids[0])])
        #expect(h.state.liveSessions == Set(ids.dropFirst()))
    }

    @Test func setLifecycleDoneAndArchivedClosesIdleLiveSessionPreservingResume() throws {
        var h = Harness()
        let project = try h.addProject(git: false)

        // .done closes idle live session and keeps nativeSessionID for future resume.
        let (t1, turn1Opt) = try h.createThread(project: project, instance: h.codex)
        let turn1 = try #require(turn1Opt)
        let s1 = h.session(of: turn1)
        _ = h.takeOutbox()
        try h.agent(t1, turn1,
                    .sessionReady(nativeSessionID: "nat-1"),
                    .turnStarted(nativeTurnID: "nt-1"),
                    .turnCompleted(.completed))
        #expect(h.state.liveSessions.contains(s1))

        try h.run(.setLifecycle(threadID: t1, lifecycle: .done, pinned: nil))
        #expect(h.takeOutbox().contains(.closeSession(sessionID: s1)))
        #expect(!h.state.liveSessions.contains(s1))
        #expect(h.state.sessions[s1]?.status == .parked)
        #expect(h.state.sessions[s1]?.nativeSessionID == "nat-1")

        // .archived behaves identically.
        let (t2, turn2Opt) = try h.createThread(project: project, instance: h.codex)
        let turn2 = try #require(turn2Opt)
        let s2 = h.session(of: turn2)
        _ = h.takeOutbox()
        try h.agent(t2, turn2,
                    .sessionReady(nativeSessionID: "nat-2"),
                    .turnStarted(nativeTurnID: "nt-2"),
                    .turnCompleted(.completed))
        #expect(h.state.liveSessions.contains(s2))

        try h.run(.setLifecycle(threadID: t2, lifecycle: .archived, pinned: nil))
        #expect(h.takeOutbox().contains(.closeSession(sessionID: s2)))
        #expect(!h.state.liveSessions.contains(s2))
        #expect(h.state.sessions[s2]?.status == .parked)
        #expect(h.state.sessions[s2]?.nativeSessionID == "nat-2")
    }

    @Test func reapIdleSessionsRespectsActiveAndParkedCutoffsAndSkipsBusyThreads() throws {
        var h = Harness()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        h.clock = t0
        let project = try h.addProject(git: false)

        // Thread 1: idle active session at t0 -> reaped by activeCutoff.
        let (t1, turn1Opt) = try h.createThread(project: project, instance: h.codex)
        let turn1 = try #require(turn1Opt)
        let s1 = h.session(of: turn1)
        try h.agent(t1, turn1,
                    .sessionReady(nativeSessionID: "nat-1"),
                    .turnStarted(nativeTurnID: "nt-1"),
                    .turnCompleted(.completed))

        // Thread 3: running turn at t0 -> skipped despite old timestamp.
        let (t3, turn3Opt) = try h.createThread(project: project, instance: h.codex)
        let turn3 = try #require(turn3Opt)
        let s3 = h.session(of: turn3)
        try h.agent(t3, turn3,
                    .sessionReady(nativeSessionID: "nat-3"),
                    .turnStarted(nativeTurnID: "nt-3"))

        // Thread 4: idle turn with an open request at t0 -> skipped.
        let (t4, turn4Opt) = try h.createThread(project: project, instance: h.codex)
        let turn4 = try #require(turn4Opt)
        let s4 = h.session(of: turn4)
        try h.agent(t4, turn4,
                    .sessionReady(nativeSessionID: "nat-4"),
                    .turnStarted(nativeTurnID: "nt-4"),
                    .turnCompleted(.completed))
        try h.run(.agentEvents([
            AgentEventEnvelope(threadID: t4, sessionID: s4, turnID: nil,
                               event: .requestOpened(AgentRequest(nativeID: "req-4", kind: .browserSite))),
        ]), origin: .system)

        // Thread 5: idle turn with an .inProgress item at t0 -> skipped.
        let (t5, turn5Opt) = try h.createThread(project: project, instance: h.codex)
        let turn5 = try #require(turn5Opt)
        let s5 = h.session(of: turn5)
        try h.agent(t5, turn5,
                    .sessionReady(nativeSessionID: "nat-5"),
                    .turnStarted(nativeTurnID: "nt-5"),
                    .turnCompleted(.completed))
        h.state.put(item: ItemRecord(
            id: .make(), threadID: t5, turnID: nil, ordinal: 99,
            kind: .command, status: .inProgress, nativeID: "late-itm",
            textLength: 0, createdAt: t0, updatedAt: t0
        ))

        // Thread 2: codex runs at t0 + 600s, then switches to kiro at t0 + 800s.
        h.clock = t0.addingTimeInterval(600)
        let (t2, turn2aOpt) = try h.createThread(project: project, instance: h.codex)
        let turn2a = try #require(turn2aOpt)
        let s2Codex = h.session(of: turn2a)
        try h.agent(t2, turn2a,
                    .sessionReady(nativeSessionID: "nat-2"),
                    .turnStarted(nativeTurnID: "nt-2a"),
                    .turnCompleted(.completed))

        h.clock = t0.addingTimeInterval(800)
        try h.run(.setSelection(threadID: t2, selection: ModelSelection(instance: h.kiro), runtimeMode: nil, workMode: nil))
        let send2b = try h.run(.sendMessage(threadID: t2, message: MessageInput(text: "Switch to kiro"), delivery: .queue, route: nil))
        guard case let .sent(turn2b, _, _) = send2b.result else { Issue.record("expected turn2b"); return }
        let s2Kiro = h.session(of: turn2b)
        try h.agent(t2, turn2b,
                    .sessionReady(nativeSessionID: "kiro-2"),
                    .turnStarted(nativeTurnID: "nt-2b"),
                    .turnCompleted(.completed))
        #expect(h.state.sessions[s2Codex]?.status == .parked)
        #expect(h.state.liveSessions.contains(s2Codex))

        _ = h.takeOutbox()

        try h.run(.reapIdleSessions(activeCutoff: t0.addingTimeInterval(100),
                                    parkedCutoff: t0.addingTimeInterval(700)), origin: .system)

        let closed = Set(h.takeOutbox().compactMap { effect -> SessionID? in
            if case let .closeSession(sessionID) = effect { return sessionID }
            return nil
        })
        #expect(closed == Set([s1, s2Codex]))
        #expect(!h.state.liveSessions.contains(s1))
        #expect(h.state.sessions[s1]?.status == .parked)
        #expect(h.state.sessions[s1]?.nativeSessionID == "nat-1")
        #expect(!h.state.liveSessions.contains(s2Codex))
        #expect(h.state.sessions[s2Codex]?.status == .parked)
        #expect(h.state.sessions[s2Codex]?.nativeSessionID == "nat-2")

        #expect(h.state.liveSessions.contains(s2Kiro))
        #expect(h.state.liveSessions.contains(s3))
        #expect(h.state.liveSessions.contains(s4))
        #expect(h.state.liveSessions.contains(s5))
    }
}
