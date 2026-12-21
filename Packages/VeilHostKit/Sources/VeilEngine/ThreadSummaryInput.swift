import Foundation
import GRDB

extension EngineStore {
    /// Only the first user prompt and final assistant answer of this turn.
    /// Avoid materializing the rest of a large command or a long transcript.
    public func summaryInput(_ id: TurnID) throws -> (prompt: String, reply: String) {
        try pool.read { db in
            func excerpt(_ kind: ItemKind, first: Bool) throws -> String {
                // Allow a leading 512 KiB skill body before the normal request excerpt.
                try String.fetchOne(db, sql: """
                    SELECT CASE WHEN ? AND ltrim(text, char(9,10,13,32)) LIKE '<skill%'
                                     THEN substr(text,1,527488)
                                WHEN ? OR length(text) <= 3200 THEN substr(text,1,3200)
                                ELSE substr(text,1,1600) || '…' || substr(text,-1600) END FROM item
                    WHERE turn_id=? AND status='completed' AND text<>''
                      AND json_extract(CAST(data AS TEXT),'$.kind')=?
                    ORDER BY ordinal \(first ? "ASC" : "DESC") LIMIT 1
                    """, arguments: [first, first, id.rawValue, kind.rawValue]) ?? ""
            }
            return (try excerpt(.userMessage, first: true), try excerpt(.assistantMessage, first: false))
        }
    }
}
