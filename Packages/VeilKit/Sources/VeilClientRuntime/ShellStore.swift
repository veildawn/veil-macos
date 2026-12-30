import Foundation
import Observation
import VeilProtocol

/// The shell for views (§16.2). `ShellModel` stays the pure reducer; this store
/// publishes each collection on its own and only when an update touched it, so
/// a thread's status tick does not re-render every view that reads providers or
/// projects, and the reverse.
@MainActor @Observable
public final class ShellStore {
    public private(set) var projects: [String: VPProject] = [:]
    /// Bulk readers observe the dictionary. Rows track their own ID, including
    /// removal and later reinsertion. Both read the reducer's single snapshot.
    public var threads: [String: VPThreadSummary] {
        access(keyPath: \.threads)
        return model.threads
    }
    public subscript(thread id: String) -> VPThreadSummary? {
        _ = threadSnapshot
        threadChanges.access(self, keyPath: \.[thread: id])
        return model.threads[id]
    }
    /// Retaining a background page depends on membership, even when its
    /// title, status or preview is changing on every update.
    public subscript(containsThread id: String) -> Bool {
        _ = threadSnapshot
        threadChanges.access(self, keyPath: \.[containsThread: id])
        return model.threads[id] != nil
    }
    @ObservationIgnored private let threadChanges = ObservationRegistrar()
    private var threadSnapshot: UInt64 = 0
    public private(set) var threadCount = 0
    @ObservationIgnored private var pendingCount = 0
    public private(set) var hasPendingRequests = false

    @ObservationIgnored private var sidebarIndex: SidebarIndex?
    public var sidebar: SidebarIndex {
        if let sidebarIndex { return sidebarIndex }
        let index = SidebarIndex(model)
        sidebarIndex = index
        return index
    }

    private struct ChatTasks {
        var ids = Set<String>()
        var activity = TeamPlan.TaskActivity()

        mutating func add(_ id: String, to group: TeamPlan.TaskGroup) {
            ids.insert(id)
            activity.record(group)
        }
    }
    @ObservationIgnored private var chatTasks: [String: ChatTasks]?
    @ObservationIgnored private var directory: (chats: [String: VPTeamChat], order: TeamPlan.ChatDirectory)?
    private var chatOrderRevision: UInt64 = 0
    @ObservationIgnored private var badgeChatIDs = Set<String>()
    private var chatBadgeRevision: UInt64 = 0

    public var tasks: [String: VPTaskSummary] {
        taskChanges.access(self, keyPath: \.tasks)
        return model.tasks
    }
    @ObservationIgnored private let taskChanges = ObservationRegistrar()
    private var taskSnapshot: UInt64 = 0
    public private(set) var awaitingReviewCount = 0
    public private(set) var providers: [String: VPProviderInstance] = [:]
    public private(set) var counts = VPCounts()
    public private(set) var setup = VPSetupState()
    public private(set) var hasSnapshot = false
    /// The reduced value, for diffs and plans that compare two shells.
    @ObservationIgnored public private(set) var model = ShellModel()
    @ObservationIgnored private var revision: UInt64 = 0

    public init() {}

    /// The last applied `seq`, for resuming the subscription.
    public var cursor: UInt64 { model.cursor }

    public func apply(_ update: VPShellUpdate, seq: UInt64) {
        _ = applyReturningPriorValues(update, seq: seq)
    }

    private struct PreparedSnapshot: Sendable {
        let model: ShellModel
        let threadsChanged: Bool
        let tasksChanged: Bool
        let pendingCount: Int
        let sidebar: SidebarSnapshot?

        init?(_ update: VPShellUpdate, seq: UInt64, prior: ShellModel, expanded: Set<String>?) {
            guard case .snapshot = update.kind else { return nil }
            var next = ShellModel()
            next.apply(update, seq: seq)
            model = next
            threadsChanged = next.threads != prior.threads
            tasksChanged = next.tasks != prior.tasks
            pendingCount = threadsChanged ? next.threads.values.count { $0.pendingRequests > 0 } : 0
            sidebar = threadsChanged ? expanded.map { SidebarSnapshot(next, expanded: $0) } : nil
        }
    }

