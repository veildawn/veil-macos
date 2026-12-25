import Foundation
import GRDB

extension EngineStore {
    struct TimelineLineageSegment: Sendable {
        var threadID: ThreadID
        var maxOrdinal: UInt64?
        var importedThroughOrdinal: UInt64?

        /// Use one upper bound so the index seek starts at the nearer of
        /// the pagination cursor and the fork point.
        func bounds(after: Int64? = nil, before: Int64?) -> SQL {
            var clause: SQL = "thread_id = \(threadID.rawValue)"
            if let after { clause += " AND ordinal > \(after)" }
            if let before, before <= Int64(clamping: maxOrdinal ?? .max) {
                clause += " AND ordinal < \(before)"
            } else if let maxOrdinal {
                clause += " AND ordinal <= \(Int64(clamping: maxOrdinal))"
            }
            return clause
        }
    }

    static func timelineLineage(of threadID: ThreadID, in db: Database) throws -> [TimelineLineageSegment] {
        guard let rootData = try Data.fetchOne(db, sql: "SELECT data FROM thread WHERE id = ?", arguments: [threadID.rawValue]) else {
            return [TimelineLineageSegment(threadID: threadID, maxOrdinal: nil)]
        }
        return try timelineLineage(from: decode(ThreadRecord.self, rootData), in: db)
    }

    static func timelineLineage(from thread: ThreadRecord, in db: Database) throws -> [TimelineLineageSegment] {
        let threadID = thread.id
        var current = thread
        var segments = [TimelineLineageSegment(threadID: threadID, maxOrdinal: nil, importedThroughOrdinal: thread.importedThroughOrdinal)]
        var seen: Set<ThreadID> = [threadID]
        var ceiling = UInt64(Int64.max)
        while let parentID = current.forkedFromThreadID, seen.insert(parentID).inserted, segments.count < 32 {
            let parentData = try Data.fetchOne(db, sql: "SELECT data FROM thread WHERE id = ?", arguments: [parentID.rawValue])
            let parent = try parentData.map { try decode(ThreadRecord.self, $0) }
            let parentMax = parent.map { $0.nextItemOrdinal > 1 ? $0.nextItemOrdinal - 1 : 0 }
            let rawCutoff = current.forkedUpToOrdinal ?? parentMax ?? UInt64(Int64.max)
            let cutoff = min(ceiling, rawCutoff)
            ceiling = cutoff
            segments.append(TimelineLineageSegment(threadID: parentID, maxOrdinal: cutoff))
            guard let parent else { break }
            current = parent
        }
        return segments
    }

    /// THR-02. Merge ordered index scans so LIMIT can stop each branch early.
    /// A single OR over the lineage would sort the entire history before paging.
    static func timelineWindow(_ segments: [TimelineLineageSegment], after: Int64? = nil, before: Int64? = nil,
                               limit: Int, maxTextBytes: Int? = nil, oldestFirst: Bool = false,
                               localTurnsBefore turnID: TurnID? = nil, handoffFilter: SQL? = nil,
                               omitSettledReasoning: Bool = false, activeTurnID: TurnID? = nil) -> SQLRequest<Row> {
        let text: SQL = if let maxTextBytes {
            "CASE WHEN status = 'inProgress' THEN text ELSE substr(text, 1, \(maxTextBytes)) END"
        } else {
            "text"
        }
        let branches: [SQL] = segments.enumerated().map { depth, segment in
            var branch: SQL = """
                SELECT data, status, \(text) AS text, length(CAST(text AS BLOB)) AS bytes, ordinal, \(depth) AS depth
                FROM item WHERE \(segment.bounds(after: after, before: before))
                """
            if omitSettledReasoning {
                if depth == 0, let activeTurnID {
                    branch += """
                         AND NOT (item.turn_id IS NOT NULL AND item.turn_id != \(activeTurnID.rawValue)
                            AND json_extract(CAST(item.data AS TEXT), '$.kind') = 'reasoning')
                        """
                } else {
                    branch += """
                         AND NOT (item.turn_id IS NOT NULL
                            AND json_extract(CAST(item.data AS TEXT), '$.kind') = 'reasoning')
                        """
                }
            }
            if let handoffFilter {
                branch += " AND \(handoffFilter)"
                // Freeze rollback visibility at the fork boundary, including
                // for the original prompt and any inherited prefixes.
                if depth > 0 || turnID == nil {
                    let upper = min(before.map { $0 - 1 } ?? .max, Int64(clamping: segment.maxOrdinal ?? .max))
                    branch += """
                         AND NOT EXISTS (SELECT 1 FROM turn t WHERE t.id = item.turn_id
                            AND json_extract(CAST(t.data AS TEXT), '$.rolledBack') = 1
                            AND COALESCE(json_extract(CAST(t.data AS TEXT), '$.rolledBackAtOrdinal'), 0) <= \(upper))
                        """
                }
            }
            // A fresh handoff includes the inherited prefix, but must skip
            // queued and not-yet-started turns in the destination thread.
            if depth == 0, let turnID {
                branch += """
                     AND (EXISTS (SELECT 1 FROM turn t WHERE t.id = item.turn_id
                         AND t.ordinal > 0 AND t.ordinal < (SELECT ordinal FROM turn WHERE id = \(turnID.rawValue))
                         AND json_extract(CAST(t.data AS TEXT), '$.startedAt') IS NOT NULL
                         AND json_extract(CAST(t.data AS TEXT), '$.rolledBack') IS NOT 1)
                    """
                if let cutoff = segment.importedThroughOrdinal {
                    branch += " OR (item.turn_id IS NULL AND item.ordinal <= \(Int64(clamping: cutoff)))"
                }
                branch += ")"
            }
            return branch
        }
        let direction: SQL = oldestFirst ? "ASC" : "DESC"
        return "\(branches.joined(separator: " UNION ALL ")) ORDER BY ordinal \(direction), depth LIMIT \(limit)"
    }

