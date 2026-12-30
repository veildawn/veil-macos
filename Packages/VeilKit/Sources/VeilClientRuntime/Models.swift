import Foundation
import VeilProtocol

extension VPContextUsage {
    /// THR-14. An unknown window is distinct from a reported empty context.
    /// Keep the unbounded ratio for agents that can report over-limit usage.
    public var fractionUsed: Double? {
        windowTokens > 0 ? Double(usedTokens) / Double(windowTokens) : nil
    }

    public var remainingTokens: UInt64? {
        guard windowTokens > 0 else { return nil }
        return usedTokens < windowTokens ? windowTokens - usedTokens : 0
    }

    public var reportedAt: Date? {
        reportedAtMs > 0 ? Date(timeIntervalSince1970: Double(reportedAtMs) / 1000) : nil
    }
}

extension VPTaskSummary {
    var indexedChatID: String {
        if !source.chatID.isEmpty { return source.chatID }
        return source.kind == .delegation ? source.threadID : ""
    }

    var indexedMemberID: String { assignee.kind == .member ? assignee.memberID : "" }
    var countsForReview: Bool { !archived && stage == .awaitingReview }
}

/// The sidebar state, built from `shell.subscribe` (§11.2). Pure value type:
/// the same reducer runs on the Mac and on iPhone.
public struct ShellModel: Sendable, Equatable {
    public var cursor: UInt64 = 0
    public var projects: [String: VPProject] = [:]
    public var threads: [String: VPThreadSummary] = [:]
    private var taskSummaries: [String: VPTaskSummary] = [:]
    public var tasks: [String: VPTaskSummary] {
        get { taskSummaries }
        set {
            taskSummaries = newValue
            rebuildTaskIndexes()
        }
    }
    public var providers: [String: VPProviderInstance] = [:]
    public var counts = VPCounts()
    public var setup = VPSetupState()
    public var hasSnapshot = false

    // Secondary task indexes kept in sync on every apply (RT-01).
    private var hasSharedTaskThreads = false
    public private(set) var awaitingReviewCount = 0
    public private(set) var tasksByThreadID: [String: String] = [:]
    public private(set) var tasksBySourceChatID: [String: [String]] = [:]
    public private(set) var tasksBySourceMessageID: [String: [String]] = [:]
    public private(set) var tasksByAssigneeMemberID: [String: [String]] = [:]
    public private(set) var tasksByProjectID: [String: [String]] = [:]
    public private(set) var tasksByParentTaskID: [String: [String]] = [:]

    public init() {}

