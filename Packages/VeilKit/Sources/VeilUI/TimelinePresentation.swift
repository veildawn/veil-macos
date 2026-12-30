import Darwin
import Observation
import VeilClientRuntime
import VeilProtocol

/// What a team chat leaves out of its timeline (MA-50, MA-51): the rows a
/// member's catch-up leaves between messages, and everything from before
/// "start fresh". The history stays in the thread; only members start over.
public struct ChatTimelineRules: Sendable, Equatable {
    /// Items at or before this ordinal came before "start fresh".
    public var resetOrdinal: UInt64

    public init(resetOrdinal: UInt64 = 0) {
        self.resetOrdinal = resetOrdinal
    }

    static func hides(_ item: VPItem, resetOrdinal: UInt64) -> Bool {
        item.ordinal <= resetOrdinal || (item.kind == .agentSwitch && item.notice.code == "context.sync")
    }
}

private extension VPItem {
    // Older hosts emitted upstream retries as synthetic, serverless tool calls.
    var isLegacyRetry: Bool {
        kind == .toolCall && toolCall.server.isEmpty && toolCall.tool == "retry" && toolCall.argumentsSummary.isEmpty
    }
}

/// Keep the row list and its navigation indexes stable while text streams.
/// Independent history pages reuse the existing layout and streaming slots.
@MainActor @Observable
public final class TimelinePresentation {
    @MainActor @Observable
    public final class Row: Identifiable {
        public let id: String
        @ObservationIgnored public fileprivate(set) var turnID: String
        @ObservationIgnored public fileprivate(set) var isUserMessage: Bool
        @ObservationIgnored public fileprivate(set) var isActivity: Bool
        @ObservationIgnored public fileprivate(set) var messageOrdinal: UInt64?
        @ObservationIgnored public fileprivate(set) var tracksTurnActive: Bool
        @ObservationIgnored public fileprivate(set) var version: UInt64 = 1
        @ObservationIgnored public fileprivate(set) var unobservedValue: TimelineRow
        var isStreamingReply: Bool {
            guard case let .assistant(item) = unobservedValue else { return false }
            return item.status == .inProgress
        }
        public var value: TimelineRow {
            access(keyPath: \.value)
            return unobservedValue
        }
        private var canShowChatEvent: Bool

        /// Observe changes of kind when a row is reused, and changes of
        /// content only while the row can present a chat event.
        public var chatEventCandidate: TimelineRow? {
            canShowChatEvent ? value : nil
        }

        fileprivate init(_ value: TimelineRow) {
            self.id = value.id
            self.turnID = value.turnID
            self.isUserMessage = Self.isUser(value)
            self.isActivity = Self.isActivityRow(value)
            self.messageOrdinal = Self.ordinal(of: value)
            self.tracksTurnActive = Self.tracksActive(value)
            self.canShowChatEvent = Self.isChatEventRow(value)
            self.unobservedValue = value
        }

        fileprivate func update(_ next: TimelineRow) {
            turnID = next.turnID
            isUserMessage = Self.isUser(next)
            isActivity = Self.isActivityRow(next)
            messageOrdinal = Self.ordinal(of: next)
            tracksTurnActive = Self.tracksActive(next)
            if unobservedValue != next {
                let eligible = Self.isChatEventRow(next)
                if eligible != Self.isChatEventRow(unobservedValue) {
                    canShowChatEvent = eligible
                }
                publish(next)
            }
        }

        /// A validated batch can publish directly without comparing every item
        /// of the activity again or invalidating observers for intermediate states.
        fileprivate func publish(_ next: TimelineRow) {
            withMutation(keyPath: \.value) {
                version &+= 1
                unobservedValue = next
            }
        }

        private static func isUser(_ row: TimelineRow) -> Bool {
            if case .user = row { return true }
            return false
        }

        private static func isChatEventRow(_ row: TimelineRow) -> Bool {
            switch row {
            case .user, .notice: true
            default: false
            }
        }

        private static func isActivityRow(_ row: TimelineRow) -> Bool {
            if case .activity = row { return true }
            return false
        }

        private static func ordinal(of row: TimelineRow) -> UInt64? {
            switch row {
            case let .user(item), let .assistant(item): item.ordinal
            default: nil
            }
        }

        private static func tracksActive(_ row: TimelineRow) -> Bool {
            switch row {
            case .activity, .notice: true
            default: false
            }
        }
    }

    public let rows: [Row]
    public private(set) var userMessages: [VPItem]
    public private(set) var fileItems: [VPItem]
    public private(set) var settledWorkCount: Int
    public private(set) var sources: [VPItem]
    public private(set) var runningTurns: Set<String>
    public let streamingReplyTurns: Set<String>
    public let foldedActivityRows: [String: [Row]]
    public let turnFoldsByAnchor: [String: TurnFold]
    public let workingAnchorRowID: String?
    private let trailingActivityID: String?
    public private(set) var liveTrailingActivityRowID: String?
    private let activeRetry: VPItem?
    public var retryingTurnID: String? { activeRetry?.turnID }
    public let activeCompactionTurns: Set<String>
    public let latestPlan: VPItem?
    public let terminalAssistantItemIDs: Set<String>
    public let sessionBoundaryTurnOrdinals: Set<UInt32>
    public let sessionBoundaryTurnIDs: Set<String>
    /// Only orchestration views pay to index these. Search still sees every original row.
    @ObservationIgnored public private(set) lazy var deliveryGroups = DeliveryGroups(rows: chatRules == nil ? rows : [])

