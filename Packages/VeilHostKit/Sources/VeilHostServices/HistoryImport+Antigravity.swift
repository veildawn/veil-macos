import Foundation
import SQLite3
import VeilProtocol
import VeilWorkspace

extension HistoryImporter {
    static var antigravityReaders: [Reader] {
        HistoryArtifacts.sessionDirectories.map { source, directory in
            .transcripts(.init(source: source, directory: directory, discover: antigravityLogs, parse: parseAntigravity))
        }
    }

    private static func antigravityLogs(_ base: String) -> TranscriptBatch {
        let summaries = antigravitySummaries(brain: base)
        var batch = TranscriptBatch { item in
            guard let summary = summaries[item.sessionID] else { return }
            item.projectPath = summary.project
            if !summary.title.isEmpty { item.title = summary.title }
        }
        for id in (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [] {
            if Task.isCancelled { break }
            guard UUID(uuidString: id) != nil, summaries[id]?.nested != true else { continue }
            let logs = URL(fileURLWithPath: base).appendingPathComponent(id + "/.system_generated/logs")
            for name in ["transcript_full.jsonl", "transcript.jsonl"] {
                guard let file = TranscriptFile(logs.appendingPathComponent(name)) else { continue }
                batch.files.append(file)
                break
            }
        }
        return batch
    }

    struct AntigravitySummary {
        let title: String
        let project: String?
        let nested: Bool
    }

    /// Logs contain the messages. The optional index supplies display metadata
    /// and identifies subagents. Never open the encrypted conversation files.
    static func antigravitySummaries(brain: String) -> [String: AntigravitySummary] {
        let file = URL(fileURLWithPath: brain).deletingLastPathComponent().appendingPathComponent("conversation_summaries.db")
        guard PathTools.canonical(file.path) == file.path,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return [:] }
        // A closed WAL-mode database may have no sidecars. Avoid creating
        // them on a read-only scan, but respect a live writer's WAL.
        let live = FileManager.default.fileExists(atPath: file.path + "-wal")
        let uri = file.absoluteString + (live ? "" : "?immutable=1")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { return [:] }
        let sql = """
            SELECT conversation_id, title, workspace_uris, nesting_depth, parent_conversation_id
            FROM conversation_summaries
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [:] }
        func column(_ index: Int32) -> String {
            sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
        }
        var summaries: [String: AntigravitySummary] = [:]
        while !Task.isCancelled, sqlite3_step(statement) == SQLITE_ROW {
            let uris = try? JSONDecoder().decode([String].self, from: Data(column(2).utf8))
            let project = uris?.compactMap { URL(string: $0) }.first {
                $0.isFileURL && ($0.host ?? "").isEmpty && $0.path.hasPrefix("/")
            }
            let title = column(1).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            summaries[column(0)] = AntigravitySummary(
                title: String(title.prefix(120)), project: project?.path,
                nested: sqlite3_column_int(statement, 3) > 0 || !column(4).isEmpty
            )
        }
        return summaries
    }
}
