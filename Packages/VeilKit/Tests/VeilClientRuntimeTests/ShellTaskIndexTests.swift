import Observation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@MainActor @Suite struct ShellTaskIndexTests {
    private final class Flag: @unchecked Sendable { var raised = false }

    private func watch<T>(_ read: @escaping () -> T) -> Flag {
        let flag = Flag()
        withObservationTracking { _ = read() } onChange: { flag.raised = true }
        return flag
    }

    private func makeTask(id: String, stage: VPTaskStage, threadID: String = "",
                          chatID: String = "", msgID: String = "",
                          memberID: String = "", projectID: String = "prj_1",
                          parentID: String = "") -> VPTaskSummary {
        VPTaskSummary.with {
            $0.id = id
            $0.title = "Task \(id)"
            $0.stage = stage
            $0.threadID = threadID
            $0.projectID = projectID
            $0.parentTaskID = parentID
            if !memberID.isEmpty {
                $0.assignee = .with {
                    $0.kind = .member
                    $0.memberID = memberID
                    $0.memberName = "Alex"
                }
            }
            if !chatID.isEmpty {
                $0.source = .with {
                    $0.kind = msgID.isEmpty ? .chatComposer : .chatMessage
                    $0.chatID = chatID
                    $0.messageItemID = msgID
                }
            }
        }
    }

    @Test func secondaryIndexesStayConsistentAcrossSnapshotDeltaAndEviction() {
        let store = ShellStore()
        let t1 = makeTask(id: "tsk_1", stage: .awaitingReview, threadID: "thr_1",
                          chatID: "chat_1", msgID: "itm_1", memberID: "mem_1", projectID: "prj_1")
        let t2 = makeTask(id: "tsk_2", stage: .inProgress, threadID: "thr_2",
                          chatID: "chat_1", memberID: "mem_1", projectID: "prj_1", parentID: "tsk_1")

        store.apply(.with {
            $0.snapshot = .with {
                $0.tasks = [t1, t2]
            }
        }, seq: 1)

        #expect(store.tasks.count == 2)
        #expect(store.awaitingReviewCount == 1)
        #expect(store.task(forThread: "thr_1")?.id == "tsk_1")
        #expect(store.tasks(forChat: "chat_1").count == 2)
        #expect(store.tasks(forSourceMessage: "itm_1").map(\.id) == ["tsk_1"])
        #expect(store.tasks(forMember: "mem_1").count == 2)
        #expect(store.tasks(forProject: "prj_1").count == 2)
        #expect(store.subtasks(of: "tsk_1").map(\.id) == ["tsk_2"])

        // Task delta only invalidates task readers, not thread/project readers.
        let threadsFlag = watch { store.threads }
        let tasksFlag = watch { store.tasks }

        var t2Review = t2
        t2Review.stage = .awaitingReview
        store.apply(.with {
            $0.delta = .with {
                $0.tasks = [t2Review]
            }
        }, seq: 2)

        #expect(tasksFlag.raised)
        #expect(!threadsFlag.raised)
        #expect(store.awaitingReviewCount == 2)

        // Eviction via inactiveTaskIds clears all secondary indexes cleanly.
        store.apply(.with {
            $0.delta = .with {
                $0.inactiveTaskIds = ["tsk_1"]
            }
        }, seq: 3)

        #expect(store.tasks["tsk_1"] == nil)
        #expect(store.task(forThread: "thr_1") == nil)
        #expect(store.tasks(forSourceMessage: "itm_1").isEmpty)
        #expect(store.tasks(forChat: "chat_1").map(\.id) == ["tsk_2"])
        #expect(store.awaitingReviewCount == 1)
    }

    @Test func badgeReadersOnlyFollowTheirOwnMessageAndTask() {
        let store = ShellStore()
        var task = makeTask(id: "active", stage: .inProgress, threadID: "thread", chatID: "chat", msgID: "question")
        var other = makeTask(id: "other", stage: .todo, threadID: "other-thread", chatID: "elsewhere")
        store.apply(.with { $0.snapshot.tasks = [task, other] }, seq: 1)

        let message = watch { store.tasks(forSourceMessage: "question") }
        let nextMessage = watch { store.tasks(forSourceMessage: "next") }
        let unused = watch { store.tasks(forSourceMessage: "unrelated") }
        let chat = watch { store.tasks(forChat: "chat") }
        let delegated = watch { store.tasks(forChat: "parent") }
        let row = watch { store[task: "active"] }
        let bar = watch { store.task(forThread: "thread") }
        let nextBar = watch { store.task(forThread: "new-thread") }
        let count = watch { store.awaitingReviewCount }
        other.updatedAtMs = 40
        store.apply(.with { $0.delta.tasks = [other] }, seq: 2)
        #expect(!message.raised && !chat.raised && !row.raised && !bar.raised && !count.raised)

        let original = task
        task.threadID = "new-thread"
        task.source = .with { $0.kind = .delegation; $0.threadID = "parent"; $0.messageItemID = "next" }
        task.stage = .awaitingReview
        // A replay, then two edits in one delta whose final value is unchanged.
        store.apply(.with { $0.delta.tasks = [task] }, seq: 2)
        store.apply(.with { $0.delta.tasks = [task, original] }, seq: 3)
        #expect(!message.raised && !nextMessage.raised && !row.raised && !bar.raised && !count.raised)

        store.apply(.with { $0.delta.tasks = [task] }, seq: 4)
        #expect(message.raised && nextMessage.raised && chat.raised && delegated.raised && !unused.raised)
        #expect(row.raised && bar.raised && nextBar.raised && count.raised)
        #expect(store.task(forThread: "thread") == nil)
        #expect(store.tasks(forChat: "chat").isEmpty)
        #expect(store.tasks(forChat: "parent") == [task])
        #expect(store.tasks(forSourceMessage: "next") == [task])
        let removal = watch { store.tasks(forSourceMessage: "next") }
        store.apply(.with { $0.delta.inactiveTaskIds = ["active"] }, seq: 5)
        #expect(removal.raised && !unused.raised)
        #expect(store[task: "active"] == nil)
        let reinsertion = watch { store[task: "active"] }
        store.apply(.with { $0.snapshot.tasks = [task] }, seq: 6)
        #expect(reinsertion.raised)
        #expect(store[task: "active"] == task)
    }

    @Test func incrementalBadgeIndexesMatchFreshSnapshotsAfterEveryEdit() {
        func example(_ n: Int, _ revision: Int) -> VPTaskSummary {
            let key = n + revision
            var task = makeTask(id: "t\(n)", stage: key % 3 == 0 ? .awaitingReview : .inProgress,
                                threadID: key % 5 == 0 ? "" : "thr\(n)",
                                chatID: "chat\(key % 4)", msgID: "m\(key % 9)",
                                memberID: key % 6 == 0 ? "" : "p\(key % 7)",
                                projectID: "prj\(key % 5)", parentID: key % 4 == 0 ? "" : "parent\(key % 3)")
            task.updatedAtMs = Int64(key % 10)
            task.archived = key % 11 == 0
            if key % 8 == 0 { task.clearSource() }
            if key % 7 == 0 { task.source = .with { $0.kind = .delegation; $0.threadID = "chat1" } }
            return task
        }
        var live = ShellModel()
        var reference = (0..<120).map { example($0, 0) }
        live.apply(.with { $0.snapshot.tasks = reference }, seq: 1)
        for n in 1...110 {
            let slot = (n * 19) % 133
            var updates = [example(slot, n)]
            if n % 4 == 0 { updates.append(example((slot + 1) % 133, n)) }
            if n % 8 == 0 { updates.append(example(slot, n + 1)) }
            // Keep the established tie-break even for a temporarily shared thread.
            if n == 65 { updates[0].threadID = reference[0].threadID }
            let removed = n % 6 == 0 ? ["t\(slot)", "t\((slot + 2) % 133)"] : []
            let seq = UInt64(n + 1)
            live.apply(.with { $0.delta.tasks = updates; $0.delta.inactiveTaskIds = removed }, seq: seq)
            for task in updates {
                reference.removeAll { $0.id == task.id }
                reference.append(task)
            }
            reference.removeAll { removed.contains($0.id) }
            var fresh = ShellModel()
            fresh.apply(.with { $0.snapshot.tasks = reference }, seq: seq)
            #expect(live == fresh, "After delta \(n)")
            #expect(live.awaitingReviewCount == reference.count { !$0.archived && $0.stage == .awaitingReview })
        }
    }
}
