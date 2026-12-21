import Foundation
import VeilProtocol

/// Why a worktree or source task cannot join the merge queue right now.
public enum WorktreeEnqueueBlocker: Equatable, Sendable {
    case noVerify
    case baselineNotReady
    case missingWorktree
    case unavailable
    case delegatedSubtask
    case alreadyIntegrated
    case existingPR
    case busy
    case dirty
    case noCommits
}

/// Source task or thread passed when opening the merge queue from a task surface.
public struct WorktreeMergeQueueFocus: Equatable, Sendable {
    public let threadID: String
    public let taskID: String
    public let title: String

    public init(threadID: String, taskID: String = "", title: String = "") {
        self.threadID = threadID
        self.taskID = taskID
        self.title = title
    }
}

public struct WorktreeMergeFailure: Codable, Equatable, Sendable {
    public var step: String
    public var conflicts: [String]
    public var terminalID: String
    public var pullRequestURL: String
    public var recoveryRef: String
    public var exitCode: Int32?

    public init(step: String, conflicts: [String] = [], terminalID: String = "",
                pullRequestURL: String = "", recoveryRef: String = "", exitCode: Int32? = nil) {
        self.step = step
        self.conflicts = conflicts
        self.terminalID = terminalID
        self.pullRequestURL = pullRequestURL
        self.recoveryRef = recoveryRef
        self.exitCode = exitCode
    }
}

public enum WorktreeMergeEntryStatus: Codable, Equatable, Sendable {
    case queued
    case failed(WorktreeMergeFailure)
    case unknown(WorktreeMergeFailure)

    public var failure: WorktreeMergeFailure? {
        switch self {
        case .queued: return nil
        case let .failed(failure), let .unknown(failure): return failure
        }
    }

    /// A lost response or a remote operation can have side effects even when
    /// there is no success receipt. A normal queue confirmation is insufficient.
    public var requiresReview: Bool {
        switch self {
        case .unknown: true
        case let .failed(result): ["push", "pr", "merge"].contains(result.step)
        case .queued: false
        }
    }

    public var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

public struct WorktreeMergeQueueEntry: Codable, Equatable, Identifiable, Sendable {
    public var threadID: String
    public var taskID: String
    public var title: String
    public var branch: String
    public var head: String
    public var status: WorktreeMergeEntryStatus

    public var id: String { threadID }

    public init(threadID: String, taskID: String = "", title: String = "",
                branch: String = "", head: String = "", status: WorktreeMergeEntryStatus = .queued) {
        self.threadID = threadID
        self.taskID = taskID
        self.title = title
        self.branch = branch
        self.head = head
        self.status = status
    }
}

public struct WorktreeMergeCompletedEntry: Codable, Equatable, Identifiable, Sendable {
    public var threadID: String
    public var taskID: String
    public var title: String
    public var branch: String
    public var head: String
    public var pullRequestURL: String
    public var recoveryRef: String

    public var id: String { threadID }

    public init(threadID: String, taskID: String = "", title: String = "",
                branch: String = "", head: String = "", pullRequestURL: String = "", recoveryRef: String = "") {
        self.threadID = threadID
        self.taskID = taskID
        self.title = title
        self.branch = branch
        self.head = head
        self.pullRequestURL = pullRequestURL
        self.recoveryRef = recoveryRef
    }
}

/// Device-local merge queue snapshot for one project. Successful items move to
/// `completed` and are never re-sent; failed and unexecuted items keep their order in `entries`.
public struct WorktreeMergeQueueState: Codable, Equatable, Sendable {
    public var projectID: String
    public var baseline: String
    public var baselineHead: String
    public var verifyDigest: String
    public var publish: Bool
    public var entries: [WorktreeMergeQueueEntry]
    public var completed: [WorktreeMergeCompletedEntry]
    /// Thread IDs sent in the most recent RPC. If non-empty on load, the app
    /// stopped or disconnected mid-run and must not blindly retry those items.
    public var inFlight: [String]
    public var lastErrorCode: String

