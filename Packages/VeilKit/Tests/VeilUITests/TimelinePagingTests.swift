import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct TimelinePagingTests {
    @Test func delegationDeliveriesGroupOnlyAdjacentSiblingsAndRemainSearchable() {
        func delivery(_ id: String, _ turn: String, member: Bool = false) -> VPItem {
            .with {
                $0.id = id
                $0.turnID = turn
                $0.kind = .notice
                $0.status = .completed
                $0.notice.code = "role.returned"
                $0.notice.args = ["thread": "child-\(id)", "role": "role-\(id)"]
                if member { $0.notice.args["member"] = "Member" }
            }
        }
        let rows = [delivery("a", "1"), delivery("b", "1"), delivery("c", "2"), delivery("d", "2", member: true),
                    delivery("e", "2"), VPItem.with { $0.id = "msg"; $0.kind = .assistantMessage; $0.turnID = "2" },
                    delivery("f", "2"), delivery("g", "2")]
        let timeline = TimelinePresentation(rows)
        let groups = timeline.deliveryGroups
        #expect(groups.hidden == ["b", "g"])
        #expect(groups.batches["a"]?.map(\.id) == ["a", "b"])
        #expect(groups.batches["f"]?.map(\.id) == ["f", "g"])
        #expect(timeline.stackRows(expandedTurns: [], omitting: groups.hidden).map(\.id) == ["a", "c", "d", "e", "msg", "f"])
        #expect(timeline.stackRows(expandedTurns: []).map(\.id) == rows.map(\.id))
        #expect(TimelineSearch.matches(timeline.rows[1].value, needle: "role-b"))
        #expect(TimelinePresentation(rows, chat: .init()).deliveryGroups.batches.isEmpty)
        var failed = delivery("failed", "a")
        failed.notice.args["outcome"] = "failed"
        var success = delivery("ready", "a")
        success.notice.args["outcome"] = "completed"
        #expect(TimelinePresentation([failed]).deliveryGroups.batches["failed"] == [failed])
        let mixed = TimelinePresentation([success, failed]).deliveryGroups
        #expect(mixed.batches["ready"] == [success, failed])
        #expect(mixed.hidden == ["failed"])
        failed.status = .failed
        #expect(TimelinePresentation([success, failed]).deliveryGroups.hidden.isEmpty)
    }

    @Test func historyPrefetchLoadsBeforeTopWithoutFightingBottomOrRestore() {
        let metrics = ScrollViewportMetrics(contentHeight: 4_000, viewportHeight: 800, visibleMinY: 500, visibleMaxY: 1_300)
        #expect(HistoryPrefetch.shouldLoad(metrics: metrics, hasMoreBefore: true, isFollowingBottom: false, isRestoring: false))
        #expect(!HistoryPrefetch.shouldLoad(metrics: metrics, hasMoreBefore: true, isFollowingBottom: true, isRestoring: false))
        #expect(!HistoryPrefetch.shouldLoad(metrics: metrics, hasMoreBefore: true, isFollowingBottom: false, isRestoring: true))
        #expect(!HistoryPrefetch.shouldLoad(metrics: metrics, hasMoreBefore: false, isFollowingBottom: false, isRestoring: false))

        let farFromTop = ScrollViewportMetrics(contentHeight: 8_000, viewportHeight: 800, visibleMinY: 3_000, visibleMaxY: 3_800)
        #expect(!HistoryPrefetch.shouldLoad(metrics: farFromTop, hasMoreBefore: true, isFollowingBottom: false, isRestoring: false))
        let beforeBottomJump = ScrollViewportMetrics(contentHeight: 4_000, viewportHeight: 800, visibleMinY: 0, visibleMaxY: 800)
        #expect(!HistoryPrefetch.shouldLoad(metrics: beforeBottomJump, hasMoreBefore: true, isFollowingBottom: true, isRestoring: false))
    }

    @Test func shortHistoryLoadsWithoutScrollingAndStopsWhenFilled() {
        for height: CGFloat in [700, 800] {
            let fits = ScrollViewportMetrics(contentHeight: height, viewportHeight: 800, visibleMinY: 0, visibleMaxY: 800)
            for following in [true, false] {
                #expect(HistoryPrefetch.shouldLoad(metrics: fits, hasMoreBefore: true, isFollowingBottom: following, isRestoring: false))
                #expect(!HistoryPrefetch.shouldLoad(metrics: fits, hasMoreBefore: false, isFollowingBottom: following, isRestoring: false))
                #expect(!HistoryPrefetch.shouldLoad(metrics: fits, hasMoreBefore: true, isFollowingBottom: following, isRestoring: true))
            }
        }
        let filled = ScrollViewportMetrics(contentHeight: 950, viewportHeight: 800, visibleMinY: 150, visibleMaxY: 950)
        #expect(!HistoryPrefetch.shouldLoad(metrics: filled, hasMoreBefore: true, isFollowingBottom: true, isRestoring: false))
        let unmounted = ScrollViewportMetrics(contentHeight: 0, viewportHeight: 0, visibleMinY: 0, visibleMaxY: 0)
        #expect(!HistoryPrefetch.shouldLoad(metrics: unmounted, hasMoreBefore: true, isFollowingBottom: true, isRestoring: false))
    }

    @Test(arguments: [127, 327])
    func foldedTurnLoadsItsPromptWithoutAnotherGeometryEvent(itemCount: Int) async {
        let turn = VPTurn.with { $0.id = "turn"; $0.status = .completed }
        var items = imported([.userMessage] + Array(repeating: .toolCall, count: itemCount - 2) + [.assistantMessage])
        for i in items.indices { items[i].turnID = turn.id }
        var model = ThreadModel()
        model.apply(.with {
            $0.snapshot.turns = [turn]
            $0.snapshot.items = Array(items.suffix(40))
            $0.snapshot.hasMoreBefore_p = true
        }, seq: 1)
        let tail = TimelinePresentation(model.timeline, turns: model.turns)
        #expect(tail.userMessages.isEmpty)
        #expect(tail.turnFoldsByAnchor.count == 1)

        let metrics = ScrollViewportMetrics(contentHeight: 400, viewportHeight: 800, visibleMinY: 0, visibleMaxY: 800)
        var pages = 0
        await HistoryPrefetch.loadWhileNeeded(shouldLoad: {
            HistoryPrefetch.shouldLoad(metrics: metrics, hasMoreBefore: model.hasMoreBefore, isFollowingBottom: true, isRestoring: false)
        }) {
            let end = items.count - model.order.count
            let start = max(0, end - 100)
            model.prepend(.with {
                $0.items = Array(items[start..<end])
                $0.hasMoreBefore_p = start > 0
            })
            pages += 1
            return true
        }

        let filled = TimelinePresentation(model.timeline, turns: model.turns)
        #expect(pages == (itemCount == 127 ? 1 : 3))
        #expect(filled.userMessages.map(\.id) == [items[0].id])
        #expect(filled.turnFoldsByAnchor.count == 1)
        #expect(model.order == items.map(\.id))
    }

    @Test func automaticHistoryRetriesBackOff() {
        let metrics = ScrollViewportMetrics(contentHeight: 700, viewportHeight: 800, visibleMinY: 0, visibleMaxY: 800)
        #expect(!HistoryPrefetch.shouldLoad(metrics: metrics, hasMoreBefore: true, isFollowingBottom: true, isRestoring: false, isLoading: true))
        let now = ContinuousClock.now
        let backoff = now + HistoryPrefetch.retryDelay(consecutiveFailures: 1)
        #expect(!HistoryPrefetch.shouldLoad(metrics: metrics, hasMoreBefore: true, isFollowingBottom: true, isRestoring: false, backoffUntil: backoff, now: now))
        #expect(HistoryPrefetch.shouldLoad(metrics: metrics, hasMoreBefore: true, isFollowingBottom: true, isRestoring: false, backoffUntil: backoff, now: backoff))
        #expect(HistoryPrefetch.retryDelay(consecutiveFailures: 1) == .seconds(1))
        #expect(HistoryPrefetch.retryDelay(consecutiveFailures: 1) < HistoryPrefetch.retryDelay(consecutiveFailures: 3))
        #expect(HistoryPrefetch.retryDelay(consecutiveFailures: 9) == HistoryPrefetch.retryDelay(consecutiveFailures: 4))
    }

    @Test func growingActivityMatchesFreshLayoutAcrossBatchesAndPages() throws {
        func step(_ ordinal: UInt64, _ kind: VPItemKind) -> VPItem {
            .with {
                $0.id = "step-\(ordinal)"; $0.ordinal = ordinal; $0.turnID = "live"
                $0.kind = kind; $0.status = .inProgress
            }
        }
        let thought = step(20, .reasoning)
        var model = ThreadModel()
        model.prepend(.with { $0.items = [thought] })
        var view = TimelinePresentation(model.timeline, activeTurnID: "live")
        let row = try #require(view.rows.last)
        func apply(_ delta: VPThreadDelta) throws {
            let version = row.version
            model.apply(.with { $0.delta = delta }, seq: 0)
            let changed = try #require(view.patchRows(delta, items: model.items, order: model.order))
            #expect(changed.count == 1 && changed.first === row)
            #expect(row.version == version + 1)
            let fresh = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: "live")
            #expect(view.rows.map(\.value) == fresh.rows.map(\.value))
            #expect(view.runningTurns == fresh.runningTurns)
            #expect(view.settledWorkCount == fresh.settledWorkCount)
            #expect(view.liveTrailingActivityRowID == fresh.liveTrailingActivityRowID)
            #expect(view.workingAnchorRowID == fresh.workingAnchorRowID)
            #expect(view.turnFoldsByAnchor == fresh.turnFoldsByAnchor)
            for id in model.order { #expect(view.scrollRowID(for: id) == fresh.scrollRowID(for: id)) }
        }

        var first = step(21, .command)
        var second = step(22, .command)
        try apply(.with {
            $0.items = [second, first, second]
            $0.appends = [.with { $0.itemID = thought.id; $0.text = "Checking files" }]
        })
        let prefix = model.prepend(makePage(0))
        let older = try #require(prefix)
        view = try #require(view.prepending(older, turns: model.turns, activeTurnID: "live", chat: nil))
        first.status = .completed
        var next = step(23, .reasoning)
        try apply(.with { $0.items = [first, next] })
        try apply(.with { $0.appends = [.with { $0.itemID = next.id; $0.text = "Read results" }] })
        next.status = .completed
        try apply(.with { $0.items = [next] })
        second.status = .failed
        try apply(.with { $0.items = [second] })
        #expect(view.runningTurns.isEmpty)
        #expect(TimelineSearch.matches(row.value, needle: "results"))
    }

    @Test func sourceToolsCanExtendTheLiveActivityIncrementally() throws {
        func source(_ id: String, _ ordinal: UInt64, _ kind: VPItemKind, _ status: VPItemStatus) -> VPItem {
            .with {
                $0.id = id; $0.ordinal = ordinal; $0.turnID = "live"
                $0.kind = kind; $0.status = status
                if kind == .toolCall {
                    $0.toolCall.tool = "read_file"
                    $0.toolCall.argumentsSummary = "Sources/Example.swift"
                } else if kind == .webSearch {
                    $0.text = "swift concurrency"
                }
            }
        }

        var model = ThreadModel()
        let first = source("tool-1", 1, .toolCall, .completed)
        model.prepend(.with { $0.items = [first] })
        let view = TimelinePresentation(model.timeline, activeTurnID: "live")
        let row = try #require(view.rows.last)
        var itemMap = [first.id: first]
        var order = [first.id]

        var tool = source("tool-2", 2, .toolCall, .inProgress)
        var delta = VPThreadDelta.with {
            $0.appends = [.with { $0.itemID = tool.id }]
        }
        itemMap[tool.id] = tool
        order.append(tool.id)
        let changed = try #require(view.patchRows(delta, items: itemMap, order: order))
        #expect(changed.first === row)
        #expect(view.sources.map(\.id) == [first.id, tool.id])
        #expect(view.runningTurns == ["live"])

        tool.status = .completed
        itemMap[tool.id] = tool
        delta = VPThreadDelta.with { $0.items = [tool] }
        _ = try #require(view.patchRows(delta, items: itemMap, order: order))
        #expect(view.runningTurns.isEmpty)
        #expect(view.settledWorkCount == 2)

        let search = source("search-3", 3, .webSearch, .completed)
        delta = VPThreadDelta.with { $0.appends = [.with { $0.itemID = search.id }] }
        itemMap[search.id] = search
        order.append(search.id)
        _ = try #require(view.patchRows(delta, items: itemMap, order: order))
        let fresh = TimelinePresentation([first, tool, search], activeTurnID: "live")
        #expect(view.rows.map(\.value) == fresh.rows.map(\.value))
        #expect(view.sources == fresh.sources)
        #expect(view.settledWorkCount == fresh.settledWorkCount)
    }

    @Test func ambiguousActivityUpdatesRequireRebuildWithoutPartialChanges() throws {
        let thought = VPItem.with {
            $0.id = "thought"; $0.ordinal = 2; $0.turnID = "live"; $0.kind = .reasoning; $0.status = .inProgress
        }
        let command = VPItem.with {
            $0.id = "command"; $0.ordinal = 3; $0.turnID = "live"; $0.kind = .command; $0.status = .completed
        }
        let view = TimelinePresentation([thought], activeTurnID: "live")
        let row = try #require(view.rows.last)
        let version = row.version
        var blank = thought
        blank.status = .completed
        var edit = command
        edit.kind = .fileChange
        var other = command
        other.turnID = "another"
        var earlier = command
        earlier.ordinal = 1
        for updates in [[blank], [blank, edit], [blank, other], [blank, earlier]] {
            let items = Dictionary(uniqueKeysWithValues: updates.map { ($0.id, $0) })
            let order = updates.sorted { $0.ordinal < $1.ordinal }.map(\.id)
            #expect(view.patchRows(.with { $0.items = updates }, items: items, order: order) == nil)
        }
        let delta = VPThreadDelta.with { $0.items = [command] }
        #expect(view.patchRows(delta, items: [command.id: command], order: [thought.id, "plan", command.id]) == nil)
        #expect(row.version == version)
        #expect(view.runningTurns == ["live"])
        #expect(view.settledWorkCount == 0)
        #expect(view.scrollRowID(for: command.id) == nil)
    }

    @Test func partialImportStartsAtPromptAndEarlierPageRestoresAllSteps() {
        let items = (1...150).map { index in
            VPItem.with {
                $0.id = "item-\(index)"
                $0.ordinal = UInt64(index)
                $0.kind = index == 1 || index == 125 ? .userMessage : .assistantMessage
                $0.text = "Message"
            }
        }
        var page = VPThreadPageResponse.with { $0.items = Array(items.dropFirst(10)) }
        let original = page.items
        TimelinePresentation.alignHistoryPage(&page)
        #expect(page.items == original)
        page.hasMoreBefore_p = true
        page.items[0].turnID = "live"
        TimelinePresentation.alignHistoryPage(&page)
        #expect(page.items.count == original.count)
        page.items = Array(original.prefix(80))
        page.items[0].kind = .userMessage
        page.items[0].historyAnswers = [VPHistoryAnswer()]
        #expect(!TimelinePresentation.alignHistoryPage(&page))
        #expect(page.items.count == 80)
        page.items = original
        #expect(TimelinePresentation.alignHistoryPage(&page))
        #expect(page.items.first?.ordinal == 125)
        var model = ThreadModel()
        model.prepend(page)
        #expect(model.hasMoreBefore)
        model.prepend(.with { $0.items = Array(items.prefix(124)) })
        #expect(model.order == items.map(\.id))
        #expect(!model.hasMoreBefore)
    }

    private func makePage(_ index: Int) -> VPThreadPageResponse {
        let kinds: [VPItemKind] = [.userMessage, .agentSwitch, .command, .fileChange, .webSearch,
                                   .toolCall, .notice, .reasoning, .plan, .assistantMessage]
        let id = "turn-\(index)"
        return .with { page in
            page.turns = [.with { $0.id = id; $0.ordinal = UInt32(index); $0.status = .completed }]
            page.items = kinds.enumerated().map { offset, kind in
                .with {
                    $0.id = "\(id)-\(offset)"
                    $0.ordinal = UInt64(10 * index + offset + 1)
                    $0.turnID = id
                    $0.kind = kind
                    $0.status = .completed
                    $0.text = "body"
                    if kind == .agentSwitch { $0.notice.code = index.isMultiple(of: 2) ? "context.sync" : "agent.switched" }
                    if kind == .notice { $0.notice.code = "compaction" }
                    if kind == .plan && index.isMultiple(of: 2) { $0.plan.explanation = "plan" }
                    if kind == .toolCall { $0.toolCall.subagent = .init() }
                }
            }
        }
    }

    @Test func independentTurnsMatchFreshLayoutAndKeepLiveRows() throws {
        for chat: ChatTimelineRules? in [nil, .init(resetOrdinal: 12)] {
            var model = ThreadModel()
            var last = makePage(5)
            last.turns[0].status = .running
            last.items[9].status = .inProgress
            model.prepend(last)
            let active = last.turns[0].id
            var view = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: active, chat: chat)
            let anchor = try #require(view.rows.last)
            for index in (0..<5).reversed() {
                let inserted = model.prepend(makePage(index))
                let older = try #require(inserted)
                view = try #require(view.prepending(older, turns: model.turns, activeTurnID: active, chat: chat))
                let fresh = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: active, chat: chat)
                #expect(view.rows.map(\.value) == fresh.rows.map(\.value))
                #expect(view.rows.last === anchor)
                #expect(view.userMessages == fresh.userMessages)
                for (index, message) in fresh.userMessages.enumerated() {
                    #expect(view.userMessageIndex(for: message.id) == index)
                }
                #expect(view.userMessageIndex(for: "turn-5-3") == nil)
                #expect(view.fileItems == fresh.fileItems)
                #expect(view.sources == fresh.sources)
                #expect(view.settledWorkCount == fresh.settledWorkCount)
                #expect(view.turnFoldsByAnchor == fresh.turnFoldsByAnchor)
                #expect(view.sessionBoundaryTurnIDs == fresh.sessionBoundaryTurnIDs)
                #expect(view.latestPlan == fresh.latestPlan)
                #expect(view.terminalAssistantItemIDs == fresh.terminalAssistantItemIDs)
                #expect(view.streamingReplyTurns == fresh.streamingReplyTurns)
                #expect(view.workingAnchorRowID == fresh.workingAnchorRowID)
            }
            for id in ["turn-5-9", "turn-5-0", "turn-3-3", "turn-4-4"] {
                var item = try #require(model.items[id])
                item.text += " updated"
                model.items[id] = item
                let delta = VPThreadDelta.with { $0.items = [item] }
                #expect(view.patchRows(delta, items: model.items) != nil)
            }
            let fresh = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: active, chat: chat)
            #expect(view.rows.map(\.value) == fresh.rows.map(\.value))
            #expect(view.userMessages == fresh.userMessages)
            #expect(view.fileItems == fresh.fileItems)
            #expect(view.sources == fresh.sources)
        }
    }

    @Test func changedRulesAndInterruptedTurnsRequireRegrouping() {
        let previous = makePage(2)
        let view = TimelinePresentation(previous.items, activeTurnID: "turn-2", chat: .init())
        var page = makePage(1)
        #expect(view.prepending(page.items, turns: [:], activeTurnID: nil, chat: .init()) == nil)
        #expect(view.prepending(page.items, turns: [:], activeTurnID: "turn-2", chat: .init(resetOrdinal: 10)) == nil)
        page.turns[0].status = .interrupted
        #expect(view.prepending(page.items, turns: ["turn-1": page.turns[0]], activeTurnID: "turn-2", chat: .init()) == nil)
    }

    @Test func sharedTurnsAndReorderedPagesRequireRegrouping() throws {
        var model = ThreadModel()
        let page = makePage(1)
        model.prepend(.with { $0.items = Array(page.items.suffix(7)) })
        let view = TimelinePresentation(model.timeline)
        let inserted = model.prepend(.with { $0.items = Array(page.items.prefix(3)) })
        let prefix = try #require(inserted)
        #expect(view.prepending(prefix, turns: [:], activeTurnID: nil, chat: nil) == nil)
        #expect(model.prepend(page) == nil)
        #expect(model.prepend(.with { $0.items = makePage(0).items.reversed() }) == nil)
        #expect(model.timeline.map(\.ordinal) == Array(1...20).map(UInt64.init))
    }

    private func imported(_ kinds: [VPItemKind]) -> [VPItem] {
        kinds.enumerated().map { index, kind in
            .with {
                $0.id = "import-\(index)"
                $0.ordinal = UInt64(index + 1)
                $0.kind = kind
                $0.status = .completed
                $0.text = "sample"
                if kind == .toolCall { $0.toolCall.tool = "read" }
            }
        }
    }

    @Test func importedToolFailuresStaySearchableAcrossPages() throws {
        var rows = imported([.userMessage, .command] + Array(repeating: .assistantMessage, count: 502))
        for i in 2..<502 { rows[i].text = "> [!ERROR]\n> Bash" }
        rows[501].text = "> [!ERROR]\n> mcp__example__lookup"
        rows[502].text = "> [!ERROR]\n> Check the configuration"
        rows[503].text = "Final reply"
        let base = TimelinePresentation(Array(rows[205...]))
        let view = try #require(base.prepending(Array(rows[..<205]), turns: [:], activeTurnID: nil, chat: nil))
        #expect(view.rows.map(\.value) == TimelinePresentation(rows).rows.map(\.value))
        #expect(view.rows.count == 4)
        guard case let .activity(group) = view.rows[1].value else { Issue.record("Missing activity group"); return }
        #expect(group.historyFailureCount == 500)
        #expect(group.detailItems.count == 501)
        #expect(view.scrollRowID(for: rows[501].id) == rows[1].id)
        #expect(TimelineSearch.matchingRowIDs(in: view.rows.map(\.value), query: "lookup") == [rows[1].id])
        #expect(!view.isRowHidden(rows[502].id, expandedTurns: []))
        rows[2].turnID = "live"
        #expect(!rows[2].joinsActivity)
    }

    @Test func importedRepliesFoldAcrossEveryPageBoundary() throws {
        var rows = imported([.userMessage, .assistantMessage, .command, .assistantMessage, .toolCall,
                             .assistantMessage, .userMessage, .assistantMessage])
        rows[0].createdAtMs = 1000
        rows[3].text = "> [!PLAN]\n> A plan"
        rows[5].createdAtMs = 5500
        rows[5].text = "Final"
        let view = TimelinePresentation(rows)
        let fold = try #require(view.turnFoldsByAnchor[rows[1].id])
        #expect(fold.completedAtMs - fold.startedAtMs == 4500)
        #expect(fold.hiddenRowIDs == [rows[1].id, rows[2].id, rows[4].id])
        #expect(view.answerPreview(after: rows[0].id) == "Final")
        #expect(view.isRowHidden(rows[2].id, expandedTurns: []))
        #expect(!view.isRowHidden(rows[2].id, expandedTurns: [fold.turnID]))
        for split in 1..<rows.count {
            let base = TimelinePresentation(Array(rows[split...]))
            let joined = try #require(base.prepending(Array(rows[..<split]), turns: [:], activeTurnID: nil, chat: nil))
            #expect(joined.turnFoldsByAnchor == view.turnFoldsByAnchor)
            #expect(joined.stackRows(expandedTurns: []).map(\.id) == view.stackRows(expandedTurns: []).map(\.id))
        }
    }

    @Test func screenshotsAndTypedAnswersStayAccessibleWithinOneExchange() throws {
        var rows = imported([.userMessage, .toolCall, .userMessage, .command, .assistantMessage])
        rows[1].attachments = [.with { $0.fileName = "demo.png" }]
        rows[2].historyAnswers = [.with { $0.answer = "Yes" }]
        let view = TimelinePresentation(rows)
        let fold = try #require(view.turnFoldsByAnchor[rows[1].id])
        #expect(!view.isRowHidden(rows[2].id, expandedTurns: []))
        #expect(view.readingRowID(for: rows[1].id, expandedTurns: []) == fold.id)
        #expect(view.readingRowID(for: fold.id, expandedTurns: []) == fold.id)
        #expect(view.readingRowID(for: fold.id, expandedTurns: [fold.turnID]) == rows[1].id)
        #expect(view.readingRowID(for: rows[1].id, expandedTurns: [fold.turnID]) == rows[1].id)
        let base = TimelinePresentation(Array(rows.suffix(2)))
        let joined = try #require(base.prepending(Array(rows.prefix(3)), turns: [:], activeTurnID: nil, chat: nil))
        #expect(joined.turnFoldsByAnchor == view.turnFoldsByAnchor)
    }

    @Test func railCoversBothEdgesAndSearchPreservesLinks() throws {
        let scale = TimelineScale(count: 1000, availableHeight: 316)
        #expect(scale.marks == 61)
        #expect(scale.index(at: -2) == 0)
        #expect(scale.index(at: scale.height + 12) == 999)
        #expect(scale.mark(for: 999) == scale.marks - 1)
        #expect(TimelineScale(count: 0, availableHeight: 0).index(at: 1) == 0)
        var input = AttributedString("🌲 BlueBERRY 蓝莓 blueberry")
        input.link = URL(string: "https://example.com")
        let result = TimelineHighlight.apply(to: input, query: " blueberry ")
        #expect(result.runs.filter { $0.backgroundColor != nil }.count == 2)
        #expect(result.link == input.link)
        #expect(input.backgroundColor == nil)
        #expect(TimelineHighlight.ranges(in: String(input.characters), query: "蓝莓").count == 1)
    }

    @Test func importedActivityCrossingPagesKeepsAnchorsAndPatchOffsets() throws {
        var items = imported([.userMessage, .reasoning, .toolCall, .command, .toolCall, .assistantMessage])
        var view = TimelinePresentation(Array(items.suffix(2)))
        let answer = try #require(view.rows.last)
        for start in [3, 2, 1, 0] {
            let prefix = [items[start]]
            view = try #require(view.prepending(prefix, turns: [:], activeTurnID: nil, chat: nil))
            let fresh = TimelinePresentation(Array(items[start...]))
            #expect(view.rows.map(\.value) == fresh.rows.map(\.value))
            #expect(view.stackRows(expandedTurns: []).map(\.id) == fresh.rows.map(\.id))
            #expect(view.userMessages == fresh.userMessages)
            #expect(view.sources == fresh.sources)
            #expect(view.settledWorkCount == fresh.settledWorkCount)
            #expect(view.terminalAssistantItemIDs == fresh.terminalAssistantItemIDs)
            #expect(view.rows.last === answer)
            #expect(view.scrollRowID(for: "import-4") == items[max(start, 1)].id)
        }
        #expect(view.scrollRowID(for: "missing") == nil)
        for offset in [0, 1, 2, 4, 5] {
            items[offset].text += " edited"
            if items[offset].kind == .toolCall { items[offset].toolCall.argumentsSummary = "new argument" }
            let item = items[offset]
            let delta = VPThreadDelta.with { $0.items = [item] }
            let changed = try #require(view.patchRows(delta, items: [item.id: item]))
            #expect(changed.count == 1)
            let fresh = TimelinePresentation(items)
            #expect(view.rows.map(\.value) == fresh.rows.map(\.value))
            #expect(view.sources == fresh.sources)
            #expect(view.userMessages == fresh.userMessages)
        }
    }

    @Test func importedHistoryBeforeALiveTurnPreservesTheStreamingRow() throws {
        var live = makePage(1)
        live.turns[0].status = .running
        live.items[9].status = .inProgress
        let turn = live.turns[0]
        let turns = [turn.id: turn]
        let old = TimelinePresentation(live.items, turns: turns, activeTurnID: turn.id)
        let row = try #require(old.rows.last)
        let history = imported([.userMessage, .command, .assistantMessage, .toolCall])
        let view = try #require(old.prepending(history, turns: turns, activeTurnID: turn.id, chat: nil))
        #expect(view.rows.last === row)
        #expect(view.workingAnchorRowID == old.workingAnchorRowID)
        #expect(view.rows.map(\.value) == TimelinePresentation(history + live.items, turns: turns, activeTurnID: turn.id).rows.map(\.value))
        var message = live.items[9]
        message.text += " streamed"
        let delta = VPThreadDelta.with { $0.appends = [.with { $0.itemID = message.id }] }
        let changed = try #require(view.patchRows(delta, items: [message.id: message]))
        #expect(changed.first === row)
        #expect(row.value == .assistant(message))
    }

    @Test func ambiguousImportedEdgesFallBackToFullLayout() {
        var suffix = imported([.reasoning, .assistantMessage])
        suffix[0].text = " "
        let view = TimelinePresentation(suffix)
        var prefix = imported([.command])
        prefix[0].id = "earlier"
        #expect(view.prepending(prefix, turns: [:], activeTurnID: nil, chat: nil) == nil)
        prefix[0].status = .inProgress
        #expect(TimelinePresentation().prepending(prefix, turns: [:], activeTurnID: nil, chat: nil) == nil)
    }

    // Use generated history and a fixed page sequence for comparable timings.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"))
    func compareImportedPages() {
        let activity: [VPItemKind] = [.command, .reasoning, .toolCall]
        let pattern = [.userMessage] + Array(repeating: activity, count: 17).flatMap { $0 } + [.assistantMessage]
        let items = imported(Array(repeating: pattern, count: 60).flatMap { $0 })
        let expected = TimelinePresentation(items)
        for incremental in [false, true] {
            var view = TimelinePresentation()
            var model = ThreadModel()
            var end = items.count
            var samples: [Duration] = []
            while end > 0 {
                let limit = samples.isEmpty ? 40 : (samples.count < 3 ? 80 : 100)
                let start = max(0, end - limit)
                let page = VPThreadPageResponse.with { $0.items = Array(items[start..<end]) }
                let clock = ContinuousClock.now
                let prefix = model.prepend(page)
                if incremental, !samples.isEmpty {
                    guard let prefix, let merged = view.prepending(prefix, turns: [:], activeTurnID: nil, chat: nil) else {
                        Issue.record("Unexpected full rebuild for an imported page")
                        return
                    }
                    view = merged
                } else {
                    view = TimelinePresentation(model.timeline, reusing: view)
                }
                samples.append(clock.duration(to: .now))
                end = start
            }
            #expect(view.rows.map(\.value) == expected.rows.map(\.value))
            let pages = samples.dropFirst(3).sorted()
            print("THR-02 imported incremental=\(incremental) p50=\(pages[pages.count / 2]) p95=\(pages[(pages.count - 1) * 95 / 100])")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"))
    func compareTenThousandItems() throws {
        let pages = stride(from: 990, through: 0, by: -10).map { start in
            let batch = (start..<(start + 10)).map(makePage)
            return VPThreadPageResponse.with { $0.items = batch.flatMap(\.items); $0.turns = batch.flatMap(\.turns) }
        }
        for incremental in [false, true] {
            var model = ThreadModel()
            var view = TimelinePresentation()
            var times: [Duration] = []
            for page in pages {
                let start = ContinuousClock.now
                let prefix = model.prepend(page)
                if incremental, let prefix, let merged = view.prepending(prefix, turns: model.turns, activeTurnID: nil, chat: nil) {
                    view = merged
                } else {
                    view = TimelinePresentation(model.timeline, turns: model.turns, reusing: view)
                }
                times.append(start.duration(to: .now))
            }
            #expect(view.userMessages.count == 1000)
            print("THR-02 incremental=\(incremental) p50=\(times.sorted()[49]) p95=\(times.sorted()[94])")
        }
    }
}
