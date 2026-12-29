import Foundation
import VeilEngine
import VeilProtocol

extension HistoryImporter {
    // Paginated rollouts replace the old tail. Resolve only a known file from
    // this scan, and replay both pages through the same rollback/dedup logic.
    static func joinCodexPages(_ a: HistorySessionCandidate, _ b: HistorySessionCandidate) -> HistorySessionCandidate? {
        let (newer, older) = a.pageBoundary == nil ? (b, a) : (a, b)
        guard let boundary = newer.pageBoundary, older.pageBoundary == nil, older.prefixPage == nil,
              newer.sessionID == older.sessionID, newer.source == older.source,
              let result = parseCodex(path: newer.filePath, source: newer.source, modifiedAt: max(a.updatedAt, b.updatedAt),
                                      prefixPage: .init(path: older.filePath, boundary: boundary)),
              result.sessionID == newer.sessionID else { return nil }
        return result
    }

    static func parseCodex(path: String, source: HistorySource, modifiedAt: Date, prefixPage: TranscriptPrefixPage? = nil) -> HistorySessionCandidate? {
        var base: TranscriptPageBoundary?
        var subagent = false
        var incomplete = false
        var hasID = false
        var projectPath: String?
        var client = source
        let file = URL(fileURLWithPath: path)
        var sessionID = (path.hasSuffix(".jsonl.zst") ? file.deletingPathExtension() : file).deletingPathExtension().lastPathComponent
        var malformed = false
        var messages: [(role: String, text: String, progress: Bool, image: HistoryImageRecord?, date: Date?)] = []
        var activities = [Int: [(ImportedMessage, HistoryImageRecord?)]]()
        var previousKind: String?
        var pendingExec = false
        do {
            try records(path, prefixPage: prefixPage, incomplete: &malformed) { object, kind, lineNumber, _ in
                guard !subagent else { return }
                guard kind == "session_meta" || kind == "event_msg" || kind == "response_item",
                      let payload = object["payload"] as? [String: Any] else { return }
                if kind == "response_item" {
                    pendingExec = payload["type"] as? String == "custom_tool_call" && payload["name"] as? String == "exec"
                }
                projectPath = projectPath ?? payload["cwd"] as? String
                if kind == "session_meta" {
                    // Forks can contain a second, inherited header. Identity and
                    // subagent exclusion belong to the outermost session.
                    guard !hasID else { return }
                    let origin = (payload["originator"] as? String ?? "").lowercased()
                    let entry = (payload["source"] as? String)?.lowercased()
                    if (payload["source"] as? [String: Any])?["subagent"] != nil || entry == "subagent" { subagent = true; return }
                    if source != .traeCLI {
                        if ["codex desktop", "codex_desktop", "codex_app"].contains(origin) || entry == "desktop" {
                            client = .codexDesktop
                        } else if entry == "cli" || (entry == nil && ["codex_cli_rs", "codex_cli"].contains(origin)) {
                            client = .codexCLI
                        }
                    }
                    if let id = payload["id"] as? String, !id.isEmpty {
                        sessionID = id
                        hasID = true
                        if payload["history_mode"] as? String == "paginated",
                           let page = payload["history_base"] as? [String: Any], page["thread_id"] as? String == id,
                           let lines = page["end_ordinal_exclusive"] as? Int, lines > 0,
                           let bytes = page["end_byte_offset"] as? Int, bytes > 0 {
                            base = .init(lines: lines, bytes: bytes)
                        }
                    }
                }
                if kind == "event_msg", payload["type"] as? String == "thread_rolled_back" {
                    guard let turns = payload["num_turns"] as? Int, turns > 0 else { incomplete = true; return }
                    let starts = messages.indices.filter { messages[$0].role == "user" }
                    if let start = starts.suffix(turns).first {
                        messages.removeSubrange(start...)
                        activities = activities.filter { $0.key <= start }
                    }
                    previousKind = nil
                    return
                }
                // New desktop logs wrap local operations in an opaque exec call.
                // Use only its structured command summary, never the wrapper code or output.
                if pendingExec, kind == "event_msg", payload["type"] as? String == "item_completed",
                   let item = payload["item"] as? [String: Any], item["type"] as? String == "CommandExecution",
                   let argv = item["command"] as? [String], !argv.isEmpty,
                   let last = activities[messages.count]?.last, last.0.speaker == .tool("exec"), last.0.text.isEmpty {
                    pendingExec = false
                    let shell = argv.count == 3 && ["-lc", "-c"].contains(argv[1])
                    let command = HistoryActivity.command(shell ? argv[2] : argv.joined(separator: " "))
                    activities[messages.count]?.removeLast()
                    activities[messages.count]?.append((command.dated(last.0.recordedAt ?? timestamp(object)), nil))
                    return
                }
                if kind == "response_item", let type = payload["type"] as? String,
                   type == "function_call_output" || type == "custom_tool_call_output" {
                    if let record = HistoryImageRecord(object, line: lineNumber, extract: codexOutputImages) {
                        activities[messages.count, default: []].append((HistoryActivity.tool("image").dated(timestamp(object)), record))
                    }
                    return
                }
                if kind == "response_item", let type = payload["type"] as? String,
                   ["function_call", "custom_tool_call", "web_search_call"].contains(type) {
                    let name = payload["name"] as? String ?? type
                    let args = HistoryActivity.object(payload["arguments"])
                    let activity: ImportedMessage
                    if name == "request_user_input_async" || name == "request_user_input" {
                        let questions = (args["questions"] as? [[String: Any]] ?? []).map { field in
                            var field = field
                            field["question"] = field["question"] ?? field["title"]
                            return field
                        }
                        activity = HistoryActivity.questions(questions) ?? HistoryActivity.tool(name)
                    } else {
                        activity = HistoryActivity.call(name, args: args)
                    }
                    activities[messages.count, default: []].append((activity.dated(timestamp(object)), nil))
                    return
                }
                let image = HistoryImageRecord(object, line: lineNumber, extract: codexImages)
                let progress = payload["phase"] as? String == "commentary"
                let message = extractCodexText(payload: payload) ?? (image == nil ? nil : ("user", "[Image #1]"))
                guard let message else { return }
                let text = message.role == "user" ? cleanPrompt(message.text) : message.text
                guard !text.isEmpty else { return }
                // Codex mirrors each turn as both an event and a response item.
                if previousKind != kind,
                   messages.last?.role == message.role, messages.last?.text == text {
                    if let image { messages[messages.count - 1].image = image }
                    if progress { messages[messages.count - 1].progress = true }
                    previousKind = nil
                    return
                }
                messages.append((message.role, text, progress, image, timestamp(object)))
                previousKind = kind
            }
        } catch { return nil }
        guard !subagent else { return nil }
        var rows = [ImportedMessage]()
        var images = [Int: HistoryImageRecord]()
        var legacy = [ImportedMessage]()
        var offsets = [Int]()
        func appendActivity(_ index: Int) {
            for (row, image) in activities[index] ?? [] {
                if let image { images[rows.count] = image }
                rows.append(row)
            }
        }
        for (index, message) in messages.enumerated() {
            appendActivity(index)
            let user = message.role == "user"
            legacy.append(ImportedMessage(speaker: user ? .user : .assistant, text: message.text))
            guard let row = CodexHistory.normalize(message.text, user: user, progress: message.progress) else { continue }
            offsets.append(legacy.count)
            if let image = message.image { images[rows.count] = image }
            rows.append(row.dated(message.date))
        }
        appendActivity(messages.count)
        // Expanded timelines use the existing keep-both flow for historical
        // snapshots. In-place repairs require a one-to-one ordinal mapping.
        if !activities.isEmpty { legacy = []; offsets = [] }
        guard let first = rows.first(where: { $0.speaker == .user }) else { return nil }
        let title = ShortTitleFormatter.requirement(from: first.text).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return HistorySessionCandidate(
            source: client, sessionID: sessionID, filePath: path, projectPath: projectPath,
            title: String(title.prefix(120)), updatedAt: modifiedAt, messageCount: rows.count,
            messages: rows, imageRecords: images, legacyRows: legacy, legacyOffsets: offsets, nativeID: hasID, incomplete: incomplete || malformed || rows.count > 60_000,
            pageBoundary: base, prefixPage: prefixPage
        )
    }

