import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("Idle compaction policy (THR-16)")
struct IdleCompactionTests {
    private func makeThreadAndInstance(
        usedTokens: UInt64,
        windowTokens: UInt64,
        mode: String?,
        reportsCacheExpiry: Bool
    ) -> (ThreadRecord, InstanceRecord) {
        let instanceID = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bd")
        var caps = Capabilities(permissionModes: [.supervised])
        caps.compaction = true
        caps.reportsCacheExpiry = reportsCacheExpiry
        var prefs = InstancePreferences()
        prefs.idleCompactionMode = mode
        let instance = InstanceRecord(
            id: instanceID,
            driver: "claude",
            authMode: .vendorCLI,
            state: .ready,
            capabilities: caps,
            models: [],
            preferences: prefs
        )
        let anchor = Date(timeIntervalSince1970: 1_800_000_000)
        var thread = ThreadRecord(
            id: ThreadID("thr_01jf3q6z9ve2s8x4tqk5m7c0bd"),
            projectID: nil,
            lifecycle: .active,
            pinned: false,
            workMode: .direct,
            workspaceMode: .scratch,
            workspace: .preparing,
            selection: ModelSelection(instance: instanceID),
            runtimeMode: .supervised,
            createdAt: anchor,
            updatedAt: anchor
        )
        thread.turnCompletedAt = anchor
        thread.context = SessionContext(
            usage: ContextUsage(usedTokens: usedTokens, windowTokens: windowTokens),
            reportedAt: anchor,
            turnOrdinal: 1,
            modelID: nil
        )
        return (thread, instance)
    }

    @Test func askModePromptsWhenIdleAndHighOccupancy() {
        let (thread, instance) = makeThreadAndInstance(usedTokens: 75_000, windowTokens: 100_000, mode: "ask", reportsCacheExpiry: false)
        let action = IdleCompactionEvaluator.evaluate(
            thread: thread,
            instance: instance,
            now: Date(timeIntervalSince1970: 1_800_000_400)
        )
        #expect(action == .ask)
    }