    public struct DeliveryGroups {
        public private(set) var batches: [String: [VPItem]] = [:]
        public private(set) var hidden: Set<String> = []

        @MainActor fileprivate init(rows: [Row]) {
            var head: VPItem?
            for row in rows {
                guard case let .notice(item) = row.unobservedValue, item.kind == .notice,
                      item.notice.code == "role.returned", item.status == .completed,
                      !item.turnID.isEmpty, item.notice.args["member"] == nil,
                      item.notice.args["thread"]?.isEmpty == false else {
                    head = nil
                    continue
                }
                if let first = head, first.turnID == item.turnID {
                    batches[first.id, default: [first]].append(item)
                    hidden.insert(item.id)
                } else {
                    // A single delivery also needs a link and its original outcome.
                    // Preserve the old notice for legacy deliveries without a status.
                    if item.notice.args["outcome"] != nil { batches[item.id] = [item] }
                    head = item
                }
            }
        }
    }

    private let hiddenLiveNoticeRowIDs: Set<String>
    private let foldTurnByHiddenRowID: [String: String]
    @ObservationIgnored private var runningCounts: [String: Int] = [:]
    @ObservationIgnored private var listIndices: [String: Int] = [:]
    @ObservationIgnored private var streams: [String: (row: Row, offset: Int?)] = [:]
    // The row order and folds are immutable for one presentation. Patches
    // update the same row objects, so neither cache retains copies of text.
    @ObservationIgnored private var lastStack: (expanded: Set<String>, omitted: Set<String>, rows: [Row])?

    struct HistoryLayout {
        var isolatedRows: Set<String> = []
        var usesPages = false
    }

    // Freeze the layout boundaries for this presentation. A token landing
    // in the last row must not move that row into a different stack.
    @ObservationIgnored lazy var historyLayout: HistoryLayout = {
        var candidates: [(id: String, weight: Int)] = []
        var usesPages = false
        let tailID = rows.last?.id
        for row in rows {
            var text: String
            switch row.unobservedValue {
            case .assistant(let item), .user(let item): text = item.text
            default: continue
            }
            let bytes = text.utf8.count
            guard bytes >= 128 else { continue }
            // A screenful of short lines (especially code) can shift a
            // lazy estimate enough to move a reader out of the history
            // prefetch range. Retain measured heights for these rows, but
            // reserve eager layout for much larger outliers.
            let breaks = bytes >= 8192 ? 0 : text.withUTF8(Self.boundedLineBreaks)
            if row.id != tailID, bytes >= 4096 || breaks >= 32 { usesPages = true }
            if bytes >= 8192 || breaks >= 64 {
                candidates.append((row.id, max(64, bytes / 128)))
            }
        }
        // Bound the number of always-mounted messages even when a history
        // contains many long replies of similar size.
        if candidates.count > 4 {
            let threshold = candidates.map(\.weight).sorted(by: >)[4] * 2
            candidates.removeAll { $0.weight < threshold }
        }
        var isolated = Set(candidates.map(\.id))
        // A reply that starts with a few tokens can grow to many screens.
        // Keep its height out of the estimates for earlier turns from the
        // first layout, without moving the row as each token arrives.
        if let tail = rows.last, tail.isStreamingReply {
            isolated.insert(tail.id)
        }
        return HistoryLayout(isolatedRows: isolated, usesPages: usesPages)
    }()

    private nonisolated static func boundedLineBreaks(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        guard let base = bytes.baseAddress else { return 0 }
        var cursor = UnsafeRawPointer(base)
        let end = cursor + bytes.count
        for count in 0..<64 {
            guard cursor < end, let newline = memchr(cursor, 10, end - cursor) else { return count }
            cursor = UnsafeRawPointer(newline) + 1
        }
        return 64
    }

