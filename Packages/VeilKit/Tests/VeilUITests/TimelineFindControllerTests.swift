import Testing
import VeilProtocol
@testable import VeilUI

@MainActor @Suite struct TimelineFindControllerTests {
    private func message(_ id: String, _ text: String) -> VPItem {
        .with {
            $0.id = id
            $0.kind = .assistantMessage
            $0.status = .inProgress
            $0.text = text
        }
    }

    @Test func snapshotWithSameIDsAndVersionsCanChangeSearchResults() {
        let find = TimelineFindController()
        let initial = TimelinePresentation([message("first", "match"), message("last", "other")])
        find.open(presentation: initial, workspaceRoot: nil)
        find.setQuery("match", presentation: initial, workspaceRoot: nil)
        #expect(find.matches == ["first"])
        let replacement = TimelinePresentation([message("first", "other"), message("last", "match")])
        #expect(initial.rows.map(\.version) == replacement.rows.map(\.version))
        find.applyRebuiltPresentation(replacement, workspaceRoot: nil)
        #expect(find.matches == ["last"])
        #expect(find.currentIndex == 0)
        find.setQuery("match", presentation: initial, workspaceRoot: nil)
        #expect(find.matches == ["first"])
    }

    @Test func longMessageOffsetsFollowTheFirstMatchAndResetWithTheQuery() throws {
        let find = TimelineFindController()
        let prefix = String(repeating: "测试 🔎 ", count: 210)
        let source = prefix + "Needle" + prefix + "needle"
        let timeline = TimelinePresentation([message("long", source), message("short", "needle")])
        find.open(presentation: timeline, workspaceRoot: nil)
        find.setQuery("needle", presentation: timeline, workspaceRoot: nil)
        #expect(find.matchFraction(for: "long") == Double(prefix.utf8.count) / Double(source.utf8.count))
        #expect(find.matchFraction(for: "short") == nil)
        let update = message("long", "needle" + source)
        let rows = try #require(timeline.patchRows(.with { $0.items = [update] }, items: [update.id: update]))
        find.applyPatchedRows(rows, workspaceRoot: nil)
        #expect(find.matchFraction(for: "long") == 0)
        find.editQuery("other")
        #expect(find.matchFraction(for: "long") == nil)
    }

    @Test func largeStreamingReplyCoalescesChangesDuringSearchWithoutSelectingStaleResults() async throws {
        let find = TimelineFindController()
        let body = String(repeating: "较长的消息内容 ", count: 8_000)
        let initial = TimelinePresentation([message("live", body), message("other", "needle")])
        find.open(presentation: initial, workspaceRoot: nil)
        var first: String?
        find.setQuery("needle", presentation: initial, workspaceRoot: nil) { first = $0 }
        #expect(first == nil)
        for suffix in ["needle", "gone", "NEEDLE"] {
            let update = message("live", body + suffix)
            let changes = try #require(initial.patchRows(.with { $0.items = [update] }, items: [update.id: update]))
            find.applyPatchedRows(changes, workspaceRoot: nil)
        }
        #expect(await find.selectNewMatch(excluding: ["other"], query: "needle") == "live")
        #expect(first == "live")
        #expect(find.matches == ["live", "other"])
        #expect(await find.selectNewMatch(excluding: [], query: "needle", shouldSelect: { false }) == nil)
        #expect(find.currentIndex == 0)
        let update = message("live", body)
        let changes = try #require(initial.patchRows(.with { $0.items = [update] }, items: [update.id: update]))
        find.applyPatchedRows(changes, workspaceRoot: nil)
        #expect(await find.selectNewMatch(excluding: ["other"], query: "needle") == nil)
        #expect(find.matches == ["other"])
    }

    @Test func continuousOutputDoesNotDelayMatchesInEarlierReplies() async throws {
        let find = TimelineFindController()
        let body = String(repeating: "正在生成一段较长的回复 ", count: 8_000)
        let replies = (0...3).map { message("live", body + String($0)) }
        let presentation = TimelinePresentation([message("previous", "needle"), replies[0]])
        find.open(presentation: presentation, workspaceRoot: nil)
        var first: String?
        find.setQuery("needle", presentation: presentation, workspaceRoot: nil) { first = $0 }
        func publish(_ item: VPItem) throws {
            let rows = try #require(presentation.patchRows(.with { $0.items = [item] }, items: [item.id: item]))
            find.applyPatchedRows(rows, workspaceRoot: nil)
        }
        try publish(replies[1])
        let stream = Task { @MainActor in
            let deadline = ContinuousClock.now + .seconds(3)
            var index = 2
            while !Task.isCancelled {
                if ContinuousClock.now >= deadline { return false }
                try publish(replies[index % replies.count])
                index += 1
                await Task.yield()
            }
            return true
        }
        let selected = await find.selectNewMatch(excluding: [], query: "needle")
        stream.cancel()
        #expect(try await stream.value)
        #expect(selected == "previous")
        #expect(first == "previous")
        #expect(find.matches == ["previous"])
        find.close()
    }

    @Test func editingAndClosingCancelAnOlderPageScan() async {
        let find = TimelineFindController()
        let tail = [message("last", "needle"), message("next", "needle current")]
        let initial = TimelinePresentation(tail)
        find.open(presentation: initial, workspaceRoot: nil)
        find.setQuery("needle", presentation: initial, workspaceRoot: nil)
        #expect(find.step(1) == "next")
        let older = (0..<200).map { message("page-\($0)", "needle") }
        let full = TimelinePresentation(older + tail, reusing: initial)
        find.applyRebuiltPresentation(full, workspaceRoot: nil)
        #expect(await find.selectNewMatch(excluding: [], query: "needle", shouldSelect: { false }) == nil)
        #expect(find.matches[find.currentIndex] == "next")
        var stale = false
        find.setQuery("page", presentation: full, workspaceRoot: nil) { _ in stale = true }
        find.editQuery("current")
        #expect(find.highlightedQuery.isEmpty)
        #expect(find.matches.isEmpty)
        find.setQuery("current", presentation: full, workspaceRoot: nil)
        #expect(await find.selectNewMatch(excluding: [], query: "current") == "next")
        #expect(find.highlightedQuery == "current")
        find.setQuery("needle", presentation: full, workspaceRoot: nil) { _ in stale = true }
        find.close()
        await Task.yield()
        #expect(!stale)
        #expect(find.matches.isEmpty)
        #expect(find.highlightedQuery.isEmpty)
        #expect(!find.isOpen)
    }
}
