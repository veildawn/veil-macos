import Foundation
import GRDB

extension EngineStore {
    /// Only the first user prompt and final assistant answer of this turn.
    /// Avoid materializing the rest of a large command or a long transcript.
    public func summaryInput(_ id: TurnID) throws -> (prompt: String, reply: String) {
        try pool.read { db in
            (try Self.excerpt(id, .userMessage, in: db), try Self.excerpt(id, .assistantMessage, in: db))
        }
    }

    private static func excerpt(_ id: TurnID, _ kind: ItemKind, in db: Database) throws -> String {
        let first = kind == .userMessage
        // Allow a leading 512 KiB skill body before the normal request excerpt.
        return try String.fetchOne(db, sql: """
            SELECT CASE WHEN ? AND ltrim(text, char(9,10,13,32)) LIKE '<skill%'
                             THEN substr(text,1,527488)
                        WHEN ? OR length(text) <= 3200 THEN substr(text,1,3200)
                        ELSE substr(text,1,1600) || '…' || substr(text,-1600) END FROM item
            WHERE turn_id=? AND status='completed' AND text<>''
              AND json_extract(CAST(data AS TEXT),'$.kind')=?
            ORDER BY ordinal \(first ? "ASC" : "DESC") LIMIT 1
            """, arguments: [first, first, id.rawValue, kind.rawValue]) ?? ""
    }

    /// One snapshot for the whole batch. Read the dispatched results even
    /// when a worker has since been reopened for another conversation.
    package func delegationResults(_ ids: [ThreadID]) throws -> [ThreadID: (ThreadRecord, TurnRecord, String)] {
        try pool.read { db in
            var results: [ThreadID: (ThreadRecord, TurnRecord, String)] = [:]
            for id in ids where results[id] == nil {
                guard let row = try Data.fetchOne(db, sql: "SELECT data FROM thread WHERE id=?", arguments: [id.rawValue]) else { continue }
                let thread = try Self.decode(ThreadRecord.self, row)
                guard let job = thread.delegation, job.returned, !job.cancelled, job.managed != true,
                      let turnID = job.returnedTurnID ?? thread.lastTurnID,
                      let data = try Data.fetchOne(db, sql: "SELECT data FROM turn WHERE id=? AND thread_id=?",
                                                   arguments: [turnID.rawValue, id.rawValue]) else { continue }
                let turn = try Self.decode(TurnRecord.self, data)
                guard turn.status.isTerminal, turn.rolledBack != true else { continue }
                results[id] = (thread, turn, try Self.excerpt(turn.id, .assistantMessage, in: db))
            }
            return results
        }
    }
}
