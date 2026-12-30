import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct TurnRollbackPolicyTests {
    @Test func workspacePreflightFailureCanRetryWithoutRollingBackAnOlderStartedRecord() {
        for code in [VPErrorCode.workspaceFolderDenied, VPErrorCode.workspaceFolderTimeout,
                     VPErrorCode.workspaceFolderUnavailable, VPErrorCode.projectPathNotFound] {
            let failed = VPTurn.with {
                $0.status = .failed
                $0.startedAtMs = 1000
                $0.error = .with { $0.code = code }
            }
            #expect(TurnRollbackPolicy.isWorkspacePreflightFailure(failed))
        }
        let other = VPTurn.with { $0.status = .failed; $0.error = .with { $0.code = VPErrorCode.turnStartFailed } }
        let completed = VPTurn.with { $0.status = .completed; $0.error = .with { $0.code = VPErrorCode.workspaceFolderDenied } }
        #expect(!TurnRollbackPolicy.isWorkspacePreflightFailure(other))
        #expect(!TurnRollbackPolicy.isWorkspacePreflightFailure(completed))
    }

    @Test func draftRecoveryRequiresOnlyTheLastUnansweredOriginalPrompt() {
        var target = turn("failed", ordinal: 1, instanceID: "plain", driver: "plain")
        target.threadID = "thread"
        target.inputItemID = "prompt"
        target.rollbackSessionID = ""
        let prompt = VPItem.with {
            $0.id = "prompt"; $0.turnID = target.id; $0.kind = .userMessage
            $0.attachments = [.with { $0.fileName = "sample.txt" }]
        }
        func canRestore(_ turn: VPTurn, extra: [VPItem] = [], later: VPTurn? = nil) -> Bool {
            var turns = [turn.id: turn]
            if let later { turns[later.id] = later }
            return TurnRollbackPolicy.canRestoreDraft(itemID: prompt.id, turnID: turn.id, threadID: "thread",
                                                       turns: turns, items: [prompt] + extra)
        }
        for status in [VPTurnStatus.failed, .interrupted, .limited] {
            target.status = status
            #expect(canRestore(target, extra: [.with { $0.turnID = target.id; $0.kind = .error }]))
        }
        for status in [VPTurnStatus.queued, .starting, .running, .waitingRequest, .completed, .unspecified] {
            target.status = status
            #expect(!canRestore(target))
        }
        target.status = .failed
        target.startedAtMs = 0
        #expect(canRestore(target))
        target.startedAtMs = 1000
        target.rollbackSessionID = "session"
        #expect(canRestore(target))
        for kind in [VPItemKind.userMessage, .assistantMessage, .reasoning, .command, .toolCall, .fileChange, .plan, .webSearch] {
            #expect(!canRestore(target, extra: [.with {
                $0.id = "extra"; $0.turnID = target.id; $0.kind = kind; $0.text = "partial"
            }]))
        }
        var later = target
        later.id = "later"
        later.ordinal = 2
        #expect(!canRestore(target, later: later))
        later.threadID = "parent"
        #expect(canRestore(target, later: later))
        #expect(!canRestore(later))
        target.changeStats = .with { $0.files = 1 }
        #expect(!canRestore(target))
        target.clearChangeStats()
        target.rolledBack = true
        #expect(!canRestore(target))
        target.rolledBack = false
        target.inputItemID = "other"
        #expect(!canRestore(target))
    }

    @Test func rollbackRequiresAcceptedTurnInActiveSessionAndSkipsRejectedStarts() {
        let instance = provider("rb", driver: "rb", rollback: true)
        var target = turn("first", ordinal: 1, instanceID: "rb", driver: "rb")
        target.rollbackSessionID = "current"
        var next = turn("second", ordinal: 2, instanceID: "rb", driver: "rb")
        next.status = .failed
        next.rollbackSessionID = ""
        func allowed(_ id: String) -> Bool {
            TurnRollbackPolicy.canRollback(turnID: id, activeSessionID: "current", threadSelection: selection("rb"),
                                           currentProvider: instance, providers: ["rb": instance],
                                           turns: [target.id: target, next.id: next], isBusy: false)
        }
        #expect(allowed(target.id))
        #expect(!allowed(next.id))
        next.rollbackSessionID = "different"
        #expect(!allowed(target.id))
        #expect(!allowed(next.id))
        next.rollbackSessionID = "current"
        #expect(allowed(next.id))
        next.rolledBack = true
        #expect(!allowed(next.id))
        #expect(allowed(target.id))
        target.status = .running
        #expect(!allowed(target.id))
    }

    private func provider(_ id: String, driver: String, rollback: Bool) -> VPProviderInstance {
        .with {
            $0.id = id
            $0.driver = driver
            $0.capabilities = .with { $0.rollback = rollback }
        }
    }

    private func turn(_ id: String, ordinal: UInt32, instanceID: String, driver: String, startedAtMs: Int64 = 1000) -> VPTurn {
        .with {
            $0.id = id
            $0.status = .completed
            $0.rollbackSessionID = "current"
            $0.ordinal = ordinal
            $0.driver = driver
            $0.startedAtMs = startedAtMs
            if !instanceID.isEmpty {
                $0.selection = .with { $0.instanceID = instanceID }
            }
        }
    }

    private func selection(_ instanceID: String) -> VPModelSelection {
        .with { $0.instanceID = instanceID }
    }

    @Test func nativeCompactionInvalidatesOnlyTurnsThroughItsBoundary() {
        let instance = provider("k", driver: "kimi", rollback: true)
        let before = turn("before", ordinal: 1, instanceID: "k", driver: "kimi")
        let after = turn("after", ordinal: 2, instanceID: "k", driver: "kimi")
        func allowed(_ id: String) -> Bool {
            TurnRollbackPolicy.canRollback(turnID: id, activeSessionID: "current", rollbackBlockedThrough: 1,
                                           threadSelection: selection("k"), currentProvider: instance, providers: ["k": instance],
                                           turns: [before.id: before, after.id: after], isBusy: false)
        }
        #expect(!allowed(before.id))
        #expect(allowed(after.id))
    }

    @Test func rejectsWhenProviderDoesNotSupportRollback() {
        let plain = provider("plain-1", driver: "plain", rollback: false)
        let turns = ["t1": turn("t1", ordinal: 1, instanceID: "plain-1", driver: "plain")]
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            activeSessionID: "current",
            threadSelection: selection("plain-1"),
            currentProvider: plain,
            providers: ["plain-1": plain],
            turns: turns,
            isBusy: false
        ))
    }

    @Test func rejectsWhenBusyOrUnstartedOrUnknown() {
        let rollbackable = provider("rb-1", driver: "rb", rollback: true)
        let turns = [
            "t1": turn("t1", ordinal: 1, instanceID: "rb-1", driver: "rb", startedAtMs: 1000),
            "t2": turn("t2", ordinal: 2, instanceID: "rb-1", driver: "rb", startedAtMs: 0),
        ]
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "t1",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            isBusy: false
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            isBusy: true
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t2",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            isBusy: false
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "missing",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            isBusy: false
        ))
    }

    @Test func rejectsTurnsFromOrBeforeDifferentOrNonRollbackProvider() {
        let rollbackable = provider("rb-1", driver: "rb", rollback: true)
        let plain = provider("plain-1", driver: "plain", rollback: false)
        let providers = ["rb-1": rollbackable, "plain-1": plain]

        // Turn 1 executed on plain provider, Turn 2 executed on rollback-capable provider.
        let mixedTurns = [
            "t1": turn("t1", ordinal: 1, instanceID: "plain-1", driver: "plain"),
            "t2": turn("t2", ordinal: 2, instanceID: "rb-1", driver: "rb"),
        ]
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: providers,
            turns: mixedTurns,
            isBusy: false
        ))
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "t2",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: providers,
            turns: mixedTurns,
            isBusy: false
        ))

        // Turn 1 on rollback-capable provider, Turn 2 routed to plain provider -> neither can roll back.
        let routedTurns = [
            "t1": turn("t1", ordinal: 1, instanceID: "rb-1", driver: "rb"),
            "t2": turn("t2", ordinal: 2, instanceID: "plain-1", driver: "plain"),
        ]
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: providers,
            turns: routedTurns,
            isBusy: false
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t2",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: providers,
            turns: routedTurns,
            isBusy: false
        ))
    }

    @Test @MainActor func sessionBoundaryItemsBlockEarlierTurnsWhileModelSwitchAllowsThem() {
        let rollbackable = provider("rb-1", driver: "rb", rollback: true)
        let turns = [
            "t1": turn("t1", ordinal: 1, instanceID: "rb-1", driver: "rb"),
            "t2": turn("t2", ordinal: 2, instanceID: "rb-1", driver: "rb"),
            "t3": turn("t3", ordinal: 3, instanceID: "rb-1", driver: "rb"),
        ]

        let items: [VPItem] = [
            .with { $0.id = "i1"; $0.turnID = "t1"; $0.kind = .assistantMessage; $0.text = "one" },
            .with {
                $0.id = "sw-model"; $0.turnID = "t2"; $0.kind = .agentSwitch
                $0.notice = .with { $0.code = "model.switched" }
            },
            .with { $0.id = "i2"; $0.turnID = "t2"; $0.kind = .assistantMessage; $0.text = "two" },
            .with {
                $0.id = "sw-sync"; $0.turnID = "t3"; $0.kind = .agentSwitch
                $0.notice = .with { $0.code = "context.sync" }
            },
            .with { $0.id = "i3"; $0.turnID = "t3"; $0.kind = .assistantMessage; $0.text = "three" },
        ]
        let presentation = TimelinePresentation(items, turns: turns)

        #expect(presentation.sessionBoundaryTurnOrdinals == [3])
        // t1 and t2 precede context.sync boundary at ordinal 3 -> blocked.
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            sessionBoundaryTurnOrdinals: presentation.sessionBoundaryTurnOrdinals,
            isBusy: false
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t2",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            sessionBoundaryTurnOrdinals: presentation.sessionBoundaryTurnOrdinals,
            isBusy: false
        ))
        // t3 is the boundary turn itself -> allowed.
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "t3",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            sessionBoundaryTurnOrdinals: presentation.sessionBoundaryTurnOrdinals,
            isBusy: false
        ))

        // Without context.sync, model.switched alone does not create a boundary.
        let modelOnlyItems = items.filter { $0.id != "sw-sync" }
        let modelOnlyPresentation = TimelinePresentation(modelOnlyItems, turns: turns)
        #expect(modelOnlyPresentation.sessionBoundaryTurnOrdinals.isEmpty)
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "t1",
            activeSessionID: "current",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            sessionBoundaryTurnOrdinals: modelOnlyPresentation.sessionBoundaryTurnOrdinals,
            isBusy: false
        ))
    }

    @Test func forkedThreadBlocksInheritedParentTurnsAndAllowsOwnTurns() {
        let codex = provider("codex-1", driver: "codex", rollback: true)
        let claude = provider("claude-1", driver: "claude", rollback: false)
        let parentTurn = VPTurn.with {
            $0.id = "parent-t5"
            $0.threadID = "thr_parent"
            $0.ordinal = 5
            $0.status = .completed
            $0.rollbackSessionID = "current"
            $0.startedAtMs = 1_000
            $0.driver = "claude"
            $0.selection = selection("claude-1")
        }
        let ownTurn = VPTurn.with {
            $0.id = "fork-t1"
            $0.threadID = "thr_fork"
            $0.ordinal = 1
            $0.status = .completed
            $0.rollbackSessionID = "current"
            $0.startedAtMs = 2_000
            $0.driver = "codex"
            $0.selection = selection("codex-1")
        }
        let turns = ["parent-t5": parentTurn, "fork-t1": ownTurn]
        let providers = ["codex-1": codex, "claude-1": claude]

        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "parent-t5",
            threadID: "thr_fork",
            activeSessionID: "current",
            threadSelection: selection("codex-1"),
            currentProvider: codex,
            providers: providers,
            turns: turns,
            isBusy: false
        ))
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "fork-t1",
            threadID: "thr_fork",
            activeSessionID: "current",
            threadSelection: selection("codex-1"),
            currentProvider: codex,
            providers: providers,
            turns: turns,
            sessionBoundaryTurnOrdinals: [1],
            sessionBoundaryTurnIDs: ["fork-t1"],
            isBusy: false
        ))
    }

    @Test func rollbackBarriersAreScopedToTheTurnThreadIncludingLegacyInputs() {
        let instance = provider("rb", driver: "rb", rollback: true)
        var turns: [String: VPTurn] = [:]
        func add(_ id: String, _ ordinal: UInt32, _ thread: String, provider: String = "rb") {
            var value = turn(id, ordinal: ordinal, instanceID: provider, driver: "rb")
            value.threadID = thread
            turns[id] = value
        }
        add("before", 1, "main")
        add("another", 2, "other")
        add("boundary", 3, "main")
        add("peer", 3, "main")
        add("last", 4, "main", provider: "")
        add("legacy", 2, "")
        add("cutoff", 5, "other", provider: "foreign")
        add("unstarted", 6, "main", provider: "foreign")
        turns["unstarted"]?.startedAtMs = 0
        add("rolled", 7, "main", provider: "foreign")
        turns["rolled"]?.rolledBack = true
        func eligible(_ ids: Set<String>?, thread: String? = "main") -> Set<String> {
            TurnRollbackPolicy.eligibleTurnIDs(threadID: thread, activeSessionID: "current", threadSelection: selection("rb"),
                                               currentProvider: instance, providers: ["rb": instance], turns: turns,
                                               sessionBoundaryTurnOrdinals: [4], sessionBoundaryTurnIDs: ids, isBusy: false)
        }
        #expect(eligible(["boundary"]) == ["boundary", "peer", "last", "legacy"])
        #expect(eligible([]) == ["before", "boundary", "peer", "last", "legacy"])
        #expect(eligible(nil) == ["last", "legacy"])
        #expect(eligible(["boundary"], thread: nil) == ["boundary", "peer", "last", "legacy"])
        turns["last"]?.rollbackSessionID = "other"
        #expect(eligible([]) == ["legacy"])
    }
}

