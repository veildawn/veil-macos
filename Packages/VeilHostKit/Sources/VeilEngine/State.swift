import Foundation
import HashTreeCollections

public struct EngineConfig: Sendable, Equatable {
    /// Allowed values for both concurrency limits.
    public static let limitRange = 1...16

    public var worktreesRoot: String
    public var scratchRoot: String
    public var globalConcurrency: Int
    public var perProjectConcurrency: Int
    public var replyLanguage: ReplyLanguagePreference
    public var globalGuardrails: GuardrailPolicy?
    public var autoSwitchAccount = true
    public var summaryEffects = false

    public init(worktreesRoot: String, scratchRoot: String, globalConcurrency: Int = 8, perProjectConcurrency: Int = 4,
                replyLanguage: ReplyLanguagePreference = .system,
                globalGuardrails: GuardrailPolicy? = nil) {
        self.worktreesRoot = worktreesRoot
        self.scratchRoot = scratchRoot
        self.globalConcurrency = globalConcurrency
        self.perProjectConcurrency = perProjectConcurrency
        self.replyLanguage = replyLanguage
        self.globalGuardrails = globalGuardrails
    }
}

/// In-memory projections that `decide` reads. Threads, projects, instances and
/// sessions are fully resident; turns, items and requests keep a hot set (open
/// work plus each thread's latest turn). Cold records are loaded on demand
/// before `decide` runs.
///
/// `decide` returns a new state while the processor still holds the old one, so
/// the large maps are persistent hash trees: changing one record copies a few
/// tree nodes instead of the whole map (a `Dictionary` copied every resident
/// thread on every command, linear in history).
public struct EngineState: Sendable, Equatable {
    public var config: EngineConfig
    public var bootID: String
    public var projects: [ProjectID: ProjectRecord] = [:]
    public internal(set) var threads: TreeDictionary<ThreadID, ThreadRecord> = [:]
    /// Rebuilt on load. Only these threads participate in scheduling. Completed
    /// turns stay resident for history, but must not add work to every event.
    private(set) var queuedThreadIDs: TreeSet<ThreadID> = []
    private(set) var busyThreadIDs: TreeSet<ThreadID> = []
    private(set) var pendingWorkerIDs: TreeSet<ThreadID> = []
    private var pendingByParent: TreeDictionary<ThreadID, TreeSet<ThreadID>> = [:]
    private var children: TreeDictionary<ThreadID, TreeSet<ThreadID>> = [:]
    public var tasks: TreeDictionary<TaskID, TaskRecord> = [:]
    public var turns: TreeDictionary<TurnID, TurnRecord> = [:]
    public private(set) var items: TreeDictionary<ItemID, ItemRecord> = [:]
    public private(set) var requests: TreeDictionary<RequestID, RequestRecord> = [:]
    private var inProgressItemIDs: TreeSet<ItemID> = []
    private var openRequestIDs: TreeSet<RequestID> = []
    public private(set) var sessions: TreeDictionary<SessionID, SessionRecord> = [:]
    private var sessionIDs: TreeDictionary<ThreadID, TreeSet<SessionID>> = [:]
    /// Recent quota refusals by instance and model, scoped to this host process.
    var accountCooldowns: [InstanceID: [String: AccountCooldown]] = [:]
    /// Confirmed by the adapter in this host process. A parked session can
    /// still be live, and a persisted native id alone never proves liveness.
    package internal(set) var liveSessions: Set<SessionID> = []
    /// Only the process doing the removal holds this reservation.
    var cleaningWorktrees = Set<ThreadID>()
    /// Last activity timestamp of live sessions in this host process, for idle reaping (§7.9).
    var sessionLastActivity: [SessionID: Date] = [:]
    public var instances: [InstanceID: InstanceRecord] = [:]
    /// Browser task spaces by thread, and open browser pages (design §4.5).
    public var browserSpaces: [ThreadID: BrowserSpaceRecord] = [:]
    public var browserPages: [SurfaceID: BrowserPageRecord] = [:]
    /// Index of hot items by (turn, native id); maintained by `insert(item:)`.
    private(set) var nativeItems: TreeDictionary<String, ItemID> = [:]

