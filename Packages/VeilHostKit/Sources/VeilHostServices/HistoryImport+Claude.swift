import Foundation
import VeilEngine
import VeilProtocol

extension HistoryImporter {
    static func parseClaude(path: String, source: HistorySource, modifiedAt: Date) -> HistorySessionCandidate? {
        var incomplete = false
        var hasID = false
        var projectPath: String?
        var client = source
        var sessionID = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        var customTitle: String?
        var suggestedTitle: String?
        var messages = [ImportedMessage]()
        var images = [Int: HistoryImageRecord]()
        var pending = [String: (name: String, questions: [String], index: Int)]()
        var expanded = false
        var claudeOrdinals: [String: Int] = [:]
        do {
            try records(path, incomplete: &incomplete) { object, kind, number, _ in
                guard object["isSidechain"] as? Bool != true, object["isMeta"] as? Bool != true,
                      object["isCompactSummary"] as? Bool != true,
                      (object["attachment"] as? [String: Any])?["isMeta"] as? Bool != true else { return }
                let claudeID = object["uuid"] as? String
                if let claudeID, claudeOrdinals[claudeID] != nil { return }
                defer { if let claudeID { claudeOrdinals[claudeID] = messages.count } }
                projectPath = projectPath ?? object["cwd"] as? String
                if let id = object["sessionId"] as? String, !id.isEmpty { sessionID = id; hasID = true }
                let entry = (object["entrypoint"] as? String)?.lowercased()
                if entry?.hasPrefix("claude-desktop") == true || entry == "desktop" {
                    client = .claudeDesktop
                } else if entry == "cli", client != .claudeDesktop {
                    client = .claudeCLI
                }
                if let title = object["customTitle"] as? String {
                    customTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let title = object["aiTitle"] as? String, !title.isEmpty { suggestedTitle = title }
                let body: [String: Any]
                if kind == "attachment", let attachment = object["attachment"] as? [String: Any],
                   attachment["type"] as? String == "queued_command", attachment["commandMode"] as? String == "prompt",
                   let prompt = attachment["prompt"] {
                    body = ["role": "user", "content": prompt]
                } else if kind == "assistant" || kind == "user", let message = object["message"] as? [String: Any] {
                    body = message
                } else { return }
                let parts = body["content"] as? [[String: Any]] ?? []
                let user = (body["role"] as? String ?? kind) == "user"
                let image = HistoryImageRecord(object, line: number, extract: claudeImages)
                let raw = historyText(body["content"])
                let text = user ? claudeUserText(raw) : (raw.hasPrefix("<system-reminder>") ? cleanPrompt(raw) : raw)
                let hasPrompt = user && (!text.isEmpty || parts.contains { $0["type"] as? String == "image" })
                if hasPrompt, let parent = object["parentUuid"] as? String, let cutoff = claudeOrdinals[parent],
                   cutoff < messages.count, messages[cutoff...].contains(where: { $0.speaker == .user }) {
                    messages.removeSubrange(cutoff...)
                    images = images.filter { $0.key < cutoff }
                    pending = pending.filter { $0.value.index < cutoff }
                    claudeOrdinals = claudeOrdinals.filter { $0.value <= cutoff }
                }
                let start = messages.count
                defer {
                    if start < messages.count, let date = timestamp(object) {
                        for i in start..<messages.count { messages[i].recordedAt = date }
                    }
                }
                let calls = parts.filter { $0["type"] as? String == "tool_use" }
                if hasPrompt {
                    if let image { images[messages.count] = image }
                    messages.append(claudePrompt(text.isEmpty ? "[Image #1]" : text))
                } else if !user, !text.isEmpty {
                    let progress = !calls.isEmpty || body["stop_reason"] as? String == "tool_use"
                    messages.append(.init(speaker: progress ? .progress : .assistant, text: text))
                }
                for call in calls where !user {
                    guard let name = call["name"] as? String else { continue }
                    let args = HistoryActivity.object(call["input"])
                    if let id = call["id"] as? String {
                        let questions = (args["questions"] as? [[String: Any]] ?? []).compactMap { $0["question"] as? String }
                        pending[id] = (name, questions, messages.count)
                    }
                    expanded = true
                    messages.append(HistoryActivity.call(name, args: args))
                }
                let result = HistoryActivity.object(object["toolUseResult"])
                for part in parts where user && part["type"] as? String == "tool_result" {
                    guard let id = part["tool_use_id"] as? String, let call = pending.removeValue(forKey: id) else { continue }
                    if part["is_error"] as? Bool == true {
                        messages.append(HistoryActivity.card(.error, call.name))
                    } else if call.name == "AskUserQuestion",
                              let answers = HistoryActivity.answers(HistoryActivity.object(result["answers"]), order: call.questions) {
                        messages.append(answers)
                    } else if call.name == "ExitPlanMode", let plan = result["plan"] as? String, !plan.isEmpty {
                        messages[call.index] = HistoryActivity.card(.plan, plan).dated(messages[call.index].recordedAt)
                    }
                }
                if user, !hasPrompt, let image {
                    images[messages.count] = image
                    messages.append(HistoryActivity.tool("image"))
                    expanded = true
                }
            }
        } catch { return nil }
        guard let first = messages.first(where: { $0.speaker == .user }) else { return nil }
        let name = (customTitle?.isEmpty == false ? customTitle : suggestedTitle) ?? ""
        let title = (name.isEmpty ? first.text : name).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return HistorySessionCandidate(
            source: client, sessionID: sessionID, filePath: path, projectPath: projectPath,
            title: String(title.prefix(120)), updatedAt: modifiedAt, messageCount: messages.count,
            messages: messages, imageRecords: images,
            legacyRows: expanded || images.isEmpty ? [] : messages, legacyOffsets: expanded || images.isEmpty ? [] : messages.indices.map { $0 + 1 },
            nativeID: hasID, incomplete: incomplete || messages.count > 60_000
        )
    }

    private static func claudePrompt(_ text: String) -> ImportedMessage {
        for tag in ["task-notification", "side-sessions-event", "ci-monitor-event", "cross-session-message",
                    "command-message", "bash-input", "create-pr-command", "webview"] where text.hasPrefix("<" + tag + ">") {
            let body = text.replacingOccurrences(of: #"</?[a-zA-Z][a-zA-Z0-9_-]*>"#, with: "\n", options: .regularExpression)
                .split(separator: "\n").joined(separator: "\n")
            if tag == "bash-input" { return HistoryActivity.command(body) }
            if tag == "command-message" { return .init(speaker: .user, text: body) }
            return HistoryActivity.tool(tag, detail: body)
        }
        return .init(speaker: .user, text: text)
    }

    private static func claudeImages(_ object: [String: Any]) -> [String] {
        guard object["type"] as? String == "user", let message = object["message"] as? [String: Any],
              let parts = message["content"] as? [[String: Any]] else { return [] }
        let media = parts.flatMap { part -> [[String: Any]] in
            if part["type"] as? String == "tool_result" {
                return part["content"] as? [[String: Any]] ?? []
            }
            return [part]
        }
        return media.compactMap { part in
            guard part["type"] as? String == "image", let source = part["source"] as? [String: Any],
                  source["type"] as? String == "base64", let mime = source["media_type"] as? String,
                  let data = source["data"] as? String else { return nil }
            return "data:\(mime);base64,\(data)"
        }
    }

    private static func claudeUserText(_ raw: String) -> String {
        if raw == "[Request interrupted by user]" || raw == "[Request interrupted by user for tool use]" { return "" }
        for tag in ["local-command-stdout", "local-command-stderr", "bash-stdout", "bash-stderr"]
            where raw.hasPrefix("<\(tag)>") && raw.hasSuffix("</\(tag)>") { return "" }
        if raw.hasPrefix("<command-name>") || raw.hasPrefix("<command-message>") {
            var fields = [String: String]()
            var rest = raw[...]
            while let tag = ["name", "message", "args"].first(where: { rest.hasPrefix("<command-\($0)>") }),
                  let end = rest.range(of: "</command-\(tag)>") {
                fields[tag] = rest[..<end.lowerBound].dropFirst("<command-\(tag)>".count).trimmingCharacters(in: .whitespacesAndNewlines)
                rest = rest[end.upperBound...].drop(while: \.isWhitespace)
            }
            guard rest.isEmpty else { return raw }
            let name = fields["name"] ?? "/" + (fields["message"] ?? "")
            return [name, fields["args"] ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        }
        return cleanPrompt(raw)
    }
}
