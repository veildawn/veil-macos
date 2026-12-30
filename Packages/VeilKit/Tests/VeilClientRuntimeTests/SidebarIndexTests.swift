import Foundation
import Observation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@MainActor @Suite struct SidebarIndexTests {
    private final class Flag: @unchecked Sendable { var raised = false }

    private func watch<T>(_ read: () -> T) -> Flag {
        let flag = Flag()
        withObservationTracking { _ = read() } onChange: { flag.raised = true }
        return flag
    }

    private func thread(_ n: Int) -> VPThreadSummary {
        .with {
            $0.id = "t\(n)"
            $0.title = n.isMultiple(of: 11) ? "" : "第 \(n) 轮 Swift"
            $0.branch = "fix/\(n)"
            $0.createdAtMs = Int64(n / 3)
            $0.projectID = "p\(n % 7)"
            $0.group = n.isMultiple(of: 13) ? .needsYou : .inProgress
            $0.status = n.isMultiple(of: 5) ? .running : .idle
            $0.pinned = n.isMultiple(of: 17)
            if n.isMultiple(of: 19) { $0.pendingRequests = 1 }
            if n.isMultiple(of: 23) { $0.chatKind = .direct }
            if n.isMultiple(of: 29) { $0.roleID = "role"; $0.parentThreadID = "parent" }
        }
    }

    private func makeShell(count: Int = 180) -> ShellStore {
        let shell = ShellStore()
        let rows = (0..<count).map(thread)
        shell.apply(.with {
            $0.snapshot.projects = (0..<5).map { n in .with { $0.id = "p\(n)" } }
            $0.snapshot.threads = rows
        }, seq: 1)
        return shell
    }

    @Test func subscriptionFramesMatchTheReducerAndKeepTheSidebarCurrent() async throws {
        let shell = makeShell()
        let index = shell.sidebar
        let expanded: Set<String> = ["p1", "p3"]
        _ = index.sections(expandedProjects: expanded)
        var rows = (0..<1600).map(thread)
        rows.append(thread(1))
        rows[1].title = "superseded"
        let snapshot = VPShellUpdate.with {
            $0.snapshot.projects = Array(shell.projects.values)
            $0.snapshot.threads = rows
            $0.snapshot.tasks = [.with { $0.id = "task"; $0.threadID = "t1" }]
        }
        let payload = try snapshot.serializedData()
        #expect(payload.count >= 64 * 1024)
        var expected = shell.model
        let result = try await shell.applyFrame(payload, seq: 2)
        #expect(result?.prior == expected)
        expected.apply(snapshot, seq: 2)
        #expect(shell.model == expected)
        #expect(shell.hasPendingRequests)
        #expect(shell.task(forThread: "t1")?.id == "task")
        #expect(shell[thread: "t1"]?.title == thread(1).title)
        for projects in [expanded, [], ["p2"]] {
            let reference = SidebarPlan(threads: Array(expected.threads.values), projects: Array(expected.projects.values),
                                        query: "", filter: .all, expandedProjects: projects,
                                        recentLimit: 50, projectLimit: 50, selectedThread: nil)
            let sections = index.sections(expandedProjects: projects)
            #expect(sections.recent(limit: 50, selection: nil) == reference.recent.map(\.id))
            #expect(sections.waiting == reference.waiting.map(\.id))
        }
        let stable = watch { shell[thread: "t1"] }
        let catalog = index.search.snapshotID
        _ = try await shell.applyFrame(payload, seq: 3)
        #expect(!stable.raised)
        #expect(index.search.snapshotID == catalog)
        #expect(shell.cursor == 3)

        let delta = VPShellUpdate.with { $0.delta.inactiveThreadIds = ["t1"] }
        let removal = try await shell.applyFrame(delta.serializedData(), seq: 4)
        #expect(removal?.prior.threads["t1"] != nil)
        #expect(stable.raised)
        #expect(index.sections(expandedProjects: expanded).position(of: "t1") == nil)
        expected.apply(delta, seq: 4)
        #expect(shell.model == expected)
    }

    @Test func malformedAndCancelledFramesDoNotPublish() async throws {
        let shell = makeShell()
        let original = shell.model
        for bytes in [Data(), Data([0x80]), Data(repeating: 0xff, count: 70_000)] {
            let result = try await shell.applyFrame(bytes, seq: 2)
            #expect(result == nil)
        }
        let data = try VPShellUpdate.with { $0.delta.inactiveThreadIds = ["t1"] }.serializedData()
        let task = Task { @MainActor in _ = try await shell.applyFrame(data, seq: 3) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(shell.model == original)
    }

    @Test func priorValuesCoverCompletionsRemovalsAndDeletedProjects() {
        let shell = makeShell(count: 512)
        let untouched = watch { shell[thread: "t10"] }
        let removed = watch { shell[containsThread: "t2"] }
        var finished = thread(1)
        finished.turnCompletedAtMs = 100
        let update = VPShellUpdate.with {
            $0.delta.threads = [thread(1), finished, thread(2), thread(600)]
            $0.delta.inactiveThreadIds = ["t2", "t2"]
            $0.delta.counts.needsYou = 3
        }
        let prior = shell.applyReturningPriorValues(update, seq: 2)
        #expect(prior.threads["t1"] == thread(1))
        #expect(prior.threads["t600"] == nil)
        #expect(prior.counts.needsYou == 0 && shell.counts.needsYou == 3)
        #expect(ThreadDismissal.deactivatedThreads(from: prior, applying: update, to: shell.model) == ["t2"])
        #expect(AttentionRules.finishedTurns(from: prior, to: shell.model) == [finished])
        #expect(!untouched.raised && removed.raised)
        #expect(shell.threadCount == 512 && shell.threads["t10"] == thread(10))

        let replay = shell.applyReturningPriorValues(update, seq: 2)
        #expect(ThreadDismissal.deactivatedThreads(from: replay, applying: update, to: shell.model).isEmpty)
        #expect(AttentionRules.finishedTurns(from: replay, to: shell.model).isEmpty)
        let deletion = shell.applyReturningPriorValues(.with { $0.delta.removedProjectIds = ["p3"] }, seq: 3)
        #expect(deletion.threads["t10"]?.projectID == "p3")
        #expect(shell.projects["p3"] == nil)
    }

    @Test func sparseAndBulkDeltasPublishTheSameStateAsTheFullReducer() {
        let shell = makeShell(count: 512)
        var expected = shell.model
        let original = shell.threads
        for step in 1...32 {
            let count = [0, 1, 3, 8, 9, 80, 6, 2][step % 8]
            let update = VPShellUpdate.with { update in
                for i in 0..<count {
                    var row = thread((step * 17 + i) % 540)
                    row.title = "revision \(step)"
                    update.delta.threads.append(row)
                }
                if step.isMultiple(of: 3) { update.delta.inactiveThreadIds = ["t\(step * 17 % 540)"] }
                update.delta.tasks = [.with { $0.id = "task"; $0.threadID = "t\(step)" }]
                update.delta.counts.needsYou = UInt32(step)
            }
            let seq = step.isMultiple(of: 7) ? 0 : (step.isMultiple(of: 5) ? 1 : UInt64(step + 1))
            expected.apply(update, seq: seq)
            shell.apply(update, seq: seq)
            #expect(shell.model == expected)
            #expect(shell.threads == expected.threads)
        }
        #expect(original.count == 512 && original["t17"] == thread(17))
    }

    @Test func newActivityOnlyInvalidatesItsOwnRow() throws {
        let shell = makeShell(count: 8)
        let list = watch { shell.sidebar.sections(expandedProjects: []) }
        let search = watch { shell.sidebar.search }
        let all = watch { shell.threads }
        let count = watch { shell.threadCount }
        let first = watch { shell[thread: "t1"] }
        let second = watch { shell[thread: "t2"] }
        let retained = watch { shell[containsThread: "t1"] }
        var changed = try #require(shell[thread: "t1"])
        changed.updatedAtMs = 500
        changed.completionSummary = "complete"
        shell.apply(.with { $0.delta.threads = [changed] }, seq: 2)
        #expect(all.raised && first.raised)
        #expect(!list.raised && !search.raised && !count.raised && !second.raised)
        #expect(shell[thread: "t1"] == changed)
        changed.title = "renamed"
        shell.apply(.with { $0.delta.threads = [changed] }, seq: 3)
        #expect(!list.raised && search.raised)
        #expect(shell.sidebar.search.matches(query: "RENAMED", filter: .all, untitled: "-") == ["t1"])
        changed.pinned = true
        shell.apply(.with { $0.delta.threads = [changed] }, seq: 4)
        #expect(list.raised && !second.raised && !retained.raised)
        #expect(shell.sidebar.sections(expandedProjects: []).recent(limit: 1, selection: nil) == ["t1"])
    }

    @Test func aBatchOfBackgroundUpdatesKeepsPagesAndInFlightSearches() {
        let shell = makeShell(count: 256)
        let index = shell.sidebar
        let pages = watch { index.sections(expandedProjects: ["p1"]) }
        let catalog = watch { index.search }
        let labels = watch { index.searchLabelRevision }
        let titles = watch { shell.recentSubtitleIDs(in: ["t1", "t2"], untitled: "Untitled") }
        let all = watch { index.searchRevision(for: .all) }
        let running = watch { index.searchRevision(for: .running) }
        let needsYou = watch { index.searchRevision(for: .needsYou) }
        var rows = (0..<128).map(thread)
        for i in rows.indices {
            rows[i].updatedAtMs += 1000
            rows[i].completionSummary = "Done"
        }
        shell.apply(.with { $0.delta.threads = rows }, seq: 2)
        #expect(!catalog.raised && !pages.raised && !titles.raised)
        #expect(!all.raised && !labels.raised && !running.raised && !needsYou.raised)

        let matches = index.search.matchingLabels(query: "fix/", untitled: "-")
        for i in rows.indices { rows[i].status = .running }
        shell.apply(.with { $0.delta.threads = rows }, seq: 3)
        #expect(catalog.raised && running.raised)
        #expect(!labels.raised && !all.raised && !needsYou.raised)
        #expect(!pages.raised && !titles.raised)
        #expect(index.search.matches(labels: matches, filter: .running).contains("t1"))

        for i in rows.indices { rows[i].pinned.toggle() }
        shell.apply(.with { $0.delta.threads = rows }, seq: 4)
        #expect(pages.raised && all.raised && !labels.raised)
        let fresh = SidebarPlan(threads: Array(shell.threads.values), projects: [], query: "fix/", filter: .all,
                                expandedProjects: [], recentLimit: 4, projectLimit: 15, selectedThread: nil)
        #expect(index.search.matches(labels: matches, filter: .all) == fresh.visible.map(\.id))
    }

    @Test func removalsReinsertionAndReplayedDeltasNotifyExactlyTheRightReaders() {
        let shell = makeShell(count: 0)
        let index = shell.sidebar
        let absent = watch { shell[thread: "t1"] }
        let added = watch { shell[containsThread: "t1"] }
        let unrelated = watch { shell[containsThread: "t2"] }
        var changed = thread(1)
        changed.pendingRequests = 1
        shell.apply(.with { $0.delta.threads = [thread(1), changed] }, seq: 2)
        #expect(absent.raised && shell.hasPendingRequests && shell.threadCount == 1)
        #expect(added.raised && shell[containsThread: "t1"])
        let present = watch { shell[thread: "t1"] }
        let removed = watch { shell[containsThread: "t1"] }
        let list = watch { index.sections(expandedProjects: []) }
        shell.apply(.with { $0.delta.inactiveThreadIds = ["t1"] }, seq: 1)
        shell.apply(.with { $0.delta.threads = [changed] }, seq: 3)
        #expect(!present.raised && !list.raised && !removed.raised && shell.cursor == 3)
        shell.apply(.with { $0.delta.threads = [changed]; $0.delta.inactiveThreadIds = ["t1", "t1"] }, seq: 4)
        #expect(present.raised && list.raised && !shell.hasPendingRequests && shell.threadCount == 0)
        #expect(removed.raised && !shell[containsThread: "t1"] && !unrelated.raised)
        #expect(index.sections(expandedProjects: []).recentCount == 0)
        let restored = watch { shell[thread: "t1"] }
        let reinserted = watch { shell[containsThread: "t1"] }
        shell.apply(.with { $0.snapshot.threads = [changed] }, seq: 5)
        #expect(restored.raised && shell.hasPendingRequests && shell.threadCount == 1)
        #expect(reinserted.raised && shell[containsThread: "t1"])
        #expect(index.sections(expandedProjects: []).recent(limit: 1, selection: nil) == ["t1"])
    }

    @Test func recentLabelsFollowTitlesAndProjectsWithoutObservingBadgeUpdates() {
        let shell = makeShell(count: 0)
        var one = thread(1)
        one.title = ""
        var two = thread(2)
        two.title = "Untitled"
        two.projectID = one.projectID
        var three = thread(3)
        three.title = ""
        let ids = [one.id, two.id, three.id]
        func subtitles() -> Set<String> { shell.recentSubtitleIDs(in: ids, untitled: "Untitled") }
        shell.apply(.with { $0.delta.threads = [one, two, three] }, seq: 2)
        #expect(subtitles() == Set(ids))
        #expect(shell.recentSubtitleIDs(in: [one.id, two.id], untitled: "Untitled").isEmpty)
        let labels = watch(subtitles)
        three.updatedAtMs += 1
        three.status = .running
        shell.apply(.with { $0.delta.threads = [three] }, seq: 3)
        #expect(!labels.raised)
        three.title = "Distinct"
        shell.apply(.with { $0.delta.threads = [three] }, seq: 4)
        #expect(labels.raised && subtitles().isEmpty)
        two.projectID = "other"
        shell.apply(.with { $0.delta.threads = [two] }, seq: 5)
        #expect(subtitles() == [one.id, two.id])
    }

    @Test func chatDirectorySeparatesOrderingFromRowContentAndSearchesDirectMembers() {
        let shell = ShellStore()
        var team = TeamModel()
        let chats: [VPTeamChat] = [
            .with { $0.id = "old"; $0.kind = .group; $0.memberIds = ["m"] },
            .with { $0.id = "new"; $0.kind = .group; $0.title = "Release" },
            .with { $0.id = "direct"; $0.kind = .direct; $0.memberID = "m" },
            .with { $0.id = "fallback"; $0.kind = .direct; $0.updatedAtMs = 12 }
        ]
        team.apply(.with {
            $0.snapshot.chats = chats
            $0.snapshot.members = [.with { $0.id = "m"; $0.name = "小林"; $0.duty = "Review" }]
        })
        var old = VPThreadSummary.with { $0.id = "old"; $0.chatKind = .group; $0.updatedAtMs = 10 }
        var new = VPThreadSummary.with { $0.id = "new"; $0.chatKind = .group; $0.updatedAtMs = 20 }
        shell.apply(.with { $0.snapshot.threads = [old, new] }, seq: 1)
        let initial = shell.chatDirectory(in: team)
        #expect(initial.groups == ["new", "old"])
        #expect(initial.directs == ["fallback", "direct"])
        #expect(initial.matching(" 小林 ", in: team).directs == ["direct"])
        #expect(initial.matching("review", in: team).groups == ["old"])
        #expect(initial.matching("Release", in: team).groups == ["new"])
        #expect(initial.matching("  ", in: team) == initial)
        let directory = watch { shell.chatDirectory(in: team) }
        let first = watch { shell.chatRow(chats[1]) { _ in 0 } }
        let second = watch { shell.chatRow(chats[0]) { _ in 0 } }
        new.updatedAtMs = 30
        new.turnCompletedAtMs = 22
        shell.apply(.with { $0.delta.threads = [new] }, seq: 2)
        #expect(!directory.raised && first.raised && !second.raised)
        #expect(shell.chatRow(chats[1]) { _ in 0 }.unread)
        old.pinned = true
        shell.apply(.with { $0.delta.threads = [old] }, seq: 3)
        #expect(directory.raised && second.raised)
        #expect(shell.chatDirectory(in: team).groups == ["old", "new"])
        shell.apply(.with { $0.delta.inactiveThreadIds = ["old"] }, seq: 4)
        #expect(shell.chatDirectory(in: team).groups == ["new", "old"])
        team.apply(.with { $0.delta.removedChatIds = ["new", "direct"] })
        #expect(shell.chatDirectory(in: team).groups == ["old"])
        #expect(shell.chatDirectory(in: team).directs == ["fallback"])
    }

    @Test func chatBadgeTracksUnreadCompletionsAndTheMostRecentActiveRequest() {
        let shell = ShellStore()
        var team = TeamModel()
        team.apply(.with {
            $0.snapshot.chats = [
                .with { $0.id = "a"; $0.kind = .group; $0.muted = true },
                .with { $0.id = "b"; $0.kind = .direct }
            ]
        })
        func badge() -> (visible: Bool, pendingID: String?) {
            shell.chatBadge(in: team) { _ in 10 }
        }
        var a = VPThreadSummary.with { $0.id = "a"; $0.chatKind = .group; $0.turnCompletedAtMs = 20 }
        var b = VPThreadSummary.with { $0.id = "b"; $0.chatKind = .direct; $0.turnCompletedAtMs = 10 }
        shell.apply(.with { $0.snapshot.threads = [a, b] }, seq: 1)
        #expect(!badge().visible)
        let rail = watch(badge)
        b.status = .running
        b.updatedAtMs = 21
        var unrelated = thread(5)
        unrelated.turnCompletedAtMs = 50
        shell.apply(.with { $0.delta.threads = [b, unrelated] }, seq: 2)
        #expect(!rail.raised)
        b.turnCompletedAtMs = 11
        shell.apply(.with { $0.delta.threads = [b] }, seq: 3)
        #expect(rail.raised && badge().visible && badge().pendingID == nil)
        let unread = watch(badge)
        a.pendingRequests = 1
        a.updatedAtMs = 21
        b.pendingRequests = 1
        shell.apply(.with { $0.delta.threads = [a, b] }, seq: 4)
        #expect(unread.raised && badge().pendingID == "b")
        let pending = watch(badge)
        a.updatedAtMs = 22
        shell.apply(.with { $0.delta.threads = [a] }, seq: 5)
        #expect(pending.raised && badge().pendingID == "a")
        a.lifecycle = .archived
        shell.apply(.with { $0.delta.threads = [a] }, seq: 6)
        #expect(badge().pendingID == "b")
        b.lifecycle = .done
        shell.apply(.with { $0.delta.threads = [b] }, seq: 7)
        #expect(badge().pendingID == nil)
        let replacement = watch(badge)
        shell.apply(.with { $0.snapshot.threads = [a] }, seq: 8)
        #expect(replacement.raised && !badge().visible)
    }

    @Test func chatProgressTracksOnlyRelevantChangesIncludingMovesAndRemoval() {
        let shell = makeShell(count: 3)
        let chats: [VPTeamChat] = ["t0", "other"].map { id in .with { $0.id = id; $0.kind = .group } }
        var team = TeamModel()
        team.apply(.with { $0.snapshot.chats = chats })
        func rows() -> [TeamPlan.ChatRow] {
            shell.chatDirectory(in: team).groups.compactMap { team.chat(id: $0) }.map { chat in
                shell.chatRow(chat) { _ in 25 }
            }
        }
        func verify() {
            #expect(rows() == TeamPlan.chatRows(chats, threads: shell.threads) { _ in 25 })
        }

        let first = watch(rows)
        var ordinary = thread(1)
        ordinary.status = .running
        shell.apply(.with { $0.delta.threads = [ordinary] }, seq: 2)
        #expect(!first.raised)
        var task = thread(3)
        task.parentThreadID = "t0"
        task.status = .running
        shell.apply(.with { $0.delta.threads = [task, task] }, seq: 3)
        #expect(first.raised)
        #expect(rows().first { $0.id == "t0" }?.taskActivity.active == 1)
        verify()
        let moved = watch(rows)
        task.updatedAtMs = 130
        shell.apply(.with { $0.delta.threads = [task] }, seq: 4)
        #expect(!moved.raised)
        task.parentThreadID = "other"
        task.pendingRequests = 1
        shell.apply(.with { $0.delta.threads = [task] }, seq: 5)
        #expect(moved.raised)
        #expect(rows().first { $0.id == "other" }?.taskActivity.attention == 1)
        verify()
        task.isQuestion = true
        shell.apply(.with { $0.delta.threads = [task] }, seq: 6)
        verify()
        task.isQuestion = false
        var chat = thread(0)
        chat.turnCompletedAtMs = 30
        let changed = watch(rows)
        shell.apply(.with { $0.delta.threads = [chat] }, seq: 7)
        #expect(changed.raised && rows().first { $0.id == "t0" }?.unread == true)
        verify()
        shell.apply(.with { $0.snapshot.threads = [chat, task] }, seq: 8)
        verify()
        shell.apply(.with { $0.delta.inactiveThreadIds = [task.id, task.id] }, seq: 9)
        verify()
    }

    @Test func chatHeaderAndPanelShareOnlyTheirOwnVisibleTaskThreads() {
        let shell = ShellStore()
        var delivery = thread(52)
        delivery.parentThreadID = "chat"
        delivery.status = .idle
        delivery.pendingRequests = 0
        var question = thread(54)
        question.parentThreadID = "chat"
        question.isQuestion = true
        var foreign = thread(55)
        foreign.parentThreadID = "other"
        foreign.status = .running
        shell.apply(.with { $0.snapshot.threads = [delivery, question, foreign] }, seq: 1)

        #expect(shell.hasTaskThreads(forChat: "chat"))
        #expect(shell.taskThreads(forChat: "chat") == [delivery])
        #expect(shell.taskActivity(forChat: "chat") == .init())
        #expect(shell.taskActivity(forChat: "other").active == 1)
        #expect(shell.visibleTask(delivery.id, in: "chat") == delivery.id)
        #expect(shell.visibleTask(foreign.id, in: "chat") == nil)
        let panel = watch { shell.taskThreads(forChat: "chat") }
        let progress = watch { shell.taskActivity(forChat: "chat") }
        foreign.status = .failed
        question.pendingRequests = 1
        shell.apply(.with { $0.delta.threads = [foreign, question] }, seq: 2)
        #expect(!panel.raised && !progress.raised)

        delivery.title = "Updated without changing its badge"
        shell.apply(.with { $0.delta.threads = [delivery] }, seq: 3)
        #expect(panel.raised && !progress.raised)
        #expect(shell.taskThreads(forChat: "chat") == [delivery])
        delivery.status = .running
        shell.apply(.with { $0.delta.threads = [delivery] }, seq: 4)
        #expect(progress.raised && shell.taskActivity(forChat: "chat").active == 1)
        delivery.lifecycle = .archived
        shell.apply(.with { $0.delta.threads = [delivery] }, seq: 5)
        #expect(!shell.hasTaskThreads(forChat: "chat"))
        #expect(shell.taskThreads(forChat: "chat").isEmpty)
        #expect(shell.visibleTask(delivery.id, in: "chat") == nil)
        let empty = watch { shell.hasTaskThreads(forChat: "chat") }
        delivery.lifecycle = .active
        shell.apply(.with { $0.snapshot.threads = [delivery] }, seq: 6)
        #expect(empty.raised && shell.hasTaskThreads(forChat: "chat"))
        #expect(!shell.hasTaskThreads(forChat: "other"))
    }

    @Test func selectionFollowsTheSameIDThroughLiveSectionChanges() {
        let shell = makeShell(count: 30)
        let index = shell.sidebar
        let id = "t1"
        var selected = thread(1)
        let expanded: Set<String> = ["p1"]
        let project = index.sections(expandedProjects: expanded)
        #expect(project.position(of: id)?.section == .project("p1"))
        #expect(project.position(of: id)?.index == project.project("p1", limit: 30, selection: nil).firstIndex(of: id))
        #expect(project.project("p1", limit: 1, selection: id) == [id])
        #expect(index.sections(expandedProjects: []).position(of: id)?.section == .recent)

        selected.group = .needsYou
        shell.apply(.with { $0.delta.threads = [selected] }, seq: 2)
        let waiting = index.sections(expandedProjects: expanded)
        #expect(waiting.position(of: id)?.section == .waiting)
        #expect(waiting.position(of: id)?.index == waiting.waiting.firstIndex(of: id))
        #expect(!waiting.project("p1", limit: 1, selection: id).contains(id))
        #expect(!waiting.recent(limit: 1, selection: id).contains(id))

        selected.group = .inProgress
        shell.apply(.with { $0.delta.threads = [selected] }, seq: 3)
        #expect(index.sections(expandedProjects: expanded).position(of: id) == project.position(of: id))
        #expect(index.sections(expandedProjects: expanded).position(of: "missing") == nil)
    }

    @Test func projectRowsKeepEmptyAndPagedSectionsInDisplayOrder() {
        let shell = makeShell(count: 0)
        shell.apply(.with { $0.delta.threads = [1, 8, 15, 22, 2].map(thread) }, seq: 2)
        let index = shell.sidebar
        typealias Row = SidebarSections.ProjectRow
        func rows(selection: String? = nil, limits: [String: Int] = [:],
                  order: [String] = ["p3", "p1", "p2"], expanded: Set<String> = ["p1", "p3"]) -> [Row] {
            index.projectRows(order: order, expanded: expanded, limits: limits, defaultLimit: 2, selection: selection)
        }
        let normal: [Row] = [.header("p3"), .empty("p3"), .header("p1"), .thread("t22"),
                             .thread("t15"), .more("p1"), .header("p2")]
        #expect(rows() == normal)
        #expect(rows(selection: "t1") == [.header("p3"), .empty("p3"), .header("p1"), .thread("t22"),
                                          .thread("t1"), .more("p1"), .header("p2")])
        #expect(rows(selection: "t15") == normal)
        #expect(rows(selection: "t2") == normal)
        #expect(rows(limits: ["p1": 4]) == [.header("p3"), .empty("p3"), .header("p1"), .thread("t22"),
                                           .thread("t15"), .thread("t8"), .thread("t1"), .header("p2")])
        #expect(rows(order: ["p2", "p1", "p3"], expanded: ["p2"]) ==
                [.header("p2"), .thread("t2"), .header("p1"), .header("p3")])
        #expect(rows() == normal)
        let visible = watch { rows() }
        shell.apply(.with { $0.delta.inactiveThreadIds = ["t22", "t15"] }, seq: 3)
        #expect(visible.raised)
        #expect(rows() == [.header("p3"), .empty("p3"), .header("p1"), .thread("t8"), .thread("t1"), .header("p2")])
    }

    @Test func indexAndPagesMatchFullProjectionAcrossDeltas() {
        let shell = makeShell()
        let index = shell.sidebar
        let expanded: Set<String> = ["p0", "p2", "p4", "p5"]
        let initialSearch = index.search
        let revision = index.searchLabelRevision
        for n in 0..<60 {
            let target = (n * 13) % 198
            var change = thread(target)
            change.pinned.toggle()
            change.createdAtMs += Int64(n * 3)
            change.projectID = "p\(n % 6)"
            if n.isMultiple(of: 2) { change.group = .needsYou }
            if n.isMultiple(of: 3) { change.chatKind = .unspecified }
            if n.isMultiple(of: 5) { change.pendingRequests = 2 }
            if n.isMultiple(of: 11) { change.chatKind = .group }
            shell.apply(.with {
                $0.delta.threads = [change]
                if n.isMultiple(of: 7) { $0.delta.inactiveThreadIds = ["t\(n + 1)"] }
                if n == 10 { $0.delta.removedProjectIds = ["p2"] }
                if n == 15 { $0.delta.projects = [.with { $0.id = "p5" }] }
                if n == 20 { $0.delta.threads = (151...210).map(thread) }
            }, seq: UInt64(n + 2))
            let limit = n % 6
            let selection = "t\(n)"
            let original = SidebarPlan(threads: Array(shell.threads.values), projects: Array(shell.projects.values),
                                       query: "", filter: .all, expandedProjects: expanded,
                                       recentLimit: limit, projectLimit: limit, selectedThread: selection)
            let current = index.sections(expandedProjects: expanded)
            #expect(current.recentCount == original.recentCount)
            #expect(current.recent(limit: limit, selection: selection) == original.recent.map(\.id))
            #expect(current.waiting == original.waiting.map(\.id))
            #expect(current.showsRecentSection == original.showsRecentSection)
            let order = original.projects.keys.sorted()
            var expected = [SidebarSections.ProjectRow]()
            for id in order {
                guard let project = original.projects[id] else { continue }
                #expect(current.projectCounts[id, default: 0] == project.count)
                #expect(current.project(id, limit: limit, selection: selection) == project.rows.map(\.id))
                expected.append(.header(id))
                guard expanded.contains(id) else { continue }
                if project.count == 0 { expected.append(.empty(id)) }
                expected += project.rows.map { .thread($0.id) }
                if project.rows.count < project.count { expected.append(.more(id)) }
            }
            let rows = index.projectRows(order: order, expanded: expanded, limits: [:], defaultLimit: limit, selection: selection)
            #expect(rows == expected)
        }
        #expect(revision != index.searchLabelRevision)
        #expect(initialSearch.matches(query: "fix/210", filter: .all, untitled: "-").isEmpty)
        #expect(index.search.matches(query: "fix/210", filter: .all, untitled: "-") == ["t210"])
    }

    @Test func searchReusesTextAcrossStatusAndOrderChanges() {
        let shell = makeShell(count: 3)
        let index = shell.sidebar
        let matches = index.search.matchingLabels(query: "Swift", untitled: "-")
        let names = watch { index.searchLabelRevision }
        let all = watch { index.searchRevision(for: .all) }
        let running = watch { index.searchRevision(for: .running) }
        let attention = watch { index.searchRevision(for: .needsYou) }
        var row = thread(1)
        row.status = .running
        shell.apply(.with { $0.delta.threads = [row] }, seq: 2)
        #expect(!names.raised && !all.raised && running.raised && !attention.raised)
        #expect(index.search.matches(labels: matches, filter: .running) == ["t1"])
        row.pendingRequests = 1
        shell.apply(.with { $0.delta.threads = [row] }, seq: 3)
        #expect(!names.raised && !all.raised && attention.raised)
        #expect(index.search.matches(labels: matches, filter: .needsYou) == ["t1"])
        row.pinned = true
        shell.apply(.with { $0.delta.threads = [row] }, seq: 4)
        #expect(!names.raised && all.raised)
        #expect(index.search.matches(labels: matches, filter: .all) == ["t1", "t2"])
        row.branch = "feature/updated"
        shell.apply(.with { $0.delta.threads = [row] }, seq: 5)
        #expect(names.raised)
        #expect(index.search.matches(query: "updated", filter: .all, untitled: "-") == ["t1"])
    }

    @Test func aNameScanInFlightCanFinishAfterEditsReordersAndReinsertion() {
        let shell = makeShell(count: 5)
        let index = shell.sidebar
        let original = index.search
        let scan = original.matchingLabels(query: "fix/1", untitled: "-")
        func matches(_ expected: [String]) {
            #expect(index.search.matches(labels: scan, filter: .all) == expected)
        }
        matches(["t1"])
        var first = thread(1)
        first.branch = "other"
        var second = thread(2)
        second.title = "Fix/1"
        shell.apply(.with { $0.delta.threads = [first, second] }, seq: 2)
        matches(["t2"])
        first.pinned = true
        second.status = .running
        shell.apply(.with { $0.delta.threads = [first, second] }, seq: 3)
        matches(["t2"])
        #expect(index.search.matches(labels: scan, filter: .running) == ["t2"])
        shell.apply(.with { $0.delta.inactiveThreadIds = ["t1", "t2"] }, seq: 4)
        matches([])
        shell.apply(.with { $0.delta.threads = [first, second] }, seq: 5)
        matches(["t2"])
        let latest = index.search.matchingLabels(query: "fix/1", untitled: "-")
        #expect(original.matches(labels: latest, filter: .all) == ["t1"])
        second.chatKind = .direct
        shell.apply(.with { $0.snapshot.threads = [first, second] }, seq: 6)
        matches([])
    }

    @Test func titleAndBranchSearchAgreeWithSystemCollation() {
        let shell = ShellStore()
        let names = ["", "İstanbul", "Istanbul", "Straße", "Café", "CAFE\u{301}", "用户 👨‍💻",
                     "Σίγμα ς", "Ｖｅｉｌ", "メモ", "가", "Tiếng Việt"]
        let threads = names.enumerated().map { i, name in
            VPThreadSummary.with {
                $0.id = "row-\(i)"
                $0.title = name
                $0.branch = "fix/" + names[names.count - 1 - i]
            }
        }
        shell.apply(.with { $0.snapshot.threads = threads }, seq: 1)
        let catalog = shell.sidebar.search
        for needle in ["i", "I", "İ", "ı", "ss", "é", "FE\u{301}", "用户", "👨‍💻", "Σ", "veil", "メ", "가", "ệ", "未命名"] {
            let expected = threads.filter {
                ($0.title.isEmpty ? "未命名" : $0.title).localizedCaseInsensitiveContains(needle)
                    || $0.branch.localizedCaseInsensitiveContains(needle)
            }
            let labels = catalog.matchingLabels(query: needle, untitled: "未命名")
            #expect(Set(catalog.matches(labels: labels, filter: .all)) == Set(expected.map(\.id)))
        }
    }

    @Test func aStaleRemoteHitCannotRestoreATeamChatToTheSidebar() {
        let shell = makeShell(count: 1)
        let index = shell.sidebar
        var archived = thread(0)
        archived.chatKind = .unspecified
        let hits = [archived.id: VPThreadSearchMatch.with { $0.thread = archived }]
        func results() -> [String] {
            index.search.matches(query: "body", filter: .all, untitled: "-", hits: hits)
        }
        #expect(results().isEmpty)
        let remote = watch { index.searchRevision(for: .all) }
        shell.apply(.with { $0.delta.inactiveThreadIds = [archived.id] }, seq: 2)
        #expect(remote.raised && results() == [archived.id])
        shell.apply(.with { $0.delta.threads = [thread(0)] }, seq: 3)
        #expect(results().isEmpty)
        shell.apply(.with { $0.delta.threads = [archived] }, seq: 4)
        #expect(results() == [archived.id])
        shell.apply(.with { $0.delta.threads = [thread(0)] }, seq: 5)
        #expect(results().isEmpty)
    }

    @Test func searchMergesArchivedMatchesWhileKeepingLiveFiltersAndOrder() {
        let shell = makeShell()
        let hits: [String: VPThreadSearchMatch] = [
            "t2": .with { $0.thread = thread(2); $0.thread.status = .running },
            "t29": .with { $0.thread = thread(29) },
            "t404": .with { $0.thread = thread(404) },
            "t460": .with { $0.thread = thread(460) }
        ]
        for filter in SidebarFilter.allCases {
            for query in ["", "\n   ", "  swift ", "FIX/3", "未命名", "body"] {
                var rows = shell.threads
                let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if searching {
                    for (id, hit) in hits where rows[id] == nil { rows[id] = hit.thread }
                }
                let original = SidebarPlan(threads: Array(rows.values), projects: [], query: query, filter: filter,
                                           expandedProjects: [], searchMatches: Set(hits.keys)) { $0.title.isEmpty ? "未命名" : $0.title }
                let matches = shell.sidebar.search.matches(query: query, filter: filter, untitled: "未命名", hits: hits)
                #expect(matches == original.visible.map(\.id))
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"))
    func selectionCost() {
        let shell = makeShell(count: 10_000)
        let expanded: Set<String> = ["p0", "p3"]
        for indexed in [false, true] {
            var samples: [Double] = []
            var total = 0
            for n in 0..<85 {
                let id = "t\(n + 50)"
                let start = ContinuousClock.now
                if indexed {
                    let groups = shell.sidebar.sections(expandedProjects: expanded)
                    total += groups.recent(limit: 4, selection: id).count + groups.project("p0", limit: 15, selection: id).count
                } else {
                    let plan = SidebarPlan(threads: Array(shell.threads.values), projects: Array(shell.projects.values),
                                           query: "", filter: .all, expandedProjects: expanded, recentLimit: 4,
                                           projectLimit: 15, selectedThread: id)
                    total += plan.recent.count + (plan.projects["p0"]?.rows.count ?? 0)
                }
                let elapsed = start.duration(to: .now).components
                if n >= 5 { samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15) }
            }
            #expect(total == 85 * 19)
            samples.sort()
            print(String(format: "BASELINE sidebar 10k selection indexed=\(indexed) p50=%.4fms p95=%.4fms", samples[40], samples[75]))
        }
    }
}

private extension SidebarSearch {
    func matches(query: String, filter: SidebarFilter, untitled: String, hits: [String: VPThreadSearchMatch] = [:]) -> [String] {
        matches(labels: matchingLabels(query: query, untitled: untitled), filter: filter, hits: hits)
    }
}