    public var canSubmit: Bool {
        guard inFlight.isEmpty, (1...WorktreeMergeQueuePlan.limit).contains(entries.count),
              !entries.contains(where: { $0.status.requiresReview }) else { return false }
        let ids = Set(entries.map(\.threadID))
        return ids.count == entries.count && !completed.contains { ids.contains($0.threadID) }
    }

    /// A failed PR creation follows an already successful push. The queue
    /// cannot resume at the PR step, so it must never replay that operation.
    public mutating func confirmNotExecuted(_ id: String) {
        guard let index = entries.firstIndex(where: { $0.threadID == id }),
              entries[index].status.requiresReview,
              entries[index].status.failure?.step != "pr" else { return }
        entries[index].status = .queued
        if !entries.contains(where: { $0.status.requiresReview }) { lastErrorCode = "" }
    }

    /// The user has checked the remote and finished the PR outside Veil.
    /// Remember that decision so reopening the source thread won't reselect it.
    public mutating func confirmPRHandled(_ id: String) {
        guard let index = entries.firstIndex(where: { $0.threadID == id }),
              let receipt = entries[index].status.failure, receipt.step == "pr" else { return }
        let entry = entries.remove(at: index)
        completed.append(WorktreeMergeCompletedEntry(
            threadID: id, taskID: entry.taskID, title: entry.title,
            branch: entry.branch, head: entry.head,
            pullRequestURL: receipt.pullRequestURL, recoveryRef: receipt.recoveryRef
        ))
        if !entries.contains(where: { $0.status.requiresReview }) { lastErrorCode = "" }
    }

    public init(projectID: String, baseline: String = "", baselineHead: String = "",
                verifyDigest: String = "", publish: Bool = false,
                entries: [WorktreeMergeQueueEntry] = [],
                completed: [WorktreeMergeCompletedEntry] = [],
                inFlight: [String] = [], lastErrorCode: String = "") {
        self.projectID = projectID
        self.baseline = baseline
        self.baselineHead = baselineHead
        self.verifyDigest = verifyDigest
        self.publish = publish
        self.entries = entries
        self.completed = completed
        self.inFlight = inFlight
        self.lastErrorCode = lastErrorCode
    }
}

public enum WorktreeMergeQueueStorage {
    public static let keyPrefix = "worktree.mergeQueue.v1."

    public static func load(projectID: String, from defaults: UserDefaults = .standard) -> WorktreeMergeQueueState {
        guard let data = defaults.data(forKey: keyPrefix + projectID),
              let state = try? JSONDecoder().decode(WorktreeMergeQueueState.self, from: data),
              state.projectID == projectID else {
            return WorktreeMergeQueueState(projectID: projectID)
        }
        return state
    }

    public static func save(_ state: WorktreeMergeQueueState, to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: keyPrefix + state.projectID)
    }

    public static func clear(projectID: String, from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: keyPrefix + projectID)
    }
}

public enum WorktreeMergeQueuePlan {
    public static let limit = 32
    private static let activeStatuses: Set<VPThreadStatus> = [
        .queued, .preparing, .starting, .running,
        .waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback
    ]

    public struct Context: Sendable {
        public let hasVerify: Bool
        public let verifyDigest: String
        public let listingLoaded: Bool
        public let baseline: String
        public let baselineHead: String
        public let projectUnavailable: Bool
        public let threads: [String: VPThreadSummary]
        public let tasks: [String: VPTaskSummary]

        public init(hasVerify: Bool, verifyDigest: String, listingLoaded: Bool,
                    baseline: String, baselineHead: String, projectUnavailable: Bool,
                    threads: [String: VPThreadSummary], tasks: [String: VPTaskSummary]) {
            self.hasVerify = hasVerify
            self.verifyDigest = verifyDigest
            self.listingLoaded = listingLoaded
            self.baseline = baseline
            self.baselineHead = baselineHead
            self.projectUnavailable = projectUnavailable
            self.threads = threads
            self.tasks = tasks
        }
    }

    public enum Notice: Equatable, Sendable {
        case verifyMissing
        case verifyChanged
        case baselineChanged
        case headUpdated(String)
        case unknownOutcome(String)
    }

    public struct Reconciled: Equatable, Sendable {
        public var state: WorktreeMergeQueueState
        public var blockers: [String: WorktreeEnqueueBlocker]
        public var notices: [Notice]

