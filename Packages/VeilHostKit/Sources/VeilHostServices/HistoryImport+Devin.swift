import Darwin
import Foundation
import GRDB
import VeilEngine
import VeilWorkspace
import VeilProtocol

extension HistoryImporter {
    /// Devin keeps sessions in one SQLite store shared by its desktop app and
    /// CLI. It is opened read-only. Only session rows and message nodes are
    /// read; credentials.toml beside it is never touched.
    static func scanDevin(home: String, limit: Int, cache: Cache, next: inout Cache) -> [HistorySessionCandidate] {
        let path = (home as NSString).appendingPathComponent(".local/share/devin/cli/sessions.db")
        guard PathTools.canonical(path) == path else { return [] }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return [] }
        guard let queue = try? devinDatabase(path) else { return [] }
        var candidates: [HistorySessionCandidate] = []
        var entries: [String: Cache.Entry] = [:]
        do {
            try queue.read { db in
                let sessions = try Row.fetchAll(db, sql: """
                    SELECT id, working_directory, title, last_activity_at, main_chain_id FROM sessions
                    WHERE hidden = 0 AND main_chain_id IS NOT NULL ORDER BY last_activity_at DESC, id DESC
                    """)
                for session in sessions where candidates.count < limit {
                    try Task.checkCancellation()
                    guard let id = try? session.decode(String.self, forColumn: "id"),
                          let head = try? session.decode(Int64.self, forColumn: "main_chain_id"),
                          let timestamp = try? session.decode(Int64.self, forColumn: "last_activity_at") else { continue }
                    let updatedAt = Date(timeIntervalSince1970: Double(timestamp))
                    let key = path + "#" + id
                    let entry: Cache.Entry
                    if let cached = cache.entries[key], cached.modified == updatedAt, cached.size == Int(head) {
                        entry = cached
                    } else {
                        let parsed = try devinSession(db, id: id, head: head, title: session.decode(String?.self, forColumn: "title"),
                                                      projectPath: session.decode(String?.self, forColumn: "working_directory"),
                                                      path: path, updatedAt: updatedAt)
                        entry = Cache.Entry(modified: updatedAt, size: Int(head), changed: timespec(), inode: 0, candidate: parsed)
                    }
                    entries[key] = entry
                    if let item = entry.candidate { candidates.append(item) }
                }
            }
        } catch { return [] }
        next.entries.merge(entries) { $1 }
        return candidates
    }

    private static func devinDatabase(_ path: String) throws -> DatabaseQueue {
        guard PathTools.canonical(path) == path else { throw CocoaError(.fileReadNoPermission) }
        var config = GRDB.Configuration()
        config.readonly = true
        config.busyMode = .timeout(2)
        if !FileManager.default.fileExists(atPath: path + "-wal") {
            return try DatabaseQueue(path: URL(fileURLWithPath: path).absoluteString + "?immutable=1", configuration: config)
        }
        return try DatabaseQueue(path: path, configuration: config)
    }

    private static func devinImages(_ json: String?) -> [String] {
        guard let json, let images = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] else { return [] }
        return images.compactMap { image in
            guard let mime = image["mime_type"] as? String, mime.hasPrefix("image/"),
                  let data = image["base64_data"] as? String else { return nil }
            return "data:" + mime + ";base64," + data
        }
    }

    private struct DevinNode {
        let parent: Int64?
        let summarizedFrom: Int64?
        let messageID: String?
        let role: String?
        let text: String?
        let calls: [[String: Any]]
        let resultID: String?
        let images: HistoryImageRecord?
    }

    /// Nodes form a forest. Compaction starts a new chain whose summary node
    /// points at the previous head, so expand summaries back into the turns
    /// they replaced and drop the copies compaction carries forward.
    private static func devinSession(
        _ db: Database, id: String, head: Int64, title: String?, projectPath: String?, path: String, updatedAt: Date
    ) throws -> HistorySessionCandidate? {
        var nodes: [Int64: DevinNode] = [:]
        let rows = try Row.fetchCursor(db, sql: """
            SELECT node_id, parent_node_id,
                   CASE WHEN json_extract(chat_message, '$.role') = 'assistant'
                        THEN json_extract(chat_message, '$.tool_calls') END AS calls,
                   CASE WHEN json_extract(chat_message, '$.role') = 'tool'
                        THEN json_extract(chat_message, '$.tool_call_id') END AS result_id,
                   CASE WHEN json_extract(chat_message, '$.role') = 'user' AND json_extract(chat_message, '$.metadata.is_user_input') = 1
                        THEN json_extract(chat_message, '$.images') END AS images,
                   CASE WHEN json_valid(metadata) THEN json_extract(metadata, '$.summarized_from') END AS summarized_from,
                   json_extract(chat_message, '$.message_id') AS message_id,
                   json_extract(chat_message, '$.role') AS role,
                   CASE WHEN json_type(chat_message, '$.content') = 'text'
                         AND (json_extract(chat_message, '$.role') = 'assistant'
                              OR json_extract(chat_message, '$.metadata.is_user_input') = 1)
                        THEN json_extract(chat_message, '$.content') END AS text
            FROM message_nodes WHERE session_id = ? AND json_valid(chat_message)
            """, arguments: [id])
        while let row = try rows.next() {
            let nodeID = try row.decode(Int64.self, forColumn: "node_id")
            let images = devinImages(try row.decode(String?.self, forColumn: "images"))
            let record = HistoryImageRecord(values: images) {
                try devinDatabase(path).read { db in
                    let json = try String.fetchOne(db, sql: """
                        SELECT json_extract(chat_message, '$.images') FROM message_nodes
                        WHERE session_id = ? AND node_id = ?
                        """, arguments: [id, nodeID])
                    return devinImages(json)
                }
            }
            let raw = try row.decode(String?.self, forColumn: "calls") ?? "[]"
            let calls = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [[String: Any]] ?? []
            nodes[nodeID] = try DevinNode(
                parent: row.decode(Int64?.self, forColumn: "parent_node_id"),
                summarizedFrom: row.decode(Int64?.self, forColumn: "summarized_from"),
                messageID: row.decode(String?.self, forColumn: "message_id"),
                role: row.decode(String?.self, forColumn: "role"),
                text: row.decode(String?.self, forColumn: "text"), calls: calls,
                resultID: row.decode(String?.self, forColumn: "result_id"), images: record
            )
        }
        var visited = Set<Int64>()
        var expanded = Set<Int64>()
        var ordered: [(Int64, DevinNode)] = []
        func expand(_ start: Int64) {
            var chain: [(Int64, DevinNode)] = []
            var cursor: Int64? = start
            while let current = cursor, visited.insert(current).inserted, let node = nodes[current] {
                chain.append((current, node))
                cursor = node.parent
            }
            for (key, node) in chain.reversed() {
                if let prior = node.summarizedFrom {
                    if expanded.insert(prior).inserted { expand(prior) }
                } else {
                    ordered.append((key, node))
                }
            }
        }
        expand(head)
        var seen = Set<String>()
        var messages = [ImportedMessage]()
        var images = [Int: HistoryImageRecord]()
        var pending = [String: [String]]()
        for (key, node) in ordered {
            guard let role = node.role else { continue }
            if let messageID = node.messageID, !seen.insert(messageID).inserted { continue }
            if role == "tool", let call = node.resultID, let questions = pending.removeValue(forKey: call) {
                // Only the matching answer is read. Other tool outputs stay out of memory.
                let raw = try String.fetchOne(db, sql: """
                    SELECT json_extract(chat_message, '$.content') FROM message_nodes
                    WHERE session_id = ? AND node_id = ?
                    """, arguments: [id, key]) ?? ""
                if let begin = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), begin <= end,
                   let reply = HistoryActivity.answers(HistoryActivity.object(String(raw[begin...end])), order: questions) {
                    messages.append(reply)
                } else {
                    messages.append(HistoryActivity.tool("ask_user_question", detail: "—"))
                }
                continue
            }
            guard role == "user" || role == "assistant" else { continue }
            let raw = node.text ?? ""
            let text = role == "user" ? cleanPrompt(raw) : raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let image = node.images { images[messages.count] = image }
            if !text.isEmpty || node.images != nil {
                let speaker: ImportedMessage.Speaker = role == "user" ? .user : (node.calls.isEmpty ? .assistant : .progress)
                messages.append(.init(speaker: speaker, text: text.isEmpty ? "[Image #1]" : text))
            }
            for call in node.calls {
                guard let name = call["name"] as? String else { continue }
                let args = HistoryActivity.object(call["arguments"])
                if name == "ask_user_question", let cid = (call["id"] ?? call["tool_call_id"]) as? String {
                    pending[cid] = (args["questions"] as? [[String: Any]] ?? []).compactMap { $0["question"] as? String }
                }
                messages.append(HistoryActivity.call(name, args: args))
            }
        }
        guard let first = messages.first(where: { $0.speaker == .user }) else { return nil }
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = (name.isEmpty ? first.text : name).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return HistorySessionCandidate(
            source: .devinDesktop, sessionID: id, filePath: path, projectPath: projectPath,
            title: String(label.prefix(120)), updatedAt: updatedAt, messageCount: messages.count,
            messages: messages, imageRecords: images, nativeID: true, incomplete: messages.count > 60_000
        )
    }
}