    /// Consume subscription frames in order. A large reconnect can decode,
    /// compare and index thousands of threads without blocking scrolling.
    /// Small deltas stay synchronous, including observation and publication.
    /// The previous model contains only affected threads for a small delta.
    public func applyFrame(_ payload: Data, seq: UInt64) async throws -> (update: VPShellUpdate, prior: ShellModel)? {
        try Task.checkCancellation()
        guard payload.count >= 64 * 1024 else {
            guard let update = try? VPShellUpdate(serializedBytes: payload), update.kind != nil else { return nil }
            return (update, applyReturningPriorValues(update, seq: seq))
        }

        let start = revision
        let decoded = await Task.detached(priority: .userInitiated) { [prior = model, expanded = sidebarIndex?.lastExpandedProjects]
            () -> (VPShellUpdate, PreparedSnapshot?)? in
            guard let update = try? VPShellUpdate(serializedBytes: payload), update.kind != nil else { return nil }
            return (update, PreparedSnapshot(update, seq: seq, prior: prior, expanded: expanded))
        }.value
        try Task.checkCancellation()
        guard let (update, snapshot) = decoded else { return nil }
        // A replaced subscription must never publish comparisons made
        // against a different shell, even when both used the same cursor.
        guard start == revision else { throw CancellationError() }
        return (update, applyReturningPriorValues(update, seq: seq, prepared: snapshot))
    }

    /// Apply an update and return the prior values needed for comparisons.
    /// For a delta, only affected threads are guaranteed to be present. A
    /// removed project needs its entire membership, including unchanged IDs.
    /// Read the complete current state from model after this call.
    func applyReturningPriorValues(_ update: VPShellUpdate, seq: UInt64) -> ShellModel {
        applyReturningPriorValues(update, seq: seq, prepared: nil)
    }

    private func applyReturningPriorValues(_ update: VPShellUpdate, seq: UInt64, prepared: PreparedSnapshot?) -> ShellModel {
        var previous = model
        var ids = Set<String>()
        var patchThreads = false
        if case let .delta(delta) = update.kind {
            ids = Set(delta.inactiveThreadIds)
            for thread in delta.threads { ids.insert(thread.id) }
            // For a small delta, copying all threads costs more than two
            // lookups per changed key. Bulk replacements favor the full map.
            if delta.removedProjectIds.isEmpty, ids.count <= model.threads.count / 64 {
                previous.threads = Dictionary(minimumCapacity: ids.count)
                for id in ids { previous.threads[id] = model.threads[id] }
                patchThreads = true
            }
        }
        var next = prepared?.model ?? previous
        if prepared == nil { next.apply(update, seq: seq) }
        let changedIDs: Set<String>?
        let projects: Bool
        let taskLookups: Set<TaskLookup>?
        let providers: Bool
        switch update.kind {
        case .snapshot:
            changedIDs = prepared?.threadsChanged ?? (next.threads != model.threads) ? nil : []
            projects = true
            taskLookups = prepared?.tasksChanged ?? (next.tasks != model.tasks) ? nil : []
            providers = true
        case let .delta(delta):
            // Compare only the final value of each touched key. A delta can
            // repeat an ID, remove it, or be a replay ignored by the reducer.
            changedIDs = ids.filter { model.threads[$0] != next.threads[$0] }
            projects = !delta.projects.isEmpty || !delta.removedProjectIds.isEmpty
            taskLookups = changedLookups(delta, next: next)
            providers = !delta.providers.isEmpty || !delta.removedProviderIds.isEmpty
        case nil:
            return previous
        }
        revision &+= 1

        // Publish a full model, including when the reducer ignored a replay
        // or a delta only updated a different collection.
        func commit() {
            if patchThreads, let changedIDs {
                for id in changedIDs { model.threads[id] = next.threads[id] }
                next.threads = model.threads
            }
            model = next
        }

        if let taskLookups {
            for key in taskLookups { taskChanges.willSet(self, keyPath: \.[lookup: key]) }
        }
        if taskLookups?.isEmpty != true { taskChanges.willSet(self, keyPath: \.tasks) }
        let threadsChanged = changedIDs?.isEmpty != true
        if threadsChanged {
            var badgeChanged = changedIDs == nil
            var changedMembership = [String]()
            if let changedIDs {
                for id in changedIDs {
                    threadChanges.willSet(self, keyPath: \.[thread: id])
                    let old = previous.threads[id], new = next.threads[id]
                    if old == nil || new == nil {
                        threadChanges.willSet(self, keyPath: \.[containsThread: id])
                        changedMembership.append(id)
                    }
                    if (old?.pendingRequests ?? 0) > 0 { pendingCount -= 1 }
                    if (new?.pendingRequests ?? 0) > 0 { pendingCount += 1 }
                    if !badgeChanged, badgeChatIDs.contains(id) {
                        badgeChanged = old?.turnCompletedAtMs != new?.turnCompletedAtMs
                            || Self.pendingChatTime(old) != Self.pendingChatTime(new)
                    }
                }
            } else {
                pendingCount = prepared?.pendingCount ?? next.threads.values.count { $0.pendingRequests > 0 }
            }
            withMutation(keyPath: \.threads) { commit() }
            if badgeChanged { chatBadgeRevision &+= 1 }
            invalidateChatOrder(from: previous, to: next, changedIDs: changedIDs)
            updateChatActivity(from: previous, to: next, changedIDs: changedIDs)
            if let changedIDs {
                for id in changedIDs { threadChanges.didSet(self, keyPath: \.[thread: id]) }
                for id in changedMembership { threadChanges.didSet(self, keyPath: \.[containsThread: id]) }
            } else {
                threadSnapshot &+= 1
            }
            if threadCount != next.threads.count { threadCount = next.threads.count }
            if hasPendingRequests != (pendingCount > 0) { hasPendingRequests = pendingCount > 0 }
        } else {
            commit()
        }
        if threadsChanged || projects {
            sidebarIndex?.update(from: previous, to: next, changedIDs: changedIDs, projectsChanged: projects,
                                 prepared: prepared?.sidebar)
        }
        if projects, self.projects != model.projects { self.projects = model.projects }
        if taskLookups?.isEmpty != true {
            if let taskLookups {
                for key in taskLookups { taskChanges.didSet(self, keyPath: \.[lookup: key]) }
            } else {
                taskSnapshot &+= 1
            }
            taskChanges.didSet(self, keyPath: \.tasks)
            if awaitingReviewCount != model.awaitingReviewCount { awaitingReviewCount = model.awaitingReviewCount }
        }
        if providers, self.providers != model.providers { self.providers = model.providers }
        if counts != model.counts { counts = model.counts }
        if setup != model.setup { setup = model.setup }
        if hasSnapshot != model.hasSnapshot { hasSnapshot = model.hasSnapshot }
        return previous
    }

