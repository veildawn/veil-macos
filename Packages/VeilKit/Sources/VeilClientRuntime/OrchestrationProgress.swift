import Foundation
import Observation
import VeilProtocol

public extension VPThreadSummary {
    var supportsProgressPanel: Bool {
        workMode == .orchestrated && parentThreadID.isEmpty && pipelineTemplate.isEmpty && chatKind == .unspecified
    }

    var waitingForDelegations: Bool {
        supportsProgressPanel && pendingDelegations > 0 && (status == .idle || status == .queued)
    }

    func isDeliveryNotice(_ item: VPItem?) -> Bool {
        supportsProgressPanel && item?.kind == .notice && item?.notice.code == "role.returned"
    }
}

public enum DelegatedWorkStatus: CaseIterable, Hashable, Sendable {
    case attention, running, waiting, completed, cancelled

    public init(_ node: VPOrchestrationNode) {
        // Reopening a delivered thread must not turn it into running work for its parent.
        switch node.outcome {
        case "completed": self = .completed
        case "cancelled", "interrupted": self = .cancelled
        case "failed", "unavailable", "limited": self = .attention
        default:
            if node.waitingReason == "dependencyFailed" || node.thread.pendingRequests > 0 {
                self = .attention
            } else {
                switch node.thread.status {
                case .running, .starting: self = .running
                case .failed, .limited, .cannotRun, .waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback:
                    self = .attention
                case .interrupted: self = .cancelled
                default: self = .waiting
                }
            }
        }
    }
}

/// Build a lookup once per snapshot. Filters retain the host's parent-before-child order.
public struct OrchestrationTasks: Sendable {
    public let nodes: [VPOrchestrationNode]
    private var byID: [String: Int] = [:]
    public private(set) var counts: [DelegatedWorkStatus: Int] = [:]
    public private(set) var pendingIDs: [String] = []

    public init(_ nodes: [VPOrchestrationNode] = []) {
        self.nodes = nodes
        for (index, node) in nodes.enumerated() {
            byID[node.thread.id] = index
            counts[.init(node), default: 0] += 1
            if node.outcome.isEmpty { pendingIDs.append(node.thread.id) }
        }
    }

    public subscript(_ id: String) -> VPOrchestrationNode? {
        byID[id].map { nodes[$0] }
    }

    /// Observe only changes the shell has seen ahead of the last host snapshot.
    /// Adding a pending child to the snapshot should not itself cause a second RPC.
    public func newerPendingUpdates(_ timestamp: (String) -> Int64?) -> [String: Int64] {
        var updates: [String: Int64] = [:]
        for id in pendingIDs {
            if let received = timestamp(id), let child = self[id], received > child.thread.updatedAtMs {
                updates[id] = received
            }
        }
        return updates
    }

    public func matching(_ query: String, status: DelegatedWorkStatus?,
                         roleName: (String) -> String = { $0 }) -> [VPOrchestrationNode] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard status != nil || !needle.isEmpty else { return nodes }
        return nodes.filter { node in
            if let status, DelegatedWorkStatus(node) != status { return false }
            if needle.isEmpty { return true }
            let thread = node.thread
            return [thread.title, thread.roleID, roleName(thread.roleID), thread.selection.model, thread.branch, node.checkpoint,
                    node.sourceTurnID, node.turnID, thread.id].contains { $0.localizedStandardContains(needle) }
                || node.dependsOn.contains { self[$0]?.thread.title.localizedStandardContains(needle) == true }
        }
    }
}

public extension ThreadDraftModel {
    /// The inspector never sends a message or overwrites a pending, routed or saved draft.
    @discardableResult
    func prepareFollowUp(_ message: String) -> Bool {
        guard isEmpty, !message.isEmpty else { return false }
        text = message
        return true
    }
}

public struct DecisionHistory: Sendable {
    public private(set) var events: [VPThreadDecisionEvent] = []
    public private(set) var next: VPThreadDecisionCursor?
    private var manuallyLoaded = 0

    public init() {}

    public mutating func update(_ page: VPThreadProgress) {
        // Preserve previously requested pages only if the two ranges still overlap.
        // A gap (many new arrivals or a rollback) requires a fresh cursor.
        if page.hasNextHistory, let last = page.history.last, let overlap = events.firstIndex(of: last) {
            if events.starts(with: page.history) { return }
            events.replaceSubrange(...overlap, with: page.history)
            // Keep one page of overlap for live updates. Only an explicit request
            // for older records grows the window during long-running sessions.
            let limit = page.history.count * 2 + manuallyLoaded
            if events.count > limit {
                events.removeLast(events.count - limit)
                let boundary = events[limit - 1]
                next = .with { $0.ordinal = boundary.ordinal; $0.index = boundary.index }
            }
        } else {
            manuallyLoaded = 0
            events = page.history
            next = page.hasNextHistory ? page.nextHistory : nil
        }
    }