    @ObservationIgnored private lazy var foldAnchorByTurn = Dictionary(
        turnFoldsByAnchor.values.map { ($0.turnID, $0.anchorRowID) }, uniquingKeysWith: { first, _ in first }
    )
    @ObservationIgnored private lazy var rowOffsets = Dictionary(
        rows.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first }
    )
    // Only unfinished steps, so streaming updates never scan the history.
    private var runningSteps: [String: (turn: String, ordinal: UInt64, kind: VPItemKind)] = [:]

    /// Provider retries can reuse an item earlier in the turn. Show one live
    /// status at the end even after new steps or a follow-up have arrived.
    public func connectionStatus(offline: Bool, awaitingUser: Bool) -> BottomLiveStatus? {
        if !awaitingUser, let activeRetry {
            return .retrying(activeRetry.error, offline: offline)
        }
        return offline ? .offline : nil
    }

    /// Inline progress can coexist with the persistent work footer.
    public func showsInlineProgress(in turnID: String) -> Bool {
        retryingTurnID == turnID || activeCompactionTurns.contains(turnID)
            || streamingReplyTurns.contains(turnID)
            || (chatRules == nil && (runningTurns.contains(turnID)
                || (turnID == layoutActiveTurnID && liveTrailingActivityRowID != nil)))
    }

    /// Commands can span multiple activity groups, even after a follow-up.
    /// Count them across the turn before falling back to the latest other step.
    func runningActivity(in turnID: String, workspaceRoot: String? = nil) -> BottomLiveStatus? {
        let steps = runningSteps.lazy.filter { $0.value.turn == turnID }
        let commands = steps.count { $0.value.kind == .command }
        if commands > 0 { return .runningCommands(commands) }
        guard let latest = steps.max(by: { $0.value.ordinal < $1.value.ordinal }),
              let slot = streams[latest.key], let offset = slot.offset,
              case let .activity(group) = slot.row.value else { return nil }
        let item = group.items[offset]
        if item.kind == .reasoning { return .thinking(item) }
        return .tool(ActivityGroupView.running(item, workspaceRoot: workspaceRoot))
    }

    private func indexRunningStep(_ item: VPItem) {
        if item.status == .inProgress {
            runningSteps[item.id] = (item.turnID, item.ordinal, item.kind)
        } else {
            runningSteps.removeValue(forKey: item.id)
        }
    }

    private let chatRules: ChatTimelineRules?

    // Retain the actual edge: plans are skipped, blank reasoning can be
    // suppressed and an agent switch can render before the first prompt.
    private let leadingItem: (id: String, joinsActivity: Bool)?
    private let layoutTurnIDs: Set<String>
    private let layoutActiveTurnID: String?
    private let containsPlan: Bool

    /// The caller supplies only newly inserted, strictly older items. A shared
    /// turn can change grouping, folds and terminal replies on both sides.
    public func prepending(_ older: [VPItem], turns: [String: VPTurn], activeTurnID: String?,
                           chat: ChatTimelineRules?) -> TimelinePresentation? {
        guard chat == chatRules, activeTurnID == layoutActiveTurnID else { return nil }
        let imported = older.first?.turnID.isEmpty == true
        // A queued prompt can be on an older page than the reply it follows.
        let firstTurn = imported ? nil : rows.first(where: { !$0.turnID.isEmpty }).flatMap { turns[$0.turnID]?.ordinal }
        for item in older {
            guard item.turnID.isEmpty == imported else { return nil }
            if imported {
                // Imported transcripts have no turn IDs. Only settled messages
                // and activities may use this path; preserve normal fallback
                // for chat resets, synthetic notices and hidden reasoning.
                guard chat == nil, activeTurnID != "", item.status == .completed, !item.toolCall.hasSubagent else { return nil }
                switch item.kind {
                case .userMessage, .assistantMessage, .command, .toolCall: break
                case .reasoning where item.hasActivityDetail: break
                default: return nil
                }
            } else if item.turnID == activeTurnID || layoutTurnIDs.contains(item.turnID)
                        || turns[item.turnID]?.status == .interrupted
                        || turns[item.turnID]?.status == .queued {
                return nil
            } else if let firstTurn, let turn = turns[item.turnID], turn.ordinal > firstTurn {
                return nil
            }
        }
        let prefix = TimelinePresentation(older, turns: turns, activeTurnID: activeTurnID, chat: chat)
        // An automatic account switch can straddle two turns and two pages.
        if case let .notice(last)? = prefix.rows.last?.unobservedValue, last.notice.code == "quota.switched",
           case .agentSwitch? = rows.first?.unobservedValue { return nil }
        var joined: ActivityGroup?
        if let leadingItem, leadingItem.joinsActivity,
           case let .activity(left)? = prefix.rows.last?.unobservedValue, left.turnID.isEmpty {
            // A leading suppressed row (e.g. blank reasoning) could change
            // grouping. Regroup from the model if the edge is ambiguous.
            guard case let .activity(right)? = rows.first?.unobservedValue,
                  right.id == leadingItem.id else { return nil }
            joined = ActivityGroup(items: left.items + right.items)
        }
        return TimelinePresentation(prefix: prefix, suffix: self, joined: joined)
    }

    private init(prefix: TimelinePresentation, suffix: TimelinePresentation, joined: ActivityGroup?) {
        leadingItem = prefix.leadingItem ?? suffix.leadingItem
        chatRules = suffix.chatRules
        layoutActiveTurnID = suffix.layoutActiveTurnID
        layoutTurnIDs = suffix.layoutTurnIDs.union(prefix.layoutTurnIDs)
        containsPlan = suffix.containsPlan || prefix.containsPlan
        latestPlan = suffix.containsPlan ? suffix.latestPlan : prefix.latestPlan
        // Only the boundary group changes identity. Keep every other row
        // (and its SwiftUI state and streaming slot) intact.
        let boundary = joined.map { Row(.activity($0)) }
        if let boundary {
            var combined = prefix.rows
            combined[combined.count - 1] = boundary
            combined.append(contentsOf: suffix.rows.dropFirst())
            rows = combined
        } else {
            rows = prefix.rows + suffix.rows
        }
        userMessages = prefix.userMessages + suffix.userMessages
        fileItems = prefix.fileItems + suffix.fileItems
        sources = prefix.sources + suffix.sources
        settledWorkCount = prefix.settledWorkCount + suffix.settledWorkCount
        runningTurns = suffix.runningTurns.union(prefix.runningTurns)
        streamingReplyTurns = suffix.streamingReplyTurns.union(prefix.streamingReplyTurns)
        terminalAssistantItemIDs = suffix.terminalAssistantItemIDs.union(prefix.terminalAssistantItemIDs)
        sessionBoundaryTurnIDs = suffix.sessionBoundaryTurnIDs.union(prefix.sessionBoundaryTurnIDs)
        sessionBoundaryTurnOrdinals = suffix.sessionBoundaryTurnOrdinals.union(prefix.sessionBoundaryTurnOrdinals)
        foldedActivityRows = suffix.foldedActivityRows.merging(prefix.foldedActivityRows) { old, _ in old }
        var folds = suffix.turnFoldsByAnchor.merging(prefix.turnFoldsByAnchor) { old, _ in old }
        var hidden = suffix.foldTurnByHiddenRowID.merging(prefix.foldTurnByHiddenRowID) { old, _ in old }
        // The last prompt on the older page may now have a later final reply.
        // Only that prompt spans the seam. Preserve row identity on both sides.
        if prefix.chatRules == nil, prefix.rows.last?.turnID.isEmpty == true,
           let start = prefix.rows.lastIndex(where: { $0.startsHistoryPrompt }) {
            let end = rows[prefix.rows.count...].firstIndex { $0.startsHistoryPrompt || !$0.turnID.isEmpty } ?? rows.endIndex
            let span = rows[start..<end]
            for row in span {
                if let old = folds.removeValue(forKey: row.id) {
                    for id in old.hiddenRowIDs { hidden.removeValue(forKey: id) }
                }
            }
            Self.foldHistory(span, folds: &folds, hidden: &hidden)
        }
        turnFoldsByAnchor = folds
        foldTurnByHiddenRowID = hidden
        workingAnchorRowID = suffix.workingAnchorRowID
        trailingActivityID = suffix.trailingActivityID
        liveTrailingActivityRowID = suffix.liveTrailingActivityRowID
        activeRetry = suffix.activeRetry
        activeCompactionTurns = suffix.activeCompactionTurns
        hiddenLiveNoticeRowIDs = suffix.hiddenLiveNoticeRowIDs
        runningCounts = suffix.runningCounts.merging(prefix.runningCounts, uniquingKeysWith: +)
        runningSteps = suffix.runningSteps.merging(prefix.runningSteps) { old, _ in old }
        streams = suffix.streams.merging(prefix.streams) { old, _ in old }
        if let joined, let boundary {
            for (offset, item) in joined.items.enumerated() { streams[item.id] = (boundary, offset) }
        }
        // Distances from the end keep existing positions valid across prepends.
        listIndices = suffix.listIndices
        for (list, offset) in [(prefix.userMessages, suffix.userMessages.count),
                               (prefix.fileItems, suffix.fileItems.count), (prefix.sources, suffix.sources.count)] {
            for (index, item) in list.reversed().enumerated() { listIndices[item.id] = offset + index }
        }
    }

    static func isSettledNativeReasoning(_ item: VPItem, turns: [String: VPTurn], activeTurnID: String?) -> Bool {
        guard item.kind == .reasoning, !item.turnID.isEmpty else { return false }
        if let turn = turns[item.turnID] {
            switch turn.status {
            case .starting, .running, .waitingRequest: return false
            default: return true
            }
        }
        if let activeTurnID {
            return item.turnID != activeTurnID
        }
        return item.status != .inProgress
    }

    public init(
        _ items: [VPItem] = [],
        turns: [String: VPTurn] = [:],
        activeTurnID: String? = nil,
        reusing previous: TimelinePresentation? = nil,
        chat rules: ChatTimelineRules? = nil
    ) {
        chatRules = rules
        var visible = items.compactMap { raw -> VPItem? in
            if raw.toolCall.hasSubagent { return nil }
            if Self.isSettledNativeReasoning(raw, turns: turns, activeTurnID: activeTurnID) { return nil }
            // Queued turns are presented in QueuedTurnsStrip until they actually start.
            if !raw.turnID.isEmpty, turns[raw.turnID]?.status == .queued { return nil }
            if let rules, ChatTimelineRules.hides(raw, resetOrdinal: rules.resetOrdinal) { return nil }
            var item = raw
            if item.isLegacyRetry {
                item.kind = .error
                item.error = VPVeilError(code: "provider.upstream_retrying", args: ["detail": item.toolCall.resultSummary])
                item.clearToolCall()
            }
            if item.kind == .error, item.error.code == "provider.upstream_retrying", item.status != .failed {
                guard item.status == .inProgress, item.turnID == activeTurnID else { return nil }
            }
            return item
        }
        Self.orderTurns(&visible, turns: turns)
        leadingItem = visible.first(where: { $0.kind != .plan }).map {
            ($0.id, $0.turnID.isEmpty && $0.joinsActivity)
        }
        layoutActiveTurnID = activeTurnID
        layoutTurnIDs = Set(visible.map(\.turnID))
        var reusableRows: [String: Row] = [:]
        if let previous {
            reusableRows.reserveCapacity(previous.rows.count)
            for existing in previous.rows where reusableRows[existing.id] == nil {
                reusableRows[existing.id] = existing
            }
        }
        let computedRows: [Row] = TimelineLayout.rows(visible, separateSteps: true).map { rowValue in
            if let existing = reusableRows.removeValue(forKey: rowValue.id) {
                existing.update(rowValue)
                return existing
            }
            return Row(rowValue)
        }
        rows = computedRows
        userMessages = visible.filter { $0.kind == .userMessage && $0.status != .interrupted }
        fileItems = visible.filter { $0.kind == .fileChange }
        settledWorkCount = visible.reduce(into: 0) { count, item in
            guard item.status != .inProgress else { return }
            switch item.kind {
            case .fileChange, .command, .toolCall: count += 1
            default: break
            }
        }
        sources = visible.filter { $0.kind == .toolCall || $0.kind == .webSearch }
        let lastPlan = visible.last { $0.kind == .plan }
        containsPlan = lastPlan != nil
        latestPlan = lastPlan.flatMap { item in
            (!item.plan.steps.isEmpty || !item.plan.explanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ? item : nil
        }

        var lastRowIndexByTurn: [String: Int] = [:]
        var turnOrder: [String] = []
        var rowIndicesByTurn: [String: [Int]] = [:]
        for (index, row) in computedRows.enumerated() {
            let turnID = Self.turnID(of: row.value)
            if !turnID.isEmpty {
                lastRowIndexByTurn[turnID] = index
                if rowIndicesByTurn[turnID] == nil { turnOrder.append(turnID) }
                rowIndicesByTurn[turnID, default: []].append(index)
            }
        }

        var initialSteps: [String: (turn: String, ordinal: UInt64, kind: VPItemKind)] = [:]
        var counts: [String: Int] = [:]
        var streamingReplies = Set<String>()
        var retry: VPItem?
        var compactionTurns = Set<String>()
        var hiddenNotices = Set<String>()
        var positions: [String: (row: Row, offset: Int?)] = [:]
        for (rowIndex, row) in computedRows.enumerated() {
            switch row.value {
            case let .user(item):
                positions[item.id] = (row, nil)
            case let .assistant(item):
                positions[item.id] = (row, nil)
                if item.status == .inProgress,
                   item.text.contains(where: { !$0.isWhitespace }),
                   lastRowIndexByTurn[item.turnID] == rowIndex {
                    streamingReplies.insert(item.turnID)
                }
            case let .activity(group):
                for (index, item) in group.items.enumerated() {
                    if item.status == .inProgress {
                        counts[item.turnID, default: 0] += 1
                        initialSteps[item.id] = (item.turnID, item.ordinal, item.kind)
                    }
                    positions[item.id] = (row, index)
                }
            case let .notice(item):
                positions[item.id] = (row, nil)
                if item.error.code == "provider.upstream_retrying", item.status == .inProgress {
                    retry = item
                    hiddenNotices.insert(row.id)
                    counts[item.turnID, default: 0] += 1
                }
                if item.notice.code == "compaction", item.status == .inProgress {
                    counts[item.turnID, default: 0] += 1
                    if item.turnID == activeTurnID {
                        compactionTurns.insert(item.turnID)
                        hiddenNotices.insert(row.id)
                    }
                }
            case .plan, .agentSwitch:
                positions[row.id] = (row, nil)
            }
        }

        var workingAnchor: String?
        var trailing: ActivityGroup?
        if retry == nil, let activeTurnID, let activeIndices = rowIndicesByTurn[activeTurnID] {
            let activeRows = activeIndices.map { computedRows[$0] }
            let lastUserOffset = activeRows.lastIndex { if case .user = $0.value { true } else { false } }
            let afterUser = lastUserOffset.map { activeRows.dropFirst($0 + 1) } ?? activeRows[...]
            if rules == nil, case let .activity(group)? = afterUser.last?.value {
                trailing = group
            }
            workingAnchor = afterUser.first { if case .user = $0.value { false } else { true } }?.id
        }

        let latestTurnID = turnOrder.last ?? turns.values.max { $0.ordinal < $1.ordinal }?.id
        var foldedRows: [String: [Row]] = [:]
        var folds: [String: TurnFold] = [:]
        var hiddenToTurn: [String: String] = [:]
        for turnID in turnOrder where turnID != activeTurnID {
            guard let turn = turns[turnID],
                  turn.status == .completed || (turn.status == .interrupted && turnID != latestTurnID),
                  let indices = rowIndicesByTurn[turnID]
            else { continue }
            let turnRows = indices.map { computedRows[$0] }.filter {
                if case .user = $0.value { false } else { true }
            }
            let terminalAssistantID = turnRows.last {
                if case .assistant = $0.value { true } else { false }
            }?.id
            let terminalIndex = terminalAssistantID.flatMap { id in turnRows.firstIndex { $0.id == id } } ?? turnRows.count
            let lastCompactionID = turnRows.last {
                if case let .notice(item) = $0.value { item.notice.code == "compaction" } else { false }
            }?.id

            var hidden = Set<String>()
            var hidesNonCompaction = false
            for (offset, row) in turnRows.enumerated() {
                if row.id == terminalAssistantID || row.id == lastCompactionID { continue }
                var isCompactionNotice = false
                switch row.value {
                case .agentSwitch:
                    continue
                case let .notice(item):
                    guard item.kind != .error, item.notice.code == "compaction" else { continue }
                    isCompactionNotice = true
                default:
                    break
                }
                if offset > terminalIndex {
                    switch row.value {
                    case .activity: break
                    case .notice where isCompactionNotice: break
                    default: continue
                    }
                }
                hidden.insert(row.id)
                if !isCompactionNotice { hidesNonCompaction = true }
            }
            guard hidesNonCompaction, let anchor = turnRows.first(where: { hidden.contains($0.id) }) else { continue }
            foldedRows[anchor.id] = turnRows.filter { $0.isActivity && hidden.contains($0.id) }
            folds[anchor.id] = TurnFold(
                turnID: turnID,
                anchorRowID: anchor.id,
                hiddenRowIDs: hidden,
                startedAtMs: turn.startedAtMs,
                completedAtMs: turn.completedAtMs,
                interrupted: turn.status == .interrupted,
                changeStats: (turn.hasChangeStats && turn.changeStats.files > 0) ? turn.changeStats : nil
            )
            for rowID in hidden { hiddenToTurn[rowID] = turnID }
        }

        if rules == nil {
            Self.foldHistory(computedRows[...], folds: &folds, hidden: &hiddenToTurn)
        }

        var terminalAssistants = Set<String>()
        for turnID in turnOrder {
            if let lastID = rowIndicesByTurn[turnID]?.last(where: {
                if case .assistant = computedRows[$0].value { true } else { false }
            }) {
                terminalAssistants.insert(computedRows[lastID].id)
            }
        }
        for row in computedRows {
            if case let .assistant(item) = row.value, item.turnID.isEmpty {
                terminalAssistants.insert(row.id)
            }
        }

        var boundaryOrdinals = Set<UInt32>()
        var boundaryTurnIDs = Set<String>()
        for item in visible where item.kind == .agentSwitch {
            if item.notice.code == "agent.switched" || item.notice.code == "context.sync",
               let turn = turns[item.turnID] {
                boundaryOrdinals.insert(turn.ordinal)
                boundaryTurnIDs.insert(turn.id)
            }
        }

        runningSteps = initialSteps
        runningCounts = counts
        runningTurns = Set(counts.keys)
        streamingReplyTurns = streamingReplies
        foldedActivityRows = foldedRows
        turnFoldsByAnchor = folds
        workingAnchorRowID = workingAnchor
        trailingActivityID = trailing?.id
        liveTrailingActivityRowID = trailing?.liveItem(trailing: true) == nil ? nil : trailing?.id
        activeRetry = retry
        activeCompactionTurns = compactionTurns
        terminalAssistantItemIDs = terminalAssistants
        sessionBoundaryTurnOrdinals = boundaryOrdinals
        sessionBoundaryTurnIDs = boundaryTurnIDs
        hiddenLiveNoticeRowIDs = hiddenNotices
        foldTurnByHiddenRowID = hiddenToTurn
        streams = positions
        for list in [userMessages, fileItems, sources] {
            for (index, item) in list.reversed().enumerated() { listIndices[item.id] = index }
        }
    }

    /// The host records a queued prompt and its switch immediately. Finish
    /// displaying the preceding turn before either row, even for later output.
    /// Keep item ordinals intact for history paging, search and forks.
    private static func orderTurns(_ items: inout [VPItem], turns: [String: VPTurn]) {
        guard turns.count > 1 else { return }
        var previous: UInt32 = 0
        for item in items {
            guard let ordinal = turns[item.turnID]?.ordinal else { continue }
            if ordinal < previous {
                // Only interleaved histories need a stable sort. Leave imported
                // history and notices without a turn in their original slots.
                let slots = items.indices.compactMap { index in
                    turns[items[index].turnID].map { (index: index, ordinal: $0.ordinal) }
                }
                let ordered = slots.sorted { $0.ordinal < $1.ordinal }.map { items[$0.index] }
                for (slot, item) in zip(slots, ordered) { items[slot.index] = item }
                return
            }
            previous = ordinal
        }
    }

    public func userMessageIndex(for id: String) -> Int? {
        guard let offset = listIndices[id] else { return nil }
        let index = userMessages.count - 1 - offset
        guard index >= 0, userMessages[index].id == id else { return nil }
        return index
    }

    func rowOffset(for rowID: String) -> Int? { rowOffsets[rowID] }

    func fold(for turnID: String) -> TurnFold? {
        foldAnchorByTurn[turnID].flatMap { turnFoldsByAnchor[$0] }
    }

    public func row(containing itemID: String) -> Row? { streams[itemID]?.row }

    /// A page may extend a group backwards. Its former first item still
    /// exists but the scroll target is now the group's new first item.
    public func scrollRowID(for itemID: String) -> String? {
        if let row = row(containing: itemID) { return row.id }
        guard itemID.hasPrefix(TurnFold.idPrefix) else { return nil }
        return foldAnchorByTurn[String(itemID.dropFirst(TurnFold.idPrefix.count))]
    }

    /// Keep receipts visible on the fold while their original steps are collapsed.
    public func questionReceipts(
        _ questions: [VPRuntimeRequest], expandedTurns: Set<String>
    ) -> [String: [VPRuntimeRequest]] {
        var receipts: [String: [VPRuntimeRequest]] = [:]
        for question in questions {
            guard var id = questionRowID(question) else { continue }
            if let turn = foldTurnByHiddenRowID[id], !expandedTurns.contains(turn),
               let fold = fold(for: turn) {
                id = fold.anchorRowID
            }
            receipts[id, default: []].append(question)
        }
        return receipts
    }

    private func questionRowID(_ question: VPRuntimeRequest) -> String? {
        if !question.itemID.isEmpty, let id = scrollRowID(for: question.itemID),
           !hiddenLiveNoticeRowIDs.contains(id) { return id }

        // Some providers omit the tool ID. Stay within the original turn unless
        // a child thread forwarded the question to its parent for presentation.
        let forwarded = !question.presentThreadID.isEmpty && question.presentThreadID != question.threadID
        guard forwarded || layoutTurnIDs.contains(question.turnID) else { return nil }
        return rows.last { row in
            guard (forwarded || row.turnID == question.turnID),
                  !hiddenLiveNoticeRowIDs.contains(row.id) else { return false }
            let time: Int64
            switch row.unobservedValue {
            case .user(let item), .assistant(let item), .notice(let item), .plan(let item), .agentSwitch(let item, _):
                time = item.createdAtMs
            case .activity(let group):
                time = group.items.first?.createdAtMs ?? 0
            }
            if time == 0 || question.createdAtMs == 0 { return !forwarded && row.isUserMessage }
            return time <= question.createdAtMs
        }?.id
    }

    func stackRows(expandedTurns: Set<String>, omitting omitted: Set<String> = []) -> [Row] {
        // Share the original array when nothing is folded.
        if omitted.isEmpty && hiddenLiveNoticeRowIDs.isEmpty && foldTurnByHiddenRowID.isEmpty { return rows }
        if let lastStack, lastStack.expanded == expandedTurns, lastStack.omitted == omitted { return lastStack.rows }
        let visible = rows.filter { row in
            !omitted.contains(row.id) && (turnFoldsByAnchor[row.id] != nil || row.id == workingAnchorRowID
                || !isRowHidden(row.id, expandedTurns: expandedTurns))
        }
        lastStack = (expandedTurns, omitted, visible)
        return visible
    }

    public func isRowHidden(_ rowID: String, expandedTurns: Set<String>) -> Bool {
        if hiddenLiveNoticeRowIDs.contains(rowID) { return true }
        if let turnID = foldTurnByHiddenRowID[rowID] {
            return !expandedTurns.contains(turnID)
        }
        return false
    }

    public func foldTurnID(for rowID: String) -> String? {
        foldTurnByHiddenRowID[rowID]
    }

    private static func turnID(of row: TimelineRow) -> String {
        row.turnID
    }

    /// Usage and model labels are read directly from the turn by the row.
    /// Only a change to ordering, status or fold metadata affects layout.
    public static func sameLayout(_ previous: VPTurn?, _ next: VPTurn) -> Bool {
        guard let previous else { return false }
        return previous.status == next.status && previous.ordinal == next.ordinal
            && previous.startedAtMs == next.startedAtMs && previous.completedAtMs == next.completedAtMs
            && previous.hasChangeStats == next.hasChangeStats && previous.changeStats == next.changeStats
    }

    public func patch(_ delta: VPThreadDelta, items: [String: VPItem]) -> Bool {
        patchRows(delta, items: items) != nil
    }

    /// Validate and apply a streaming delta in place, returning the rows whose
    /// value changed so incremental consumers (e.g. in-thread find) skip unchanged rows.
    /// Supplying the model's post-update order also lets a new step extend the last activity.
    public func patchRows(_ delta: VPThreadDelta, items: [String: VPItem], order: [String]? = nil) -> [Row]? {
        guard delta.turns.isEmpty else { return nil }
        var ids = Set(delta.appends.map(\.itemID))
        for item in delta.items {
            guard !item.toolCall.hasSubagent, !item.isLegacyRetry else { return nil }
            // What the chat leaves out cannot change a row.
            if let chatRules, ChatTimelineRules.hides(item, resetOrdinal: chatRules.resetOrdinal) { continue }
            ids.insert(item.id)
        }
        var changes: [String: [(offset: Int, item: VPItem)]] = [:]
        var messages: [(row: Row, value: TimelineRow)] = []
        var activities: [Row] = []
        // Validate the entire delta before mutating rows or any navigation indexes.
        for id in ids {
            guard let slot = streams[id], let item = items[id] else {
                return patchTrailingActivity(ids, items: items, order: order)
            }
            switch slot.row.unobservedValue {
            case let .user(old):
                guard item.kind == .userMessage, item.status == old.status,
                      item.turnID == old.turnID, item.ordinal == old.ordinal else { return nil }
                if old != item { messages.append((slot.row, .user(item))) }
            case let .assistant(old):
                guard item.kind == .assistantMessage, !item.joinsActivity,
                      old.turnID == item.turnID,
                      old.ordinal == item.ordinal,
                      old.status == item.status,
                      old.text.contains(where: { !$0.isWhitespace }) == item.text.contains(where: { !$0.isWhitespace })
                else { return nil }
                if old != item { messages.append((slot.row, .assistant(item))) }
            case let .activity(group):
                guard let offset = slot.offset, item.joinsActivity else { return nil }
                let old = group.items[offset]
                guard item.kind == old.kind, group.turnID == item.turnID,
                      old.ordinal == item.ordinal else { return nil }
                if old == item { continue }
                // Layout completes non-trailing thoughts and hides empty reasoning groups.
                if item.kind == .reasoning,
                   item.status != old.status || item.hasActivityDetail != old.hasActivityDetail {
                    return patchTrailingActivity(ids, items: items, order: order)
                }
                if changes[slot.row.id] == nil { activities.append(slot.row) }
                changes[slot.row.id, default: []].append((offset, item))
            default: return nil
            }
        }

        var runningChanges: [String: Int] = [:]
        var settledChange = 0
        for row in activities {
            guard case var .activity(group) = row.unobservedValue, let updates = changes[row.id] else { continue }
            for (offset, item) in updates where item.kind != .reasoning {
                let previous = group.items[offset]
                let change = (item.status == .inProgress ? 1 : 0) - (previous.status == .inProgress ? 1 : 0)
                if change != 0 {
                    indexRunningStep(item)
                    runningChanges[item.turnID, default: 0] += change
                    if item.kind != .webSearch { settledChange -= change }
                }
                if let index = listIndices[item.id] {
                    if item.kind == .fileChange { fileItems[fileItems.count - 1 - index] = item }
                    else { sources[sources.count - 1 - index] = item }
                }
            }
            group.applyValidated(updates)
            publish(group, in: row)
        }
        for (turn, change) in runningChanges {
            adjustRunningCount(in: turn, by: change)
        }
        if settledChange != 0 { settledWorkCount += settledChange }
        for (row, value) in messages {
            if case let .user(item) = value, let index = listIndices[item.id] {
                userMessages[userMessages.count - 1 - index] = item
            }
            row.publish(value)
        }
        return activities + messages.map(\.row)
    }

    private func publish(_ group: ActivityGroup, in row: Row) {
        if group.id == trailingActivityID {
            let liveID = group.liveItem(trailing: true) == nil ? nil : group.id
            if liveID != liveTrailingActivityRowID { liveTrailingActivityRowID = liveID }
        }
        row.publish(.activity(group))
    }

    private func adjustRunningCount(in turn: String, by change: Int) {
        guard change != 0 else { return }
        runningCounts[turn, default: 0] += change
        if runningCounts[turn] == 0 { runningTurns.remove(turn) }
        else if !runningTurns.contains(turn) { runningTurns.insert(turn) }
    }

    /// Commands, thoughts and source-producing tools can extend a live
    /// activity without regrouping the existing steps. File changes stay as a
    /// boundary because they have a separate inline-diff presentation.
    private func patchTrailingActivity(_ ids: Set<String>, items: [String: VPItem], order: [String]?) -> [Row]? {
        guard let order, let row = rows.last, row.id == trailingActivityID,
              case let .activity(old) = row.unobservedValue, !old.turnID.isEmpty,
              let last = old.items.last, last.kind != .fileChange else { return nil }
        var changes: [(offset: Int, item: VPItem)] = []
        var added = Set<String>()
        for id in ids {
            guard let item = items[id], item.id == id, item.turnID == old.turnID, !item.toolCall.hasSubagent,
                  item.kind == .command || item.kind == .reasoning
                    || item.kind == .toolCall || item.kind == .webSearch else { return nil }
            if let slot = streams[id] {
                guard slot.row === row, let offset = slot.offset,
                      old.items[offset].kind == item.kind, old.items[offset].ordinal == item.ordinal else { return nil }
                changes.append((offset, item))
            } else {
                added.insert(id)
            }
        }
        // A hidden item, insertion into history or a different turn can change
        // grouping. Require the exact suffix, in model order even for batched events.
        guard order.dropLast(added.count).last == last.id else { return nil }
        var ordinal = last.ordinal
        var steps: [VPItem] = []
        for id in order.suffix(added.count) {
            guard added.remove(id) != nil, let item = items[id], item.ordinal > ordinal else { return nil }
            steps.append(item)
            ordinal = item.ordinal
        }
        if !steps.isEmpty, last.kind == .reasoning, last.status == .inProgress, !ids.contains(last.id) {
            changes.append((old.items.count - 1, last))
        }
        var next = old
        guard next.updateTail(changes, appending: steps) else { return [] }
        guard !next.isHiddenReasoning else { return nil }

        // updateTail implicitly settles a thought when another step follows.
        for (offset, _) in changes where old.items[offset].status != next.items[offset].status {
            indexRunningStep(next.items[offset])
        }
        for (index, item) in steps.enumerated() {
            indexRunningStep(next.items[old.items.count + index])
            streams[item.id] = (row, old.items.count + index)
            if item.kind == .toolCall || item.kind == .webSearch {
                sources.append(item)
            }
        }
        // `listIndices` stores offsets from the newest item. Appending a
        // source shifts every existing offset, so refresh only this small
        // navigation index instead of rebuilding the whole presentation.
        for (index, item) in sources.reversed().enumerated() { listIndices[item.id] = index }
        adjustRunningCount(in: old.turnID, by: next.runningCount - old.runningCount)
        func settled(_ item: VPItem) -> Int {
            guard item.status != .inProgress else { return 0 }
            switch item.kind {
            case .command, .toolCall, .fileChange: return 1
            default: return 0
            }
        }
        let changedSettled = changes.reduce(into: 0) { total, change in
            total += settled(change.item) - settled(old.items[change.offset])
        }
        let settled = changedSettled + steps.reduce(into: 0) { $0 += settled($1) }
        if settled != 0 { settledWorkCount += settled }
        publish(next, in: row)
        return [row]
    }
}

public extension TimelineRow {
    var turnID: String {
        switch self {
        case let .user(item), let .assistant(item), let .plan(item), let .notice(item), let .agentSwitch(item, _): item.turnID
        case let .activity(group): group.turnID
        }
    }
}

public enum ThreadForkPolicy {
    public static func canFork(_ thread: VPThreadSummary, provider: VPProviderInstance?, connected: Bool,
                               item: VPItem? = nil, turn: VPTurn? = nil) -> Bool {
        guard connected, !thread.id.isEmpty, thread.forkThroughOrdinal > 0,
              thread.chatKind == .unspecified, thread.pipelineTemplate.isEmpty, !thread.isQuestion,
              !thread.selection.instanceID.isEmpty, provider?.id == thread.selection.instanceID,
              provider?.isReady == true else { return false }
        guard let item else { return !thread.status.isActive }
        guard item.ordinal > 0, item.ordinal <= thread.forkThroughOrdinal, item.status == .completed,
              item.kind == .assistantMessage || item.kind == .userMessage else { return false }
        return item.turnID.isEmpty || (turn?.id == item.turnID && turn?.rolledBack == false && turn?.status != .queued)
    }
}