@Suite struct ForkAndRetryPolicyTests {
    var provider = VPProviderInstance.with {
        $0.id = "pin_a"
        $0.state = .ready
        $0.models = [.with { $0.id = "original"; $0.isDefault = true }, .with { $0.id = "other" }]
    }
    var thread = VPThreadSummary.with {
        $0.id = "thread"; $0.forkThroughOrdinal = 4
        $0.selection = .with { $0.instanceID = "pin_a"; $0.model = "other" }
    }
    var input = VPItem.with {
        $0.id = "prompt"; $0.turnID = "turn"; $0.threadID = "thread"
        $0.ordinal = 2; $0.kind = .userMessage; $0.status = .completed; $0.text = "Test"
    }
    var turn = VPTurn.with {
        $0.id = "turn"; $0.inputItemID = "prompt"; $0.threadID = "thread"; $0.status = .completed
        $0.selection = .with { $0.instanceID = "pin_a"; $0.model = "original"; $0.options["effort"] = "high" }
    }

    func options(rollback: Bool = false, restore: Bool = false) -> TurnRetryOptions? {
        TurnRetryOptions(thread: thread, turn: turn, input: input, providers: [provider.id: provider],
                         canRollback: rollback, canRestoreDraft: restore)
    }

    @Test mutating func forkRequiresHistoryAndReadyProviderEvenWithoutNativeClone() {
        func allowed(_ connected: Bool = true) -> Bool {
            ThreadForkPolicy.canFork(thread, provider: provider, connected: connected, item: input, turn: turn)
        }
        #expect(!provider.capabilities.fork)
        #expect(allowed())
        #expect(!allowed(false))
        #expect(!ThreadForkPolicy.canFork(thread, provider: nil, connected: true))
        input.ordinal = 5
        #expect(!allowed())
        input.ordinal = 4
        input.kind = .assistantMessage
        input.status = .inProgress
        #expect(!allowed())
        input.status = .completed
        #expect(allowed())
        turn.rolledBack = true
        #expect(!allowed())
        input.turnID = ""
        #expect(allowed())
        thread.chatKind = .direct
        #expect(!allowed())
        thread.chatKind = .unspecified
        provider.state = .unsupported
        #expect(!allowed())
        provider.state = .ready
        thread.forkThroughOrdinal = 0
        #expect(!ThreadForkPolicy.canFork(thread, provider: provider, connected: true))
    }