    public mutating func append(_ page: VPThreadProgress, before cursor: VPThreadDecisionCursor) {
        guard next == cursor else { return }
        manuallyLoaded += page.history.count
        events.append(contentsOf: page.history)
        next = page.hasNextHistory ? page.nextHistory : nil
    }
}

/// One reader per visible pane. A stream of changes cannot keep postponing the
/// first update, and a slow host never has two progress reads in flight.
@MainActor @Observable
public final class ThreadProgressMonitor {
    public private(set) var snapshot: VPThreadProgress?
    public private(set) var tasks = OrchestrationTasks()
    public private(set) var allTasks: OrchestrationTasks?
    public private(set) var history = DecisionHistory()
    public private(set) var receivedAt = Date()
    public private(set) var failure: Error?
    public private(set) var loadingHistory = false
    public private(set) var loadingMore = false
    @ObservationIgnored private var continuation: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var needsRefresh = false
    @ObservationIgnored private var wantsHistory = false
    @ObservationIgnored private var wantsEarlierTasks = false
    @ObservationIgnored private var wantsMore = false

    public init() {}

    public func refresh() {
        needsRefresh = true
        continuation?.yield()
    }

    public func showHistory(_ visible: Bool) {
        guard wantsHistory != visible else { return }
        wantsHistory = visible
        loadingHistory = visible && history.events.isEmpty && continuation != nil
        if visible { refresh() }
    }

    public func showEarlierTasks(_ visible: Bool) {
        guard wantsEarlierTasks != visible else { return }
        wantsEarlierTasks = visible
        // Drop the large response when leaving the tab. The rest of the panel
        // always uses the current goal's index, even while a read is pending.
        if visible { refresh() }
        else { allTasks = nil }
    }

    public func loadMore() {
        guard wantsHistory, continuation != nil, history.next != nil, !loadingMore else { return }
        loadingMore = true
        wantsMore = true
        continuation?.yield()
    }

    public func observe(threadID: String, interval: Duration = .milliseconds(400),
                        fetch: @MainActor (VPThreadProgressRequest) async throws -> VPThreadProgress) async {
        generation &+= 1
        let current = generation
        continuation?.finish()
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation = signal
        loadingHistory = wantsHistory && history.events.isEmpty
        loadingMore = false
        wantsMore = false
        defer {
            signal.finish()
            if generation == current {
                continuation = nil
                loadingMore = false
                loadingHistory = false
                wantsMore = false
            }
        }
        refresh()
        for await _ in changes {
            guard !Task.isCancelled, current == generation else { return }
            let cursor = wantsMore ? history.next : nil
            let includeHistory = wantsHistory || cursor != nil
            let includeEarlier = wantsEarlierTasks && cursor == nil
            wantsMore = false
            if cursor == nil { needsRefresh = false }
            do {
                let value = try await fetch(.with {
                    $0.threadID = threadID
                    $0.historyLimit = includeHistory ? 60 : 0
                    $0.currentGoalOnly = !includeEarlier
                    if let cursor { $0.before = cursor }
                })
                guard !Task.isCancelled, current == generation else { return }
                if let cursor {
                    history.append(value, before: cursor)
                } else {
                    receivedAt = Date()
                    let current = includeEarlier && value.earlierTasks ? value.nodes.filter { !$0.earlierGoal } : value.nodes
                    if tasks.nodes != current { tasks = OrchestrationTasks(current) }
                    if includeEarlier && wantsEarlierTasks && value.earlierTasks {
                        if allTasks?.nodes != value.nodes { allTasks = OrchestrationTasks(value.nodes) }
                    } else {
                        allTasks = nil
                    }
                    // A page of older tasks must not be retained in the summary
                    // after the user closes that tab. No compensating RPC needed.
                    var summary = value
                    if includeEarlier && value.earlierTasks {
                        summary.nodes = current
                        summary.children = current.lazy.filter { $0.depth == 1 }.map(\.thread)
                    }
                    snapshot = summary
                    if includeHistory { history.update(value) }
                }
                failure = nil
            } catch {
                guard !Task.isCancelled, current == generation else { return }
                failure = error
            }
            if includeHistory { loadingHistory = false }
            if cursor != nil { loadingMore = false }
            if needsRefresh || wantsMore { signal.yield() }
            if !wantsMore { try? await Task.sleep(for: interval) }
        }
    }
}
