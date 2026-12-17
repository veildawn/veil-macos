import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct TimelinePagingTests {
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

    // Use only generated history. The Mac first subscribes to 40 items,
    // backfills to 200 and loads older pages of 100 on demand.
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