    @Test func autoModeRequiresCacheExpiryCapabilityAndWindow() {
        let (thread, withoutCap) = makeThreadAndInstance(usedTokens: 80_000, windowTokens: 100_000, mode: "auto", reportsCacheExpiry: false)
        #expect(IdleCompactionEvaluator.evaluate(
            thread: thread,
            instance: withoutCap,
            now: Date(timeIntervalSince1970: 1_800_000_400)
        ) == .none)

        let (large, withCap) = makeThreadAndInstance(usedTokens: 160_000, windowTokens: 200_000, mode: "auto", reportsCacheExpiry: true)
        #expect(IdleCompactionEvaluator.evaluate(
            thread: large,
            instance: withCap,
            now: Date(timeIntervalSince1970: 1_800_000_400),
            cacheExpiresAt: Date(timeIntervalSince1970: 1_800_000_445)
        ) == .autoCompact)
    }

    @Test func autoModeFollowsTheReportedCacheWindow() {
        var (thread, instance) = makeThreadAndInstance(usedTokens: 160_000, windowTokens: 200_000, mode: "auto", reportsCacheExpiry: true)
        let expiry = Date(timeIntervalSince1970: 1_800_003_600)
        thread.context?.usage.cacheExpiresAt = expiry
        func action(_ offset: TimeInterval) -> IdleCompactionAction {
            IdleCompactionEvaluator.evaluate(thread: thread, instance: instance, now: expiry.addingTimeInterval(offset))
        }
        // Idle for most of an hour, but the cache is still warm: wait.
        #expect(action(-IdleCompactionEvaluator.cacheLead - 1) == .none)
        #expect(action(-IdleCompactionEvaluator.cacheLead) == .autoCompact)
        #expect(action(IdleCompactionEvaluator.cacheGrace) == .autoCompact)
        // The host was asleep through the window: a cold compaction is the user's call.
        #expect(action(IdleCompactionEvaluator.cacheGrace + 1) == .ask)

        // A small context is cheap to read cold, however full its window is.
        let (small, _) = makeThreadAndInstance(usedTokens: 90_000, windowTokens: 100_000, mode: "auto", reportsCacheExpiry: true)
        #expect(IdleCompactionEvaluator.evaluate(thread: small, instance: instance, now: expiry,
                                                 cacheExpiresAt: expiry) == .none)
    }

    @Test func neverModeStaysUntouchedAndUpdateCoercesUnsupportedAuto() throws {
        let (thread, neverInstance) = makeThreadAndInstance(usedTokens: 90_000, windowTokens: 100_000, mode: "never", reportsCacheExpiry: true)
        #expect(IdleCompactionEvaluator.evaluate(
            thread: thread,
            instance: neverInstance,
            now: Date(timeIntervalSince1970: 1_800_000_600)
        ) == .none)

        var harness = Harness()
        var autoPrefs = InstancePreferences()
        autoPrefs.idleCompactionMode = "auto"
        try harness.run(.updateInstance(
            id: harness.codex,
            displayName: .none,
            isDefault: nil,
            preferences: autoPrefs
        ))
        #expect(harness.state.instances[harness.codex]?.preferences.idleCompactionMode == "ask")
    }

    @Test func evaluateIdleCompactionsEmitsSuggestionAndAutoCompactsOncePerTurn() throws {
        var harness = Harness()
        let project = try harness.addProject(git: false)
        let (askThread, askTurn) = try harness.createThread(project: project, instance: harness.codex)
        let askTurnID = try #require(askTurn)
        var askCaps = Capabilities(permissionModes: [.supervised])
        askCaps.compaction = true
        harness.state.instances[harness.codex]?.capabilities = askCaps
        try harness.agent(
            askThread,
            askTurnID,
            .sessionReady(nativeSessionID: "s1"),
            .turnStarted(nativeTurnID: "t1"),
            .contextUpdated(ContextUsage(usedTokens: 80_000, windowTokens: 100_000)),
            .turnCompleted(.completed)
        )
        harness.state.threads[askThread]?.turnCompletedAt = harness.clock.addingTimeInterval(-600)

        try harness.run(.evaluateIdleCompactions(idleThreshold: 300), origin: .system)
        let noticesAfterFirst = harness.state.items.values.filter { $0.threadID == askThread && $0.notice?.code == "thread.idle_compaction_suggested" }
        #expect(noticesAfterFirst.count == 1)

        // Repeated evaluation for the same idle turn does not duplicate the notice.
        try harness.run(.evaluateIdleCompactions(idleThreshold: 300), origin: .system)
        let noticesAfterSecond = harness.state.items.values.filter { $0.threadID == askThread && $0.notice?.code == "thread.idle_compaction_suggested" }
        #expect(noticesAfterSecond.count == 1)

        // When instance supports cache expiry + auto mode, evaluateIdleCompactions enqueues /compact.
        let (autoThread, autoTurn) = try harness.createThread(project: project, instance: harness.kiro)
        let autoTurnID = try #require(autoTurn)
        var autoCaps = Capabilities(permissionModes: [.supervised])
        autoCaps.compaction = true
        autoCaps.reportsCacheExpiry = true
        harness.state.instances[harness.kiro]?.capabilities = autoCaps
        harness.state.instances[harness.kiro]?.preferences.idleCompactionMode = "auto"
        try harness.agent(
            autoThread,
            autoTurnID,
            .sessionReady(nativeSessionID: "k1"),
            .turnStarted(nativeTurnID: "tk1"),
            .contextUpdated(ContextUsage(usedTokens: 170_000, windowTokens: 200_000)),
            .turnCompleted(.completed)
        )
        harness.state.threads[autoThread]?.turnCompletedAt = harness.clock.addingTimeInterval(-600)
        _ = harness.takeOutbox()

        try harness.run(.evaluateIdleCompactions(idleThreshold: 300), origin: .system)
        let compactTurns = harness.state.turns.values.filter { $0.threadID == autoThread && $0.compaction }
        #expect(compactTurns.count == 1)

        // The provider may still report a full window, or even a larger one.
        // Neither the maintenance turn nor its measurement is new conversation.
        let compact = try #require(compactTurns.first)
        let high = ContextUsage(usedTokens: 175_000, windowTokens: 200_000)
        try harness.agent(autoThread, compact.id, .turnStarted(nativeTurnID: "compact"),
                          .contextUpdated(high), .turnCompleted(.completed))
        harness.clock.addTimeInterval(600)
        try harness.run(.evaluateIdleCompactions(idleThreshold: 300), origin: .system)
        #expect(harness.thread(autoThread).context?.usage == high)
        #expect(harness.thread(autoThread).activeTurnID == nil)
        #expect(harness.state.turns.values.count { $0.threadID == autoThread && $0.compaction } == 1)

        try harness.run(.sendMessage(threadID: autoThread, message: .init(text: "Continue"), delivery: .queue, route: nil))
        let next = try #require(harness.thread(autoThread).activeTurnID)
        try harness.agent(autoThread, next, .turnStarted(nativeTurnID: "next"),
                          .contextUpdated(high), .turnCompleted(.completed))
        harness.clock.addTimeInterval(600)
        try harness.run(.evaluateIdleCompactions(idleThreshold: 300), origin: .system)
        let nextCompact = try #require(harness.thread(autoThread).activeTurnID)
        #expect(harness.turn(nextCompact).compaction)
    }

    @Test func noIdlePromptAfterNativeCompactionOrAnUnchangedReading() throws {
        var h = Harness()
        h.state.instances[h.codex]?.capabilities.compaction = true
        let project = try h.addProject(git: false)
        let (thread, first) = try h.createThread(project: project)
        let turn = try #require(first)
        try h.agent(thread, turn, .sessionReady(nativeSessionID: "main"), .turnStarted(nativeTurnID: "one"),
                    .contextUpdated(.init(usedTokens: 190_000, windowTokens: 200_000)),
                    .compaction(.init(.completed, afterTokens: 160_000)), .turnCompleted(.completed))
        #expect(h.thread(thread).context?.usage == .init(usedTokens: 160_000, windowTokens: 200_000))
        try h.run(.evaluateIdleCompactions(idleThreshold: 0), origin: .system)
        #expect(!h.state.items.values.contains { $0.notice?.code == "thread.idle_compaction_suggested" })

        try h.run(.sendMessage(threadID: thread, message: .init(text: "Continue"), delivery: .queue, route: nil))
        let next = try #require(h.thread(thread).activeTurnID)
        try h.agent(thread, next, .turnCompleted(.interrupted))
        try h.run(.evaluateIdleCompactions(idleThreshold: 0), origin: .system)
        #expect(!h.state.items.values.contains { $0.notice?.code == "thread.idle_compaction_suggested" })
    }
}