        public var listingLoaded = true

        public var readyToRun: Bool {
            listingLoaded && state.canSubmit && blockers.isEmpty
        }
    }

    public static func blocker(for tree: VPWorktreeInfo?, context: Context) -> WorktreeEnqueueBlocker? {
        if context.projectUnavailable { return .unavailable }
        guard let tree else { return context.listingLoaded ? .missingWorktree : nil }
        if tree.isMain || tree.threadID.isEmpty { return .unavailable }
        let thread = context.threads[tree.threadID]
        if let thread, thread.workspaceMode != .worktree || !thread.roleID.isEmpty {
            return .delegatedSubtask
        }
        if let thread, Self.activeStatuses.contains(thread.status) || thread.statusError.code == VPErrorCode.threadBusy {
            return .busy
        }
        if tree.dirty { return .dirty }
        if tree.mergedAndClean { return .alreadyIntegrated }
        if context.tasks.values.contains(where: { $0.threadID == tree.threadID && $0.integration == .prOpened }) {
            return .existingPR
        }
        if !context.hasVerify || context.verifyDigest.isEmpty { return .noVerify }
        if context.baseline.isEmpty || context.baselineHead.isEmpty { return .baselineNotReady }
        if !tree.canIntegrate || tree.head.isEmpty { return .noCommits }
        return nil
    }

    public static func entry(for tree: VPWorktreeInfo, context: Context) -> WorktreeMergeQueueEntry {
        let task = context.tasks.values.first { $0.threadID == tree.threadID && !$0.title.isEmpty }
        let title = task?.title ?? context.threads[tree.threadID]?.title ?? tree.branch
        return WorktreeMergeQueueEntry(
            threadID: tree.threadID,
            taskID: task?.id ?? "",
            title: title,
            branch: tree.branch,
            head: tree.head
        )
    }

    /// Reconciles persisted state with fresh Host data without clearing the queue.
    /// `advanceOwnBaseline` is set after a completed run in the same session, where
    /// a fast-forward of the unchanged baseline branch is our own merge rather than external drift.
    public static func reconcile(
        _ input: WorktreeMergeQueueState,
        members: [VPWorktreeInfo],
        context: Context,
        advanceOwnBaseline: Bool = false
    ) -> Reconciled {
        var state = input
        var notices: [Notice] = []
        var blockers: [String: WorktreeEnqueueBlocker] = [:]
        guard context.listingLoaded else {
            return Reconciled(state: state, blockers: blockers, notices: notices, listingLoaded: false)
        }
        let byID = Dictionary(uniqueKeysWithValues: members.map { ($0.threadID, $0) })

        if !state.inFlight.isEmpty {
            for index in state.entries.indices where state.inFlight.contains(state.entries[index].threadID) {
                entryUnknown(&state.entries[index])
            }
            state.inFlight = []
        }

        for index in state.entries.indices {
            let id = state.entries[index].threadID
            let previous = state.entries[index]
            if previous.status.isUnknown { notices.append(.unknownOutcome(id)) }
            let task = context.tasks.values.first { $0.threadID == id && !$0.title.isEmpty }
            if let task { state.entries[index].taskID = task.id }
            if let title = task?.title ?? context.threads[id]?.title, !title.isEmpty {
                state.entries[index].title = title
            }
            guard let tree = byID[id] else {
                blockers[id] = .missingWorktree
                continue
            }
            // Detached HEAD during a conflict can temporarily hide the branch.
            if !tree.branch.isEmpty { state.entries[index].branch = tree.branch }
            if !previous.head.isEmpty, !tree.head.isEmpty, previous.head != tree.head {
                notices.append(.headUpdated(id))
            }
            if let reason = blocker(for: tree, context: context) {
                blockers[id] = reason
            }
        }

        if !context.hasVerify {
            if !state.verifyDigest.isEmpty { notices.append(.verifyMissing) }
        } else if !state.verifyDigest.isEmpty, state.verifyDigest != context.verifyDigest {
            notices.append(.verifyChanged)
        }

        if !state.baseline.isEmpty, state.baseline != context.baseline {
            notices.append(.baselineChanged)
        } else if !state.baselineHead.isEmpty, state.baselineHead != context.baselineHead {
            if advanceOwnBaseline, !state.completed.isEmpty {
                state.baselineHead = context.baselineHead
            } else {
                notices.append(.baselineChanged)
            }
        }
        if state.baseline.isEmpty { state.baseline = context.baseline }
        if state.baselineHead.isEmpty || advanceOwnBaseline { state.baselineHead = context.baselineHead }
        if state.verifyDigest.isEmpty { state.verifyDigest = context.verifyDigest }

        return Reconciled(state: state, blockers: blockers, notices: notices)
    }