    public mutating func apply(_ update: VPShellUpdate, seq: UInt64) {
        switch update.kind {
        case let .snapshot(snapshot):
            projects = Dictionary(snapshot.projects.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            threads = Dictionary(snapshot.threads.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            tasks = Dictionary(snapshot.tasks.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            providers = Dictionary(snapshot.providers.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            counts = snapshot.counts
            setup = snapshot.setup
            hasSnapshot = true
            cursor = seq
        case let .delta(delta):
            guard !hasSnapshot || seq == 0 || seq > cursor else { return }
            for project in delta.projects { projects[project.id] = project }
            for id in delta.removedProjectIds { projects[id] = nil }
            for thread in delta.threads { threads[thread.id] = thread }
            for id in delta.inactiveThreadIds { threads[id] = nil }
            if !delta.tasks.isEmpty || !delta.inactiveTaskIds.isEmpty { applyTasks(delta) }
            for provider in delta.providers { providers[provider.id] = provider }
            for id in delta.removedProviderIds { providers[id] = nil }
            if delta.hasCounts { counts = delta.counts }
            if delta.hasSetup { setup = delta.setup }
            if seq > 0 { cursor = seq }
        case nil:
            break
        }
    }

    private mutating func rebuildTaskIndexes() {
        var byThread: [String: String] = [:]
        var byChat: [String: [String]] = [:]
        var byMessage: [String: [String]] = [:]
        var byMember: [String: [String]] = [:]
        var byProject: [String: [String]] = [:]
        var byParent: [String: [String]] = [:]
        awaitingReviewCount = 0
        hasSharedTaskThreads = false
        for task in tasks.values.sorted(by: { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }) {
            if task.countsForReview { awaitingReviewCount += 1 }
            if !task.threadID.isEmpty {
                if byThread.updateValue(task.id, forKey: task.threadID) != nil { hasSharedTaskThreads = true }
            }
            let chat = task.indexedChatID
            if !chat.isEmpty { byChat[chat, default: []].append(task.id) }
            let message = task.source.messageItemID
            if !message.isEmpty { byMessage[message, default: []].append(task.id) }
            let member = task.indexedMemberID
            if !member.isEmpty { byMember[member, default: []].append(task.id) }
            if !task.projectID.isEmpty { byProject[task.projectID, default: []].append(task.id) }
            if !task.parentTaskID.isEmpty { byParent[task.parentTaskID, default: []].append(task.id) }
        }
        tasksByThreadID = byThread
        tasksBySourceChatID = byChat
        tasksBySourceMessageID = byMessage
        tasksByAssigneeMemberID = byMember
        tasksByProjectID = byProject
        tasksByParentTaskID = byParent
    }

    // Most updates change a single conversation badge. Avoid sorting every
    // task and rebuilding six dictionaries to move it within its own groups.
    private mutating func applyTasks(_ delta: VPShellDelta) {
        let count = delta.tasks.count + delta.inactiveTaskIds.count
        // A full pass preserves the snapshot tie-break for shared threads.
        if hasSharedTaskThreads || count > min(64, max(1, taskSummaries.count / 8)) {
            for task in delta.tasks { taskSummaries[task.id] = task }
            for id in delta.inactiveTaskIds { taskSummaries[id] = nil }
            rebuildTaskIndexes()
            return
        }
        for task in delta.tasks { replaceTask(task.id, with: task) }
        for id in delta.inactiveTaskIds { replaceTask(id, with: nil) }
        if hasSharedTaskThreads { rebuildTaskIndexes() }
    }

    private mutating func replaceTask(_ id: String, with task: VPTaskSummary?) {
        let prior = taskSummaries[id]
        guard prior != task else { return }
        taskSummaries[id] = task
        if prior?.countsForReview == true { awaitingReviewCount -= 1 }
        if task?.countsForReview == true { awaitingReviewCount += 1 }
        if prior?.threadID != task?.threadID {
            if let old = prior?.threadID, !old.isEmpty { tasksByThreadID[old] = nil }
            if let new = task?.threadID, !new.isEmpty,
               tasksByThreadID.updateValue(id, forKey: new) != nil { hasSharedTaskThreads = true }
        }

        let summaries = taskSummaries
        func move(_ index: inout [String: [String]], from old: String?, to new: String?) {
            guard old != new || prior?.updatedAtMs != task?.updatedAtMs else { return }
            if let old, !old.isEmpty {
                index[old]?.removeAll { $0 == id }
                if index[old]?.isEmpty == true { index[old] = nil }
            }
            guard let new, !new.isEmpty, let task else { return }
            var group = index[new] ?? []
            var low = 0
            var high = group.count
            while low < high {
                let middle = (low + high) / 2
                let other = group[middle]
                if (summaries[other]?.updatedAtMs ?? 0, other) > (task.updatedAtMs, id) {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            group.insert(id, at: low)
            index[new] = group
        }
        move(&tasksBySourceChatID, from: prior?.indexedChatID, to: task?.indexedChatID)
        move(&tasksBySourceMessageID, from: prior?.source.messageItemID, to: task?.source.messageItemID)
        move(&tasksByAssigneeMemberID, from: prior?.indexedMemberID, to: task?.indexedMemberID)
        move(&tasksByProjectID, from: prior?.projectID, to: task?.projectID)
        move(&tasksByParentTaskID, from: prior?.parentTaskID, to: task?.parentTaskID)
    }

    public func task(forThread threadID: String) -> VPTaskSummary? {
        tasksByThreadID[threadID].flatMap { tasks[$0] }
    }

    public func tasks(forChat chatID: String) -> [VPTaskSummary] {
        (tasksBySourceChatID[chatID] ?? []).compactMap { tasks[$0] }
    }

    public func tasks(forSourceMessage itemID: String) -> [VPTaskSummary] {
        (tasksBySourceMessageID[itemID] ?? []).compactMap { tasks[$0] }
    }

    public func tasks(forMember memberID: String) -> [VPTaskSummary] {
        (tasksByAssigneeMemberID[memberID] ?? []).compactMap { tasks[$0] }
    }

    public func tasks(forProject projectID: String) -> [VPTaskSummary] {
        (tasksByProjectID[projectID] ?? []).compactMap { tasks[$0] }
    }

    public func subtasks(of parentTaskID: String) -> [VPTaskSummary] {
        (tasksByParentTaskID[parentTaskID] ?? []).compactMap { tasks[$0] }
    }

    /// Threads in sidebar order: group, then most recently updated first.
    public func threads(in group: VPThreadGroup) -> [VPThreadSummary] { Self.threads(threads.values, in: group) }

    public var readyProviders: [VPProviderInstance] { Self.ready(providers.values) }

    static func threads(_ threads: some Sequence<VPThreadSummary>, in group: VPThreadGroup) -> [VPThreadSummary] {
        threads.filter { $0.group == group }.sorted { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
    }

    static func ready(_ providers: some Sequence<VPProviderInstance>) -> [VPProviderInstance] {
        providers
            .filter { $0.state == .ready || $0.state == .updateAvailable || $0.state == .cannotAutoUpdate }
            .sorted { ($0.driver, $0.isDefault ? 0 : 1, $0.displayName.localizedLowercase, $0.id) < ($1.driver, $1.isDefault ? 0 : 1, $1.displayName.localizedLowercase, $1.id) }
    }
}

/// A queued turn paired with its user message item, ordered ahead of execution.
public struct QueuedTurnEntry: Identifiable, Equatable, Sendable {
    public let turn: VPTurn
    public let item: VPItem?
    public var id: String { turn.id }

    public init(turn: VPTurn, item: VPItem?) {
        self.turn = turn
        self.item = item
    }
}

private extension VPItem {
    mutating func applyTextAppend(_ append: VPTextAppend) {
        if append.replace {
            text = append.text
            textTruncated = false
        } else if !textTruncated && !append.text.isEmpty {
            // The generated protobuf getter returns a copy. Take ownership
            // before appending so successive tokens can reuse String capacity.
            // A displayed snapshot still owns its original text through COW.
            var body = String()
            swap(&body, &text)
            body.append(append.text)
            text = body
        }
        // A truncated preview cannot accept suffixes until it is replaced.
    }
}

/// One thread's timeline, built from `thread.subscribe`. Items keep a stable
/// ordinal order; text arrives as ordered appends.
public struct ThreadModel: Sendable, Equatable {
    public var cursor: UInt64 = 0
    public var thread: VPThreadSummary?
    public var turns: [String: VPTurn] = [:]
    public var items: [String: VPItem] = [:]
    private var subagents: [String: VPItem] = [:]
    public var order: [String] = []
    public var requests: [String: VPRuntimeRequest] = [:]
    public var resolvedQuestions: [VPRuntimeRequest] = []
    public private(set) var recentDecisions: [VPDecisionReceipt] = []
    public var browserSpace: VPBrowserSpace?
    public var hasMoreBefore = false
    public var hasSnapshot = false

    public init() {}

    /// Providers generally touch updatedAt on each token. Keep the real
    /// metadata/cursor in the model but coalesce the corresponding UI writes.
    public func isTextStream(_ delta: VPThreadDelta) -> Bool {
        guard !delta.hasThread, !delta.hasBrowserSpace, delta.turns.isEmpty, delta.requests.isEmpty,
              !delta.appends.isEmpty, !delta.appends.contains(where: \.replace) else { return false }
        return delta.items.allSatisfy { item in
            guard item.kind == .assistantMessage || item.kind == .reasoning,
                  var prior = items[item.id], delta.appends.contains(where: { $0.itemID == item.id }) else { return false }
            prior.text = item.text
            prior.textTruncated = item.textTruncated
            prior.updatedAtMs = item.updatedAtMs
            return prior == item
        }
    }

    public func completeText(for id: String) -> String? {
        guard let item = items[id], !item.textTruncated else { return nil }
        return item.text
    }

    private static func isActiveTurnStatus(_ status: VPTurnStatus) -> Bool {
        switch status {
        case .starting, .running, .waitingRequest: true
        default: false
        }
    }

    private func isSettledNativeReasoning(_ item: VPItem) -> Bool {
        guard item.kind == .reasoning, !item.turnID.isEmpty, let turn = turns[item.turnID] else { return false }
        return !Self.isActiveTurnStatus(turn.status)
    }

    private mutating func pruneSettledReasoning() {
        var pruned = false
        for (id, item) in items where isSettledNativeReasoning(item) {
            items.removeValue(forKey: id)
            pruned = true
        }
        if pruned {
            order.removeAll { items[$0] == nil }
        }
    }

    public mutating func apply(_ update: VPThreadUpdate, seq: UInt64) {
        switch update.kind {
        case let .snapshot(snapshot):
            thread = snapshot.thread
            turns = Dictionary(snapshot.turns.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            let visibleItems = snapshot.items.filter { !isSettledNativeReasoning($0) }
            items = Dictionary(visibleItems.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            subagents = Dictionary(snapshot.earlierSubagents.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            for item in visibleItems where item.toolCall.hasSubagent { subagents[item.id] = item }
            requests = Dictionary(snapshot.requests.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            recentDecisions = []
            for receipt in snapshot.recentDecisions { recordReceipt(receipt) }
            resolvedQuestions = Array(
                snapshot.requests
                    .filter { $0.kind == .question && $0.status != .open }
                    .sorted { ($0.createdAtMs, $0.id) < ($1.createdAtMs, $1.id) }
                    .suffix(20)
            )
            hasMoreBefore = snapshot.hasMoreBefore_p
            browserSpace = snapshot.hasBrowserSpace ? snapshot.browserSpace : nil
            order = visibleItems.map(\.id)
            if order.count != items.count || !zip(visibleItems, visibleItems.dropFirst()).allSatisfy({ $0.ordinal < $1.ordinal }) {
                reorder()
            }
            hasSnapshot = true
            cursor = seq
        case let .delta(delta):
            guard !hasSnapshot || seq == 0 || seq > cursor else { return }
            if delta.hasThread { thread = delta.thread }
            if delta.hasBrowserSpace { browserSpace = delta.browserSpace }
            for turn in delta.turns { turns[turn.id] = turn }
            // Usage or model changes on a running turn cannot settle reasoning.
            if delta.turns.contains(where: { !Self.isActiveTurnStatus($0.status) }) {
                pruneSettledReasoning()
            }
            var outOfOrder = false
            for item in delta.items {
                if isSettledNativeReasoning(item) {
                    if items.removeValue(forKey: item.id) != nil {
                        order.removeAll { $0 == item.id }
                    }
                    continue
                }
                if subagents[item.id] != nil, items[item.id] == nil {
                    subagents[item.id] = item
                    continue
                }
                if item.toolCall.hasSubagent { subagents[item.id] = item }
                else { subagents[item.id] = nil }
                if var existing = items[item.id] {
                    let text = existing.text, truncated = existing.textTruncated
                    existing = item
                    existing.text = text
                    existing.textTruncated = truncated
                    items[item.id] = existing
                } else {
                    if let last = order.last, let prior = items[last], prior.ordinal >= item.ordinal { outOfOrder = true }
                    items[item.id] = item
                    order.append(item.id)
                }
            }
            for append in delta.appends {
                items[append.itemID]?.applyTextAppend(append)
            }
            for request in delta.requests {
                let isQuestion = request.kind == .question || requests[request.id]?.kind == .question
                if request.status == .open {
                    requests[request.id] = request
                    resolvedQuestions.removeAll { $0.id == request.id }
                } else {
                    requests[request.id] = nil
                    if request.resolution.hasReceipt { recordReceipt(request.resolution.receipt) }
                    if isQuestion { recordResolvedQuestion(request) }
                }
            }
            if outOfOrder { reorder() }
            if seq > 0 { cursor = seq }
        case nil:
            break
        }
    }

    /// Prepends an older page from `thread.page`.
    /// Returns the new prefix, or nil if the existing layout needs rebuilding.
    @discardableResult
    public mutating func prepend(_ page: VPThreadPageResponse) -> [VPItem]? {
        // A subscribed turn may have progressed while the page was in flight.
        for turn in page.turns where turns[turn.id] == nil { turns[turn.id] = turn }
        var added: [String] = []
        var eligibleCount = 0
        let first = order.first.flatMap { items[$0]?.ordinal } ?? UInt64.max
        var prior: UInt64?
        var outOfOrder = false
        for item in page.items where !isSettledNativeReasoning(item) {
            eligibleCount += 1
            guard items[item.id] == nil else { continue }
            if item.ordinal >= first || prior.map({ item.ordinal <= $0 }) == true { outOfOrder = true }
            prior = item.ordinal
            let latest = subagents[item.id] ?? item
            items[item.id] = latest
            if latest.toolCall.hasSubagent { subagents[item.id] = latest }
            added.append(item.id)
        }
        hasMoreBefore = page.hasMoreBefore_p
        if outOfOrder {
            reorder()
            return nil
        }
        order.insert(contentsOf: added, at: 0)
        guard added.count == eligibleCount else { return nil }
        return added.compactMap { items[$0] }
    }

    private mutating func recordReceipt(_ receipt: VPDecisionReceipt) {
        guard !receipt.requestID.isEmpty, receipt.delivery != .unspecified else { return }
        recentDecisions.removeAll { $0.requestID == receipt.requestID }
        recentDecisions.append(receipt)
        recentDecisions.sort { ($0.resolvedAtMs, $0.requestID) > ($1.resolvedAtMs, $1.requestID) }
        if recentDecisions.count > 20 { recentDecisions.removeLast() }
    }

    private mutating func recordResolvedQuestion(_ request: VPRuntimeRequest) {
        resolvedQuestions.removeAll { $0.id == request.id }
        resolvedQuestions.append(request)
        resolvedQuestions.sort { ($0.createdAtMs, $0.id) < ($1.createdAtMs, $1.id) }
        if resolvedQuestions.count > 20 {
            resolvedQuestions.removeFirst(resolvedQuestions.count - 20)
        }
    }

    private mutating func reorder() {
        order = items.values.sorted { $0.ordinal < $1.ordinal }.map(\.id)
    }

    public var timeline: [VPItem] { order.compactMap { items[$0] } }

    /// Keep the inspector independent of the timeline's paging boundary.
    public var nativeSubagents: [VPItem] {
        subagents.values.sorted {
            if ($0.status == .inProgress) != ($1.status == .inProgress) { return $0.status == .inProgress }
            return $0.ordinal > $1.ordinal
        }
    }

    public var openRequests: [VPRuntimeRequest] {
        requests.values.filter { $0.status == .open }.sorted { $0.createdAtMs < $1.createdAtMs }
    }

    public var activeTurn: VPTurn? {
        turns.values.lazy.filter { Self.isActiveTurnStatus($0.status) }.max { $0.ordinal < $1.ordinal }
    }

    public var hasQueuedTurns: Bool {
        turns.values.contains { $0.status == .queued }
    }

    public var queuedTurns: [QueuedTurnEntry] {
        let queued = turns.values
            .filter { $0.status == .queued }
            .sorted { ($0.ordinal, $0.queuedAtMs, $0.id) < ($1.ordinal, $1.queuedAtMs, $1.id) }
        guard !queued.isEmpty else { return [] }
        var userByTurn: [String: VPItem] = [:]
        for item in items.values where item.kind == .userMessage && item.status != .interrupted {
            if let existing = userByTurn[item.turnID] {
                if item.ordinal < existing.ordinal { userByTurn[item.turnID] = item }
            } else {
                userByTurn[item.turnID] = item
            }
        }
        return queued.map { QueuedTurnEntry(turn: $0, item: userByTurn[$0.id]) }
    }

    public mutating func setFullText(_ text: String, for itemID: String) {
        guard var item = items[itemID] else { return }
        item.text = text
        item.textTruncated = false
        items[itemID] = item
    }
}

/// The inspector fetches a tail window on demand. A refresh may replace the
/// last streaming step, but must not discard earlier pages the reader opened.
public struct SubagentHistory: Sendable {
    public private(set) var task = ""
    public private(set) var result = ""
    public private(set) var steps: [VPSubagentStep] = []
    public private(set) var hasEarlier = false
    public private(set) var loaded = false

    public init() {}

    public mutating func apply(_ page: VPItemBodyResponse, before: UInt64 = 0) {
        if before != 0 {
            guard steps.first?.ordinal == before else { return }
            steps.insert(contentsOf: page.steps, at: 0)
            hasEarlier = page.moreSteps
            return
        }
        loaded = true
        task = page.task
        result = page.text
        if let first = page.steps.first?.ordinal, let last = steps.last?.ordinal,
           let oldest = steps.first?.ordinal, oldest < first, first <= last + 1 {
            // Windows overlap or touch. Usually only the last step changed.
            while let end = steps.last, end.ordinal >= first { steps.removeLast() }
            steps.append(contentsOf: page.steps)
        } else {
            // After a gap, offer the intervening pages via "load earlier".
            steps = page.steps
            hasEarlier = page.moreSteps
        }
    }
}