    /// Share membership and badge totals between the chat list, header and
    /// task panel. Subscribe to titles only when rendering the tasks themselves.
    private subscript(delegated chatID: String) -> ChatTasks {
        _ = threadSnapshot
        threadChanges.access(self, keyPath: \.[delegated: chatID])
        if chatTasks == nil {
            var index = [String: ChatTasks]()
            for thread in model.threads.values {
                guard let task = TeamPlan.TaskContribution(thread) else { continue }
                index[task.chatID, default: .init()].add(thread.id, to: task.group)
            }
            chatTasks = index
        }
        return chatTasks?[chatID] ?? .init()
    }

    public func chatRow(_ chat: VPTeamChat, lastSeenAtMs: (String) -> Int64) -> TeamPlan.ChatRow {
        TeamPlan.chatRow(chat, thread: self[thread: chat.id], activity: self[delegated: chat.id].activity,
                         lastSeenAtMs: lastSeenAtMs)
    }

    private static func pendingChatTime(_ thread: VPThreadSummary?) -> Int64? {
        guard let thread, thread.pendingRequests > 0, TeamPlan.isChat(thread),
              thread.lifecycle != .archived, thread.lifecycle != .done else { return nil }
        return thread.updatedAtMs
    }

    /// The rail depends on completions and the latest pending request.
    /// Avoid subscribing it to every preview or status tick in every chat.
    public func chatBadge(in team: TeamModel, lastSeenAtMs: (String) -> Int64) -> (visible: Bool, pendingID: String?) {
        _ = chatBadgeRevision
        badgeChatIDs = Set(team.chatsByID.keys)
        var pending: (Int64, String)?
        if pendingCount > 0 {
            for id in badgeChatIDs {
                guard let time = Self.pendingChatTime(model.threads[id]) else { continue }
                if let pending, pending > (time, id) { continue }
                pending = (time, id)
            }
        }
        if let pending { return (true, pending.1) }
        let unread = team.chatsByID.values.contains { chat in
            guard !chat.muted, let thread = model.threads[chat.id] else { return false }
            return TeamPlan.hasUnread(thread, lastSeenAtMs: lastSeenAtMs(chat.id))
        }
        return (unread, nil)
    }

    /// All windows share a host's directory. The team snapshot normally
    /// shares dictionary storage, including on selection and unread changes.
    public func chatDirectory(in team: TeamModel) -> TeamPlan.ChatDirectory {
        _ = chatOrderRevision
        if let directory, directory.chats == team.chatsByID { return directory.order }
        let order = TeamPlan.ChatDirectory(team.chatsByID, threads: model.threads)
        directory = (team.chatsByID, order)
        return order
    }

    private func invalidateChatOrder(from previous: ShellModel, to next: ShellModel, changedIDs: Set<String>?) {
        guard let directory else { return }
        if let changedIDs, !changedIDs.contains(where: { id in
            guard let chat = directory.chats[id] else { return false }
            let old = previous.threads[id], new = next.threads[id]
            if (old?.pinned ?? false) != (new?.pinned ?? false) { return true }
            let oldTime = old?.updatedAtMs ?? chat.updatedAtMs
            let newTime = new?.updatedAtMs ?? chat.updatedAtMs
            // More activity on the first chat cannot move it any higher.
            let first = chat.kind == .direct ? directory.order.directs.first : directory.order.groups.first
            return oldTime != newTime && (id != first || newTime < oldTime)
        }) { return }
        self.directory = nil
        chatOrderRevision &+= 1
    }