    /// Stamps current Host inputs and marks the remaining entries in-flight before the RPC starts.
    public static func prepareRun(
        _ input: WorktreeMergeQueueState,
        members: [VPWorktreeInfo],
        context: Context,
        publish: Bool
    ) -> WorktreeMergeQueueState? {
        guard input.canSubmit else { return nil }
        let checked = reconcile(input, members: members, context: context)
        guard checked.readyToRun else { return nil }
        var state = checked.state
        let byID = Dictionary(uniqueKeysWithValues: members.map { ($0.threadID, $0) })
        state.baseline = context.baseline
        state.baselineHead = context.baselineHead
        state.verifyDigest = context.verifyDigest
        state.publish = publish
        state.lastErrorCode = ""
        for index in state.entries.indices {
            let id = state.entries[index].threadID
            guard let tree = byID[id] else { continue }
            state.entries[index].head = tree.head
            state.entries[index].branch = tree.branch
        }
        state.inFlight = state.entries.map(\.threadID)
        return state
    }

    /// Applies Host integration results: completed entries are removed from the
    /// active queue, the first failure stops the batch, and unexecuted entries stay in order.
    public static func apply(
        response: VPWorkspaceIntegrateResponse,
        to input: WorktreeMergeQueueState
    ) -> WorktreeMergeQueueState {
        var state = input
        // The Host returns an ordered prefix ending at the first failure. A
        // missing receipt without a preceding stop is an unknown outcome.
        var remaining: [WorktreeMergeQueueEntry] = []
        var completed = state.completed
        var stopped = false
        for (index, original) in input.entries.enumerated() {
            var entry = original
            if stopped {
                remaining.append(entry)
                continue
            }
            guard response.results.indices.contains(index),
                  response.results[index].threadID == entry.threadID,
                  !response.results[index].step.isEmpty else {
                entryUnknown(&entry)
                remaining.append(entry)
                continue
            }
            let result = response.results[index]
            if result.step == "done" {
                completed.append(WorktreeMergeCompletedEntry(
                    threadID: entry.threadID,
                    taskID: entry.taskID,
                    title: entry.title,
                    branch: entry.branch,
                    head: entry.head,
                    pullRequestURL: result.pullRequestURL,
                    recoveryRef: result.recoveryRef
                ))
            } else {
                stopped = true
                entry.status = .failed(WorktreeMergeFailure(
                    step: result.step,
                    conflicts: result.conflicts,
                    terminalID: result.terminalID,
                    pullRequestURL: result.pullRequestURL,
                    recoveryRef: result.recoveryRef,
                    exitCode: result.hasExitCode ? result.exitCode : nil
                ))
                remaining.append(entry)
            }
        }
        state.entries = remaining
        state.completed = completed
        state.inFlight = []
        state.lastErrorCode = ""
        return state
    }

    /// Records an RPC failure or disconnect: items whose outcome is not confirmed become `.unknown`.
    public static func failRun(
        _ input: WorktreeMergeQueueState,
        errorCode: String
    ) -> WorktreeMergeQueueState {
        var state = input
        for index in state.entries.indices where state.inFlight.contains(state.entries[index].threadID) {
            entryUnknown(&state.entries[index])
        }
        state.inFlight = []
        state.lastErrorCode = errorCode
        return state
    }

    private static func entryUnknown(_ entry: inout WorktreeMergeQueueEntry) {
        entry.status = .unknown(entry.status.failure ?? WorktreeMergeFailure(step: "unknown"))
    }
}