    @Test mutating func sameRetryTracksOriginalModelAndAlternativesExcludeIt() throws {
        let retry = try #require(options(rollback: true))
        #expect(retry.canRetrySame && retry.usesRollback)
        #expect(retry.sameRoute == turn.selection)
        #expect(!retry.supports(turn.selection))
        #expect(retry.alternatives.flatMap(\.choices).map(\.selection.model) == ["other"])
        #expect(options()?.canRetrySame == false)
        provider.models[1].hidden = true
        #expect(options() == nil)
        provider.state = .unsupported
        #expect(options(rollback: true) == nil)
    }

    @Test mutating func directRetryRequiresAnUnacceptedAndUnansweredFailure() {
        provider.models.removeLast()
        turn.status = .failed
        #expect(options(restore: true) == nil)
        turn.retryWithoutRollback = true
        #expect(options() == nil)
        #expect(options(restore: true)?.canRetrySame == true)
        input.status = .interrupted
        #expect(options(restore: true) == nil)
        input.status = .completed
        input.id = "steer"
        #expect(options(restore: true) == nil)
        input.id = turn.inputItemID
        input.text = " "
        #expect(options(restore: true) == nil)
        input.attachments = [.with { $0.fileName = "notes" }]
        #expect(options(restore: true)?.canRetrySame == true)
        turn.rolledBack = true
        #expect(options(rollback: true, restore: true) == nil)
    }

    @Test mutating func chatDelegationAndStaleTurnsCannotBeRerouted() {
        thread.chatKind = .group
        #expect(options() == nil)
        thread.chatKind = .unspecified
        thread.roleID = "role"
        #expect(options() == nil)
        thread.roleID = ""
        thread.settling = true
        #expect(options(rollback: true) == nil)
        thread.settling = false
        turn.threadID = "parent"
        #expect(options(rollback: true) == nil)
    }
}