    /// Only the current thread can have live children. The partial index
    /// avoids parsing the JSON of every older item to find the few subagents.
    static func earlierSubagents(_ segments: [TimelineLineageSegment], before: UInt64) -> SQLRequest<Data> {
        let branches: [SQL] = segments.enumerated().map { depth, segment in
            let live: SQL = depth == 0 ? "(status = 'inProgress')" : "0"
            return """
                SELECT data, ordinal, \(live) AS live FROM item INDEXED BY item_children
                WHERE \(segment.bounds(before: Int64(clamping: before))) AND \(sql: childCandidate)
                """
        }
        return "\(branches.joined(separator: " UNION ALL ")) ORDER BY live DESC, ordinal DESC LIMIT 256"
    }

    static func normalizeInherited(_ item: inout ItemRecord, rawText: String, targetThread: ThreadID) {
        guard item.threadID != targetThread, item.status == .inProgress else { return }
        item.status = (item.kind == .assistantMessage || item.kind == .reasoning) && !rawText.isEmpty
            ? .completed
            : .interrupted
    }

    /// All turns across `threadID` and any forked ancestors, oldest lineage first.
    public func lineageTurns(in threadID: ThreadID) throws -> [TurnRecord] {
        try pool.read { db in
            let segments = try Self.timelineLineage(of: threadID, in: db)
            let ids = segments.map(\.threadID.rawValue)
            return try Data.fetchAll(db, sql: "SELECT data FROM turn WHERE thread_id IN (\(Self.placeholders(ids.count))) ORDER BY ordinal",
                                     arguments: StatementArguments(ids))
                .map { try Self.decode(TurnRecord.self, $0) }
        }
    }

    /// The thread's first user message, its original request (§8.3). Looks
    /// only at the start of the timeline, where the first message always is.
    public func firstUserMessage(in threadID: ThreadID, within limit: Int = 200) throws -> String? {
        try firstUserEntry(in: threadID, within: limit)?.text
    }

    /// Apply the same fork and turn boundaries as the conversation. An imported
    /// thread may start with activity or have no earlier user input at all.
    public func firstUserEntry(in threadID: ThreadID, within limit: Int? = nil, before: UInt64? = nil,
                               localTurnsBefore turnID: TurnID? = nil) throws -> Handoff.Entry? {
        try pool.read { db in
            let segments = try Self.timelineLineage(of: threadID, in: db)
            let filter: SQL? = limit == nil ? "json_extract(CAST(item.data AS TEXT), '$.kind') = 'userMessage' AND status != 'interrupted'" : nil
            let rows = try Row.fetchCursor(db, Self.timelineWindow(segments, before: before.map(Int64.init(clamping:)),
                                                                  limit: limit ?? 1, oldestFirst: true,
                                                                  localTurnsBefore: turnID, handoffFilter: filter))
            while let row = try rows.next() {
                let record = try Self.decode(ItemRecord.self, row["data"])
                if record.kind == .userMessage {
                    var text: String = row["text"]
                    if (row["status"] as String) == ItemStatus.inProgress.rawValue {
                        text = try Self.fullItemText(id: record.id.rawValue, baseText: text, in: db)
                    }
                    return Handoff.Entry(item: record, text: text)
                }
            }
            return nil
        }
    }
}

extension EngineStore {
    /// Questions are stored as requests, outside the timeline. Only read
    /// answers from local turns in the gap. A fork must not see decisions
    /// made on its parent after the fork point.
    public func handoffAnswers(in thread: ThreadID, turns: [TurnID]) throws -> [ImportedMessage.Answer] {
        guard !turns.isEmpty else { return [] }
        let ids = turns.suffix(400).map(\.rawValue)
        return try pool.read { db in
            let rows = try Data.fetchAll(db, sql: """
                SELECT data FROM request WHERE thread_id = ? AND turn_id IN (\(Self.placeholders(ids.count)))
                  AND status = 'resolved' AND json_extract(CAST(data AS TEXT), '$.kind') = 'question'
                ORDER BY \(Self.receiptTime) DESC, id DESC LIMIT 12
                """, arguments: StatementArguments([thread.rawValue] + ids))
            var answers: [ImportedMessage.Answer] = []
            for row in rows.reversed() {
                let request = try Self.decode(RequestRecord.self, row)
                guard let decision = request.resolution?.decision, decision.kind == .answer else { continue }
                let secret = Set(request.questions.filter(\.secret).map(\.id))
                for question in request.questions where !secret.contains(question.id) {
                    guard let answer = decision.answers.first(where: { $0.questionID == question.id }),
                          !answer.values.isEmpty else { continue }
                    answers.append(.init(question: question.text, answer: answer.values.joined(separator: ", ")))
                }
            }
            return answers
        }
    }
}