    private static func codexOutputImages(_ object: [String: Any]) -> [String] {
        guard let payload = object["payload"] as? [String: Any],
              let parts = payload["output"] as? [[String: Any]] else { return [] }
        return parts.compactMap { part in
            guard let type = part["type"] as? String, type == "input_image" || type == "image",
                  let url = part["image_url"] as? String, url.hasPrefix("data:image/") else { return nil }
            return url
        }
    }

    /// TRAE stores runtime context alongside user input. Apply its per-part
    /// provenance to both text and images, including mixed messages.
    private static func messageParts(_ payload: [String: Any]) -> [[String: Any]]? {
        guard let parts = payload["content"] as? [[String: Any]] else { return nil }
        guard payload["role"] as? String == "user",
              let metadata = payload["internal_chat_message_metadata_passthrough"] as? [String: Any],
              let entries = metadata["content_item_metadata"] as? [[String: Any]], entries.count == parts.count else { return parts }
        return zip(parts, entries).compactMap { part, entry in
            let provenance = entry["provenance"] as? [String: Any]
            return provenance?["type"] as? String == "harness" ? nil : part
        }
    }

    private static func codexImages(_ object: [String: Any]) -> [String] {
        guard let payload = object["payload"] as? [String: Any], payload["role"] as? String == "user",
              let parts = messageParts(payload) else { return [] }
        return parts.compactMap { $0["type"] as? String == "input_image" ? $0["image_url"] as? String : nil }
    }

    private static func extractCodexText(payload: [String: Any]) -> (role: String, text: String)? {
        let payloadType = (payload["type"] as? String) ?? ""
        if payloadType == "user_message" || payloadType == "agent_message" {
            let role = payloadType == "user_message" ? "user" : "assistant"
            let raw = (payload["message"] as? String) ?? (payload["text"] as? String) ?? ""
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : (role, trimmed)
        }
        if let role = payload["role"] as? String, role == "user" || role == "assistant",
           let parts = messageParts(payload) {
            let joined = parts.compactMap { $0["text"] as? String }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : (role, joined)
        }
        return nil
    }
}
