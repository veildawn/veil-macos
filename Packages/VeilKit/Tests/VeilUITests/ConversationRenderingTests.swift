import Foundation
import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct ConversationRenderingTests {
    @Test @MainActor func standaloneToolsExposeCaptionAndSearchableCommand() {
        var command = VPItem.with {
            $0.id = "cmd"; $0.turnID = "turn"; $0.kind = .command; $0.status = .completed
            $0.command.command = "python3 -m unittest"; $0.text = "Check daily totals"
        }
        let group = ActivityGroup(items: [command])
        #expect(group.directTool == nil)
        #expect(command.commandCaption == "Check daily totals")
        #expect(ActivityGroupView.running(command) == command.text)
        #expect(ActivityGroupView.approvalHeadline(command, workspaceRoot: nil).contains("python3 -m unittest"))
        for query in ["daily totals", "unittest"] {
            #expect(TimelineSearch.matches(.activity(group), needle: query, workspaceRoot: nil))
        }
        let read = VPItem.with {
            $0.id = "read"; $0.turnID = "turn"; $0.kind = .toolCall; $0.toolCall.tool = "Read"
        }
        #expect(ActivityGroup(items: [read]).directTool == read)
        #expect(ActivityGroup(items: [read, command]).directTool == nil)
        command.turnID = ""
        #expect(ActivityGroup(items: [command]).directTool == nil)
    }

    @Test func commandLabelsKeepIntentSeparateFromOperationsAndFailures() {
        var item = VPItem.with {
            $0.kind = .command
            $0.status = .completed
            $0.text = "Check the release notes"
            $0.command.command = "/bin/zsh -lc 'cat /repo/Notes.md'"
        }
        func detail() -> String { CommandPresentation.detailLabel(item, workspaceRoot: "/repo") }
        #expect(CommandPresentation.title(item, workspaceRoot: "/repo") == item.text)
        #expect(detail() == VeilLabels.string("tool.read.file \("Notes.md")"))
        item.command.command = "rg -n 'release date' Sources"
        #expect(detail() == VeilLabels.string("tool.search.code.query \("release date")"))
        item.command.command = "ls Sources"
        #expect(detail() == VeilLabels.string("activity.command.list"))
        item.command.command = "cat Notes.md && make build"
        #expect(detail() == VeilLabels.string("activity.ran.command \(item.command.command)"))
        item.status = .interrupted
        #expect(detail() == VeilLabels.string("activity.command.stopped \(item.command.command)"))
        item.status = .declined
        #expect(detail() == VeilLabels.string("activity.command.declined \(item.command.command)"))
        item.status = .completed
        item.command.exitCode = 1
        #expect(detail() == VeilLabels.string("activity.command.failed \(item.command.command)"))
    }

    @Test @MainActor func onlyUnfinishedCommandsShowProgressAcrossMessages() {
        func message(_ id: String) -> VPItem {
            .with { $0.id = id; $0.turnID = "t"; $0.kind = .assistantMessage; $0.text = id; $0.status = .completed }
        }
        func command(_ id: String, _ text: String) -> VPItem {
            .with {
                $0.id = id; $0.turnID = "t"; $0.kind = .command
                $0.command.command = text; $0.status = .inProgress
            }
        }
        var background = command("build", "/bin/zsh -lc 'swift test --filter ExampleTests'")
        var tail = command("read", "/bin/cat Sources/Example.swift")
        var items = [message("first"), background, message("second")]
        for index in 0..<8 {
            items.append(.with {
                $0.id = "thought-\(index)"; $0.turnID = "t"; $0.kind = .reasoning
                $0.text = "Check step \(index)"; $0.status = .completed
            })
            var step = command("step-\(index)", "ls Sources")
            step.status = .completed
            items.append(step)
        }
        items += [message("third"), tail]
        let timeline = TimelinePresentation(items, activeTurnID: "t")
        #expect(timeline.rows.map(\.id) == ["first", "build", "second", "thought-0", "third", "read"])
        #expect(timeline.scrollRowID(for: "step-7") == "thought-0")
        guard case let .activity(middle) = timeline.rows[3].value else {
            Issue.record("Missing work between messages")
            return
        }
        #expect(middle.detailItems.count == 16)
        #expect(middle.commandCount == 8)
        #expect(TimelineSearch.matches(.activity(middle), needle: "step 7"))
        func activeLabels() -> [String] {
            timeline.rows.compactMap { row in
                guard case let .activity(group) = row.value,
                      let live = group.liveItem(trailing: row.id == timeline.liveTrailingActivityRowID) else { return nil }
                return ActivityGroupView.activityLabel(live, workspaceRoot: nil)
            }
        }

        let swift = VeilLabels.string("activity.command.swift_test")
        #expect(activeLabels() == [swift, VeilLabels.string("tool.read.file.running \("Example.swift")")])
        tail.status = .completed
        tail.command.exitCode = 0
        #expect(timeline.patch(.with { $0.items = [tail] }, items: [tail.id: tail]))
        #expect(activeLabels() == [swift])
        background.status = .completed
        #expect(timeline.patch(.with { $0.items = [background] }, items: [background.id: background]))
        #expect(activeLabels().isEmpty)
        #expect(timeline.runningTurns.isEmpty)
        #expect(!timeline.showsInlineProgress(in: "t"))

        tail.command.exitCode = 1
        #expect(timeline.patch(.with { $0.items = [tail] }, items: [tail.id: tail]))
        #expect(activeLabels().isEmpty)
        #expect(!timeline.showsInlineProgress(in: "t"))
    }

    @Test @MainActor func commandTotalsGrowOnStartAndSettleBeforeTheReply() {
        var items: [VPItem] = []
        var timeline = TimelinePresentation()
        for index in 1...7 {
            let command = VPItem.with {
                $0.id = "cmd-\(index)"; $0.ordinal = UInt64(index); $0.turnID = "t"
                $0.kind = .command; $0.status = .inProgress
                $0.command.command = "git diff --check && swift test"
            }
            items.append(command)
            timeline = TimelinePresentation(items, activeTurnID: "t", reusing: timeline)
            guard case let .activity(group) = timeline.rows.first?.value else {
                Issue.record("Missing command group")
                return
            }
            let running = index == 7 ? 2 : 1
            #expect(group.commandCount == index)
            #expect(group.runningCommandCount == running)
            let headline = ActivityGroupView.liveHeadline(for: group, trailing: true)
            #expect(headline.contains(VeilLabels.string("activity.running.commands \(running)")))
            if index > 1 {
                #expect(headline.contains(VeilLabels.string("activity.command_total \(index)")))
            }
            if index < 6 { items[index - 1].status = .completed }
        }
        for index in [6, 5] {
            items[index].status = .completed
            let command = items[index]
            #expect(timeline.patch(.with { $0.items = [command] }, items: [command.id: command]))
        }
        guard case let .activity(group) = timeline.rows.first?.value else {
            Issue.record("Missing completed commands")
            return
        }
        #expect(group.runningCommandCount == 0)
        #expect(group.commandCount == 7)
        #expect(ActivityGroupView.summary(group).lowercased() == VeilLabels.string("activity.commands \(7)").lowercased())
        #expect(!timeline.showsInlineProgress(in: "t"))
    }

    @Test func commandsRemainInDetailsWithoutExtraResultCards() {
        let commands = ["swift test", "npm test", "pytest", "cargo test", "git status", "docker ps",
                        "npm run dev", "curl -I http://localhost:8080"].enumerated().map { index, text in
            VPItem.with {
                $0.id = "cmd-\(index)"; $0.kind = .command; $0.command.command = text
                $0.status = index == 0 ? .inProgress : index == 1 ? .failed : .completed
            }
        }
        let file = VPItem.with {
            $0.id = "edit"; $0.kind = .fileChange; $0.status = .completed
            $0.fileChanges = [.with { $0.path = "Example.swift" }]
        }
        let media = VPItem.with {
            $0.id = "image"; $0.kind = .toolCall; $0.status = .completed
            $0.toolCall.tool = "imageGeneration"; $0.toolCall.resultSummary = "/project/example.png"
        }
        let group = ActivityGroup(items: commands + [file, media])
        let cards = WorkResultCardBuilder.build(from: group.resultCardItems)
        #expect(cards.count == 2)
        guard case .fileChange = cards.first, case .generatedImage = cards.last else {
            Issue.record("Expected only the file change and generated image")
            return
        }
        #expect(group.detailItems.filter { $0.kind == .command } == commands)
        #expect(group.failedCommandCount == 1)
    }

    @Test func failedEditsStayVisibleAndDoNotInflateAppliedChanges() {
        let applied = VPItem.with {
            $0.kind = .fileChange; $0.status = .completed
            $0.fileChanges = ["A", "B", "C"].map { name in
                .with { $0.path = name; $0.additions = 2 }
            }
        }
        let failed = VPItem.with {
            $0.kind = .fileChange; $0.status = .failed
            $0.fileChanges = [.with { $0.path = "D"; $0.kind = .delete; $0.deletions = 22 }]
        }
        guard case let .fileChange(card) = WorkResultCardBuilder.build(from: [applied, failed]).first else {
            Issue.record("Missing file card")
            return
        }
        #expect(card.hasFailure)
        #expect(!card.hasWarning)
        #expect(card.entries.map(\.path) == ["D", "A", "B", "C"])
        #expect(card.entries.map(\.hasFailure) == [true, false, false, false])
        #expect(card.entries.map(\.hasAppliedChange) == [false, true, true, true])
        #expect(card.totalAdditions == 6)
        #expect(card.totalDeletions == 0)
    }

    @Test func editsToOnePathRetainBothOutcomesInEitherOrder() {
        let applied = VPItem.with {
            $0.kind = .fileChange; $0.status = .completed
            $0.fileChanges = [.with { $0.path = "Example.swift"; $0.kind = .delete; $0.deletions = 5 }]
        }
        let failed = VPItem.with {
            $0.kind = .fileChange; $0.status = .failed
            $0.fileChanges = [.with { $0.path = "Example.swift"; $0.additions = 9 }]
        }
        for items in [[applied, failed], [failed, applied]] {
            guard case let .fileChange(card) = WorkResultCardBuilder.build(from: items).first,
                  let entry = card.entries.first else {
                Issue.record("Missing file entry")
                return
            }
            #expect(card.entries.count == 1)
            #expect(entry.hasFailure && entry.hasAppliedChange)
            #expect(entry.isDeleted)
            #expect(entry.additions == 0)
            #expect(entry.deletions == 5)
        }
    }

    @Test @MainActor func resultCardsTrackApprovalAndChangesToTheSameTool() {
        let cache = WorkResultCardCache()
        var image = VPItem.with {
            $0.id = "image"
            $0.kind = .toolCall
            $0.status = .completed
            $0.toolCall.tool = "imageGeneration"
            $0.toolCall.resultSummary = "/project/example.png"
        }
        #expect(cache.results(for: [image], excluding: [image.id]).isEmpty)
        #expect(cache.results(for: [image], excluding: []).count == 1)
        image.toolCall.resultSummary = "/project/updated.png"
        guard case let .generatedImage(_, url) = cache.results(for: [image], excluding: []).first else {
            Issue.record("Expected an updated image card")
            return
        }
        #expect(url.lastPathComponent == "updated.png")
        image.status = .failed
        #expect(cache.results(for: [image], excluding: []).isEmpty)
    }

    @Test @MainActor func detailsStayLocalToEachThreadAndEdit() {
        let first = TimelineDetails()
        let second = TimelineDetails()
        first.toggle("read")
        first.toggle("edit", path: "report.py")
        #expect(first.isExpanded("read"))
        #expect(!second.isExpanded("read"))
        first.revealCommand("check", in: "group")
        let request = first.reveal
        #expect(request?.itemID == "check" && request?.groupID == "group")
        first.revealCommand("check", in: "group")
        #expect(first.reveal != request && first.isExpanded("check"))
        #expect(!second.isExpanded("check") && second.reveal == nil)
        first.toggle("check")
        #expect(!first.isExpanded("check") && first.reveal == nil)
        #expect(first.isExpanded("edit", path: "report.py"))
        #expect(!first.isExpanded("edit", path: "test_report.py"))
        #expect(!first.isExpanded("later", path: "report.py"))
        first.toggle("edit", path: "report.py")
        #expect(!first.isExpanded("edit", path: "report.py"))
        #expect(first.isExpanded("read"))
    }

    @Test func openCodeReadStripsOnlyAnIntactNumberedFileEnvelope() {
        var tool = VPToolCallInfo.with {
            $0.tool = "read"
            $0.argumentsSummary = #"{"filePath":"report.py"}"#
            $0.resultSummary = "1: a = 1\n2: \n3:   b = 2\n\n(End of file - total 3 lines)"
        }
        #expect(ToolCallPresentation.readSource(for: tool) == "a = 1\n\n  b = 2")
        tool.argumentsSummary = #"{"path":"report.py"}"#
        #expect(ToolCallPresentation.readSource(for: tool) == tool.resultSummary)
        tool.argumentsSummary = #"{"filePath":"report.py"}"#
        tool.resultSummary = "1: first\n…\n12: last\n\n(End of file - total 12 lines)"
        #expect(ToolCallPresentation.readSource(for: tool) == tool.resultSummary)
    }

    @Test @MainActor func fileAndProgressRenderingPreserveOrdinaryContent() {
        #expect(ToolCallPresentation.readSource("7\tone\n8\t  two\n") == "one\n  two\n")
        for text in ["alpha\tbeta", "1\tone\n5\tfive", "1\tone\n…", "two\n\n"] {
            #expect(ToolCallPresentation.readSource(text) == text)
        }
        let marker = "<｜DSML｜function_calls"
        #expect(AssistantMessageView.displayText("Progress\n\n" + marker) == "Progress")
        let repeated = "\n\n" + marker + "\n\n" + marker
        #expect(AssistantMessageView.displayText("Progress" + repeated) == "Progress")
        #expect(AssistantMessageView.displayText(repeated).isEmpty)
        #expect(AssistantMessageView.displayText("Summary\n\n" + marker + marker) == "Summary")
        #expect(AssistantMessageView.displayText("literal " + marker + marker) == "literal " + marker + marker)
        for text in ["literal " + marker, "~~~\n\n" + marker, marker + "\nOther"] {
            #expect(AssistantMessageView.displayText(text) == text)
        }
    }

    @Test @MainActor func onlyCompletedEditsContributeChangedPathsAndLineCounts() throws {
        var proposal = VPItem.with {
            $0.id = "patch"; $0.turnID = "t"; $0.kind = .fileChange; $0.status = .inProgress
            $0.fileChanges = [.with { $0.kind = .add; $0.path = "proposed.txt"; $0.additions = 1 }]
        }
        let timeline = TimelinePresentation([proposal], activeTurnID: "t")
        let pending = ActivityGroup(items: [proposal])
        #expect(!proposal.isAppliedFileChange)
        #expect(pending.editedPaths.isEmpty)
        #expect(ActivityGroupView.liveHeadline(for: pending).contains("proposed.txt"))

        // Codex's cancel decision leaves the proposed patch on an interrupted item.
        proposal.status = .interrupted
        let delta = VPThreadDelta.with { $0.items = [proposal] }
        let rows = try #require(timeline.patchRows(delta, items: [proposal.id: proposal]))
        guard case let .activity(stopped) = rows.first?.value else {
            Issue.record("Expected the stopped edit to remain inspectable")
            return
        }
        #expect(stopped.editedPaths.isEmpty)
        #expect(stopped.detailItems == [proposal])
        #expect(ActivityGroupView.summary(stopped).lowercased() == VeilLabels.string("activity.edits_incomplete \(1)").lowercased())

        var applied = proposal
        applied.id = "applied"
        applied.status = .completed
        applied.fileChanges[0].path = "saved.txt"
        #expect(applied.isAppliedFileChange)
        for status: VPItemStatus in [.failed, .declined, .interrupted] {
            proposal.status = status
            #expect(!proposal.isAppliedFileChange)
            let group = ActivityGroup(items: [applied, proposal])
            #expect(group.detailItems.filter(\.isAppliedFileChange).flatMap(\.fileChanges).map(\.additions) == [1])
            #expect(group.editedPaths == ["saved.txt"])
            #expect(group.declinedCount == (status == .declined ? 1 : 0))
            #expect(group.incompleteEditCount == (status == .declined ? 0 : 1))
        }
    }

    @Test @MainActor func activityBatchPublishesOnceAndRejectsInvalidChangesAtomically() throws {
        var items = [VPItemKind.fileChange, .command, .toolCall, .webSearch, .reasoning].enumerated().map { i, kind in
            VPItem.with {
                $0.id = "step-\(i)"
                $0.turnID = "turn"
                $0.kind = kind
                $0.ordinal = UInt64(i + 1)
                $0.status = .inProgress
            }
        }
        let timeline = TimelinePresentation(items, activeTurnID: "turn")
        let row = try #require(timeline.rows.last)
        let initialVersion = row.version
        let initial = row.value
        func patch() -> [TimelinePresentation.Row]? {
            let delta = VPThreadDelta.with {
                $0.items = items
                $0.appends = [.with { $0.itemID = items[4].id }]
            }
            return timeline.patchRows(delta, items: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }))
        }
        for i in items.indices { items[i].status = .completed }
        items[1].command.exitCode = 1
        items[0].fileChanges = [.with { $0.path = "Example.swift" }]
        items[2].toolCall.tool = "Read"
        items[4].text = "Checking results"
        #expect(patch() == nil)
        #expect(row.value == initial)
        #expect(timeline.settledWorkCount == 0)
        #expect(timeline.fileItems.first?.status == .inProgress)
        #expect(timeline.sources.allSatisfy { $0.status == .inProgress })

        items[4].status = .inProgress
        let changed = try #require(patch())
        #expect(changed.count == 2)
        #expect(changed.contains { $0 === row })
        #expect(timeline.rows.first?.version == initialVersion + 1)
        #expect(row.version == initialVersion + 1)
        #expect(patch()?.isEmpty == true)
        #expect(row.version == initialVersion + 1)
        let rebuilt = TimelinePresentation(items, activeTurnID: "turn")
        #expect(timeline.runningTurns == rebuilt.runningTurns)
        #expect(timeline.sources == rebuilt.sources)
        #expect(timeline.fileItems == rebuilt.fileItems)
        #expect(timeline.settledWorkCount == rebuilt.settledWorkCount)
        #expect(timeline.liveTrailingActivityRowID == rebuilt.liveTrailingActivityRowID)
        guard case let .activity(group) = row.value else {
            Issue.record("Expected a grouped activity")
            return
        }
        #expect(group.items == Array(items.dropFirst()))
        #expect(group.detailItems == [items[1], items[2], items[4]])
        #expect(group.resultCardItems == [items[2]])
        if case let .activity(edits) = timeline.rows.first?.value {
            #expect(edits.editedPaths == ["Example.swift"])
            #expect(edits.resultCardItems == [items[0]])
        }
        #expect(group.failedCommandCount == 1)
        items[1].command.exitCode = 0
        items[4].text += " again"
        #expect(patch()?.count == 1)
        if case let .activity(updated) = row.value {
            #expect(updated.failedCommandCount == 0)
            #expect(updated.detailItems.last == items.last)
            #expect(updated.resultCardItems == group.resultCardItems)
        }
    }

    @Test @MainActor func mixedActivitySummariesStayInSyncWithTheSteps() throws {
        func step(_ ordinal: UInt64, _ kind: VPItemKind) -> VPItem {
            .with {
                $0.id = "step-\(ordinal)"; $0.ordinal = ordinal; $0.turnID = "live"
                $0.kind = kind; $0.status = .inProgress
            }
        }
        var items = [step(1, .reasoning)]
        let view = TimelinePresentation(items, activeTurnID: "live")
        let row = try #require(view.rows.first)
        func update(_ indices: Int...) throws {
            let delta = VPThreadDelta.with { $0.items = indices.map { items[$0] } }
            let current = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            let changed = try #require(view.patchRows(delta, items: current, order: items.map(\.id)))
            #expect(changed.count == 1 && changed.first === row)
            let fresh = TimelinePresentation(items, activeTurnID: "live")
            guard case let .activity(actual) = row.value,
                  case let .activity(expected) = fresh.rows.first?.value else {
                Issue.record("Expected one activity")
                return
            }
            // ActivityGroup equality only compares the items, not the cached summary.
            #expect(actual.items == expected.items)
            #expect(actual.summaryIcon == expected.summaryIcon)
            #expect(actual.detailItems == expected.detailItems)
            #expect(actual.runningCount == expected.runningCount)
            #expect(actual.commandCount == expected.commandCount)
            #expect(actual.runningCommandCount == expected.runningCommandCount)
            #expect(actual.failedCommandCount == expected.failedCommandCount)
            #expect(actual.latestToolFailed == expected.latestToolFailed)
            #expect(actual.declinedCount == expected.declinedCount)
            #expect(actual.hasFailure == expected.hasFailure)
            #expect(view.settledWorkCount == fresh.settledWorkCount)
            #expect(view.liveTrailingActivityRowID == fresh.liveTrailingActivityRowID)
        }

        // The first blank thought and another one in the batch both stop streaming.
        items += [step(2, .command), step(3, .reasoning), step(4, .command)]
        try update(3, 1, 2)
        items[1].status = .failed
        items[3].status = .completed
        items[3].command.exitCode = 1
        try update(1, 3)
        items[3].command.exitCode = 0
        try update(3)
        items[1].status = .declined
        items.append(step(5, .reasoning))
        try update(1, 4)
        items[4].status = .completed
        try update(4)
        items[4].text = "Summary"
        try update(4)
    }

    @Test @MainActor func toolResultUpdatesPreserveCardOrderAndRefreshDerivedLabels() throws {
        var steps = [VPItemKind.command, .toolCall, .reasoning, .toolCall].enumerated().map { index, kind in
            VPItem.with {
                $0.id = "step-\(index)"; $0.kind = kind; $0.status = .completed
                $0.turnID = "live"; $0.ordinal = UInt64(index + 1)
                if kind == .toolCall {
                    $0.toolCall.tool = "Read"
                    $0.toolCall.argumentsSummary = #"{"path":"Example.swift"}"#
                }
            }
        }
        let view = TimelinePresentation(steps, activeTurnID: "live")
        func update() throws -> ActivityGroup {
            let delta = VPThreadDelta.with { $0.items = [steps[3], steps[1]] }
            let items = Dictionary(uniqueKeysWithValues: steps.map { ($0.id, $0) })
            let rows = try #require(view.patchRows(delta, items: items))
            let group = try #require(rows.first.flatMap { row -> ActivityGroup? in
                if case let .activity(group) = row.value { return group }
                return nil
            })
            #expect(group.resultCardItems == [steps[1], steps[3]])
            #expect(view.sources == group.resultCardItems)
            return group
        }
        steps[1].toolCall.resultSummary = #"{"error":"missing"}"#
        steps[3].toolCall.resultSummary = "Found"
        let failed = try update()
        #expect(failed.hasFailure && !failed.latestToolFailed && failed.readCount == 1)
        steps[1].toolCall.resultSummary = "Found"
        steps[3].toolCall.tool = "veil_browser_open"
        steps[3].toolCall.server = "veil"
        steps[3].toolCall.argumentsSummary = ""
        let browser = try update()
        #expect(!browser.hasFailure && browser.browserActionCount == 1)
        steps[3].toolCall.resultSummary = #"{"url":"https://example.com/articles"}"#
        let finished = try update()
        #expect(finished.browserHosts == ["example.com"])
    }

    @Test @MainActor func activityAndBodyUpdatesAgreeWithFreshLayout() throws {
        var items = [VPItemKind.userMessage, .command, .fileChange, .toolCall, .command].enumerated().map { index, kind in
            VPItem.with {
                $0.id = String(index); $0.turnID = "t"; $0.ordinal = UInt64(index + 1); $0.kind = kind
                $0.status = index == 0 ? .completed : .inProgress
                $0.textTruncated = index == 0
            }
        }
        let presentation = TimelinePresentation(items, activeTurnID: "t")
        let original = presentation.rows
        for index in items.indices {
            items[index].status = index == 4 ? .failed : .completed
            items[index].text = "full \(index)"
            items[index].textTruncated = false
            let delta = VPThreadDelta.with { $0.items = [items[index]] }
            let patch = presentation.patchRows(delta, items: [items[index].id: items[index]])
            #expect(patch?.count == 1)
            let expected = TimelinePresentation(items, activeTurnID: "t")
            #expect(presentation.rows.map(\.value) == expected.rows.map(\.value))
            #expect(presentation.runningTurns == expected.runningTurns)
            #expect(presentation.showsInlineProgress(in: "t") == expected.showsInlineProgress(in: "t"))
            #expect(presentation.liveTrailingActivityRowID == expected.liveTrailingActivityRowID)
            #expect(presentation.settledWorkCount == expected.settledWorkCount)
            #expect(presentation.fileItems == expected.fileItems)
            #expect(presentation.sources == expected.sources)
            #expect(presentation.userMessages == expected.userMessages)
            #expect(presentation.rows[1] === original[1])
        }
        var turn = VPTurn.with { $0.id = "t"; $0.status = .running }
        let originalTurn = turn
        turn.usage.inputTokens = 200
        #expect(TimelinePresentation.sameLayout(originalTurn, turn))
        turn.status = .completed
        #expect(!TimelinePresentation.sameLayout(originalTurn, turn))
    }

    @Test @MainActor func earlierSearchFindsANewMatchAndIgnoresStaleQueries() async {
        let find = TimelineFindController()
        let items = (0..<175).map { i in
            VPItem.with {
                $0.id = String(i); $0.kind = .assistantMessage
                $0.text = i % 11 == 0 ? "needle" : "other"
            }
        }
        let current = TimelinePresentation(Array(items.suffix(12)))
        find.open(presentation: current, workspaceRoot: nil)
        find.setQuery("needle", presentation: current, workspaceRoot: nil)
        let known = Set(find.matches)
        find.applyRebuiltPresentation(TimelinePresentation(items, reusing: current), workspaceRoot: nil)
        let selected = await find.selectNewMatch(excluding: known, query: "needle")
        #expect(selected == "154")
        #expect(find.matches[find.currentIndex] == "154")
        find.close()
        #expect(await find.selectNewMatch(excluding: [], query: "needle") == nil)
    }

    @Test @MainActor func backgroundMarkdownMatchesSynchronousRendering() async {
        let source = String(repeating: "开头 **bold** [link](https://example.test) \u{60}App.swift:39\u{60} ", count: 60)
        let paragraph = await MarkdownRenderWorker.shared.inline(source, size: 14, fileLinks: true)
        #expect(paragraph == InlineText.attributed(source, size: 14, enableFileLinks: true))
        for tail in ["", "\n\n## Next\n\nx", "\n\n## Next\n\nxyz"] {
            let text = source + tail
            let blocks = await MarkdownRenderWorker.shared.blocks(text)
            #expect(blocks == MarkdownParser.blocks(text))
        }
    }

    @Test func terminalFramesKeepAllBytesAndFlushAtTheEnd() async throws {
        let input = AsyncStream<CommandOutputChunk>.makeStream()
        input.continuation.yield(.init(data: Data("discard".utf8)))
        input.continuation.yield(.init(data: Data(), reset: true))
        for byte in "进度 1\r进度 2\nfinished".utf8 {
            input.continuation.yield(.init(data: Data([byte])))
        }
        input.continuation.yield(.init(data: Data(), done: true, truncated: true))
        input.continuation.finish()
        var last: CommandOutputRenderer.Frame?
        for await frame in CommandOutputRenderer.frames(input.stream) { last = frame }
        #expect(last?.done == true && last?.truncated == true)
        #expect(last?.text == "进度 2\nfinished")
    }
}