    public init(config: EngineConfig, bootID: String) {
        self.config = config
        self.bootID = bootID
    }

    public func openRequests(presentedIn threadID: ThreadID) -> [RequestRecord] {
        openRequests.filter { $0.presentThreadID == threadID }.sorted { $0.id < $1.id }
    }

    /// Cold eviction only removes settled rows, so these sets remain valid.
    var openRequests: [RequestRecord] { openRequestIDs.compactMap { requests[$0] } }
    var inProgressItems: [ItemRecord] { inProgressItemIDs.compactMap { items[$0] } }

    private static func update<ID: Hashable>(_ set: inout TreeSet<ID>, _ id: ID, was: Bool, is present: Bool) {
        guard was != present else { return }
        if present { set.insert(id) } else { set.remove(id) }
    }

    private static func move<ID: Hashable>(_ id: ID, in index: inout TreeDictionary<ThreadID, TreeSet<ID>>,
                                          from old: ThreadID?, to new: ThreadID?) {
        guard old != new else { return }
        if let old {
            index[old]?.remove(id)
            if index[old]?.isEmpty == true { index[old] = nil }
        }
        if let new { index[new, default: []].insert(id) }
    }

    mutating func put(session: SessionRecord) {
        let previous = sessions.updateValue(session, forKey: session.id)
        Self.move(session.id, in: &sessionIDs, from: previous?.threadID, to: session.threadID)
    }

    func sessions(for thread: ThreadID) -> [SessionRecord] {
        sessionIDs[thread]?.compactMap { sessions[$0] } ?? []
    }

    mutating func put(thread: ThreadRecord) {
        let id = thread.id
        let previous = threads.updateValue(thread, forKey: id)
        Self.move(id, in: &children, from: previous?.parentThreadID, to: thread.parentThreadID)
        Self.update(&queuedThreadIDs, id, was: previous?.queuedTurnIDs.isEmpty == false, is: !thread.queuedTurnIDs.isEmpty)
        Self.update(&busyThreadIDs, id, was: previous?.activeTurnID != nil || previous?.settlingTurnID != nil,
                    is: thread.activeTurnID != nil || thread.settlingTurnID != nil)
        Self.update(&pendingWorkerIDs, id, was: previous?.delegation?.returned == false, is: thread.delegation?.returned == false)
        Self.move(id, in: &pendingByParent,
                  from: previous?.delegation?.returned == false ? previous?.parentThreadID : nil,
                  to: thread.delegation?.returned == false ? thread.parentThreadID : nil)
    }

    package func childThreads(of id: ThreadID) -> [ThreadRecord] {
        children[id]?.compactMap { threads[$0] } ?? []
    }

    var activeTurns: [TurnRecord] {
        busyThreadIDs.compactMap { id in
            guard let turnID = threads[id]?.activeTurnID, let turn = turns[turnID], turn.status.isActive else { return nil }
            return turn
        }
    }

    package func pendingChildCount(of parent: ThreadID) -> Int {
        pendingByParent[parent]?.count ?? 0
    }

    func pendingChildren(of parent: ThreadID) -> TreeSet<ThreadID> {
        pendingByParent[parent] ?? []
    }

    func item(nativeID: String, turnID: TurnID) -> ItemRecord? {
        nativeItems[Self.nativeKey(turnID, nativeID)].flatMap { items[$0] }
    }

    mutating func put(item: ItemRecord) {
        let previous = items.updateValue(item, forKey: item.id)
        Self.update(&inProgressItemIDs, item.id, was: previous?.status == .inProgress, is: item.status == .inProgress)
        if let nativeID = item.nativeID, let turnID = item.turnID { nativeItems[Self.nativeKey(turnID, nativeID)] = item.id }
    }

    mutating func put(request: RequestRecord) {
        let previous = requests.updateValue(request, forKey: request.id)
        Self.update(&openRequestIDs, request.id, was: previous?.status == .open, is: request.status == .open)
    }

