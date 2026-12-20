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

        public var readyToRun: Bool {
            !state.entries.isEmpty && blockers.isEmpty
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
        if !tree.canIntegrate || tree.head.isEmpty { return .noCommits }
        if !context.hasVerify { return .noVerify }
        if context.baseline.isEmpty || context.baselineHead.isEmpty { return .baselineNotReady }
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
            return Reconciled(state: state, blockers: blockers, notices: notices)
        }
        let byID = Dictionary(uniqueKeysWithValues: members.map { ($0.threadID, $0) })

        if !state.inFlight.isEmpty {
            for index in state.entries.indices where state.inFlight.contains(state.entries[index].threadID) {
                entryUnknown(&state.entries[index], terminalID: "")
                notices.append(.unknownOutcome(state.entries[index].threadID))
            }
            state.inFlight = []
        }

        for index in state.entries.indices {
            let id = state.entries[index].threadID
            let previous = state.entries[index]
            let task = context.tasks.values.first { $0.threadID == id && !$0.title.isEmpty }
            if let task { state.entries[index].taskID = task.id }
            if let title = task?.title ?? context.threads[id]?.title, !title.isEmpty {
                state.entries[index].title = title
            }
            guard let tree = byID[id] else {
                blockers[id] = .missingWorktree
                continue
            }
            if state.entries[index].branch.isEmpty { state.entries[index].branch = tree.branch }
            if state.entries[index].branch != tree.branch {
                state.entries[index].branch = tree.branch
            }
            if !previous.head.isEmpty, previous.head != tree.head {
                notices.append(.headUpdated(id))
            }
            if let reason = blocker(for: tree, context: context) {
                blockers[id] = reason
            }
        }

        if !context.hasVerify {
            if !state.verifyDigest.isEmpty { notices.append(.verifyMissing) }
            state.verifyDigest = ""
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
    ) -> WorktreeMergeQueueState {
        var state = input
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
        let results = Dictionary(uniqueKeysWithValues: response.results.map { ($0.threadID, $0) })
        var remaining: [WorktreeMergeQueueEntry] = []
        var completed = state.completed
        for var entry in state.entries {
            guard let result = results[entry.threadID] else {
                remaining.append(entry)
                continue
            }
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
            state.entries[index].status = .unknown(WorktreeMergeFailure(step: "unknown"))
        }
        state.inFlight = []
        state.lastErrorCode = errorCode
        return state
    }

    private static func entryUnknown(_ entry: inout WorktreeMergeQueueEntry, terminalID: String) {
        let previous = entry.status.failure
        entry.status = .unknown(WorktreeMergeFailure(
            step: previous?.step.isEmpty == false ? previous!.step : "unknown",
            conflicts: previous?.conflicts ?? [],
            terminalID: previous?.terminalID.isEmpty == false ? previous!.terminalID : terminalID,
            pullRequestURL: previous?.pullRequestURL ?? "",
            recoveryRef: previous?.recoveryRef ?? "",
            exitCode: previous?.exitCode
        ))
    }
}