    public func taskActivity(forChat chatID: String) -> TeamPlan.TaskActivity { self[delegated: chatID].activity }
    public func hasTaskThreads(forChat chatID: String) -> Bool { !self[delegated: chatID].ids.isEmpty }
    public func taskThreads(forChat chatID: String) -> [VPThreadSummary] {
        self[delegated: chatID].ids.compactMap { self[thread: $0] }
    }

    public func visibleTask(_ id: String?, in chatID: String) -> String? {
        TeamPlan.visibleTask(id, chatID: chatID, threadForID: { self[thread: $0] }, taskForID: { self[task: $0] })
    }

    private func updateChatActivity(from previous: ShellModel, to next: ShellModel, changedIDs: Set<String>?) {
        guard chatTasks != nil else { return }
        guard let changedIDs else { chatTasks = nil; return }
        for id in changedIDs {
            let old = previous.threads[id].flatMap(TeamPlan.TaskContribution.init)
            let new = next.threads[id].flatMap(TeamPlan.TaskContribution.init)
            guard old != new else { continue }
            if let old {
                threadChanges.withMutation(of: self, keyPath: \.[delegated: old.chatID]) {
                    chatTasks?[old.chatID]?.ids.remove(id)
                    chatTasks?[old.chatID]?.activity.record(old.group, by: -1)
                    if chatTasks?[old.chatID]?.ids.isEmpty == true { chatTasks?[old.chatID] = nil }
                }
            }
            if let new {
                threadChanges.withMutation(of: self, keyPath: \.[delegated: new.chatID]) {
                    chatTasks?[new.chatID, default: .init()].add(id, to: new.group)
                }
            }
        }
    }

    // An unrelated task update must not re-evaluate every ChatSourceTaskBadges
    // or a conversation's task bar. Subscribe even when a lookup is empty.
    private enum TaskLookup: Hashable {
        case id(String), thread(String), chat(String), message(String)
    }

    private func changedLookups(_ delta: VPShellDelta, next: ShellModel) -> Set<TaskLookup> {
        guard !delta.tasks.isEmpty || !delta.inactiveTaskIds.isEmpty else { return [] }
        var ids = Set(delta.inactiveTaskIds)
        for task in delta.tasks { ids.insert(task.id) }
        var keys = Set<TaskLookup>()
        for id in ids {
            let old = model.tasks[id]
            let new = next.tasks[id]
            guard old != new else { continue }
            keys.insert(.id(id))
            // Moving or removing a task also invalidates the old message.
            for case let task? in [old, new] {
                if !task.threadID.isEmpty { keys.insert(.thread(task.threadID)) }
                if !task.indexedChatID.isEmpty { keys.insert(.chat(task.indexedChatID)) }
                if !task.source.messageItemID.isEmpty { keys.insert(.message(task.source.messageItemID)) }
            }
        }
        return keys
    }

    private subscript(lookup key: TaskLookup) -> [VPTaskSummary] {
        _ = taskSnapshot
        taskChanges.access(self, keyPath: \.[lookup: key])
        switch key {
        case .id(let id): return model.tasks[id].map { [$0] } ?? []
        case .thread(let id): return model.task(forThread: id).map { [$0] } ?? []
        case .chat(let id): return model.tasks(forChat: id)
        case .message(let id): return model.tasks(forSourceMessage: id)
        }
    }

    public subscript(task id: String) -> VPTaskSummary? { self[lookup: .id(id)].first }
    public func task(forThread id: String) -> VPTaskSummary? { self[lookup: .thread(id)].first }
    public func tasks(forChat id: String) -> [VPTaskSummary] { self[lookup: .chat(id)] }
    public func tasks(forSourceMessage id: String) -> [VPTaskSummary] { self[lookup: .message(id)] }

    public func tasks(forMember memberID: String) -> [VPTaskSummary] {
        _ = tasks
        return model.tasks(forMember: memberID)
    }

    public func tasks(forProject projectID: String) -> [VPTaskSummary] {
        _ = tasks
        return model.tasks(forProject: projectID)
    }

    public func subtasks(of parentTaskID: String) -> [VPTaskSummary] {
        _ = tasks
        return model.subtasks(of: parentTaskID)
    }

    /// Threads in sidebar order: group, then most recently updated first.
    public func threads(in group: VPThreadGroup) -> [VPThreadSummary] { ShellModel.threads(threads.values, in: group) }

    public var readyProviders: [VPProviderInstance] { ShellModel.ready(providers.values) }
}