    private static func nativeKey(_ turnID: TurnID, _ nativeID: String) -> String { "\(turnID.rawValue)|\(nativeID)" }

    func request(nativeID: String, sessionID: SessionID) -> RequestRecord? {
        openRequests.first { $0.sessionID == sessionID && $0.nativeID == nativeID }
    }

    var activeTurnCount: Int { activeTurns.count }

    func activeTurnCount(projectID: ProjectID) -> Int {
        activeTurns.count { threads[$0.threadID]?.projectID == projectID }
    }

    /// A long stream of text or usage updates cannot retire history. Compare
    /// against the pre-commit state. Any other change conservatively schedules
    /// the normal sweep, independent of SQLite event and receipt pruning.
    func mayReleaseHistory(_ events: [EventPayload]) -> Bool {
        events.contains { event in
            switch event {
            case .text, .subagentContext: return false
            case let .item(item):
                // Finished tool calls still belong to the live turn. If the
                // turn also changes, its thread event below forces a sweep.
                return item.status != .inProgress &&
                    (item.turnID == nil || threads[item.threadID]?.activeTurnID != item.turnID)
            case let .request(request):
                return request.status != .open &&
                    (request.turnID == nil || threads[request.threadID]?.activeTurnID != request.turnID)
            case let .session(session): return session.status == .closed
            case let .turn(turn): return turn.status.isTerminal || turns[turn.id]?.sessionID != turn.sessionID
            case let .thread(row):
                guard let prior = threads[row.id] else { return true }
                return prior.lifecycle != row.lifecycle || prior.activeSessionID != row.activeSessionID ||
                    prior.activeTurnID != row.activeTurnID || prior.settlingTurnID != row.settlingTurnID ||
                    prior.lastTurnID != row.lastTurnID || prior.queuedTurnIDs != row.queuedTurnIDs
            default: return true
            }
        }
    }

    /// Drops finished work from the hot set. Active/later threads keep their latest turn.
    mutating func evictCold() {
        var keepTurns = Set<TurnID>(minimumCapacity: min(turns.count, threads.count))
        for thread in threads.values {
            let keepLast = (thread.lifecycle != .archived && thread.lifecycle != .done)
                || thread.activeTurnID != nil || thread.settlingTurnID != nil || !thread.queuedTurnIDs.isEmpty
            if let id = thread.activeTurnID { keepTurns.insert(id) }
            if let id = thread.settlingTurnID { keepTurns.insert(id) }
            if keepLast, let id = thread.lastTurnID { keepTurns.insert(id) }
            keepTurns.formUnion(thread.queuedTurnIDs)
        }
        turns = turns.filter { keepTurns.contains($0.key) || !$0.value.status.isTerminal }
        items = items.filter { item in item.value.status == .inProgress || item.value.turnID.map { keepTurns.contains($0) } ?? false }
        requests = requests.filter { $0.value.status == .open || $0.value.turnID.map { keepTurns.contains($0) } ?? false }
        nativeItems = nativeItems.filter { items[$0.value] != nil }
        let closed = sessions.values.filter { $0.status == .closed }
        if !closed.isEmpty {
            let referenced = Set(turns.values.compactMap(\.sessionID))
            for session in closed where threads[session.threadID]?.activeSessionID != session.id && !referenced.contains(session.id) {
                sessions[session.id] = nil
                Self.move(session.id, in: &sessionIDs, from: session.threadID, to: nil)
            }
        }
        browserPages = browserPages.filter { $0.value.status == .open }
        tasks = tasks.filter { $0.value.isActiveInShell }
    }
}

public struct AttentionCounts: Sendable, Equatable {
    /// The single "needs you" number for the menu bar, Dynamic Island and badges.
    public var needsYou: Int
    public var running: Int
}

extension EngineState {
    public var counts: AttentionCounts {
        var counts = AttentionCounts(needsYou: 0, running: 0)
        for thread in threads.values where thread.lifecycle == .active {
            if thread.status.needsYou, !thread.weakAttention { counts.needsYou += 1 }
            if thread.status.isRunning { counts.running += 1 }
        }
        return counts
    }
}
