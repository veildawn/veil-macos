import Foundation
import VeilEngine
import VeilProtocol

extension HistoryImporter {
    /// Every entry, even an ignored tool result, can link two parts of the active branch.
    private struct PiEntry {
        let parent: Int?
        let rows: [ImportedMessage]
    }

    static func parsePi(path: String, modifiedAt: Date) -> HistorySessionCandidate? {
        var sessionID: String?
        var cwd: String?
        var title: String?
        var linear = false
        var incomplete = false
        var malformed = false
        var entries = [PiEntry]()
        var indices = [String: Int]()
        do {
            try records(path, incomplete: &malformed) { object, kind, number, _ in
                if number == 1, kind == "session" {
                    sessionID = object["id"] as? String
                    cwd = object["cwd"] as? String
                    linear = (object["version"] as? Int ?? 1) == 1
                    return
                }
                guard sessionID != nil else { return }
                if kind == "session_info" {
                    title = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let parent: Int?
                if linear {
                    parent = entries.indices.last
                } else {
                    guard let id = object["id"] as? String, !id.isEmpty, indices[id] == nil else {
                        incomplete = true
                        return
                    }
                    if let previous = object["parentId"] as? String {
                        parent = indices[previous]
                        if parent == nil { incomplete = true }
                    } else {
                        parent = nil
                    }
                    indices[id] = entries.count
                }
                let rows = kind == "message" ? piMessages(object) : []
                entries.append(PiEntry(parent: parent, rows: rows))
            }
        } catch { return nil }
        guard let sessionID, !sessionID.isEmpty, let cwd, cwd.hasPrefix("/") else { return nil }
        var branch = [Int]()
        var current = entries.indices.last
        while let index = current {
            branch.append(index)
            current = entries[index].parent
        }
        let messages = branch.reversed().flatMap { entries[$0].rows }
        guard let prompt = messages.first(where: { $0.speaker == .user }) else { return nil }
        let name = title.flatMap { $0.isEmpty ? nil : $0 } ?? piTitle(prompt.text)
        return HistorySessionCandidate(
            source: .piCLI, sessionID: sessionID, filePath: path, projectPath: cwd,
            title: String(name.prefix(120)), updatedAt: modifiedAt, messageCount: messages.count,
            messages: messages, nativeID: true, incomplete: incomplete || malformed || messages.count > 60_000
        )
    }

    private static func piMessages(_ object: [String: Any]) -> [ImportedMessage] {
        guard let message = object["message"] as? [String: Any], let role = message["role"] as? String,
              role == "user" || role == "assistant" else { return [] }
        let parts = message["content"] as? [[String: Any]] ?? []
        let calls = role == "assistant" ? parts.filter { $0["type"] as? String == "toolCall" } : []
        let date = timestamp(object)
        var rows = [ImportedMessage]()
        let text = historyText(message["content"])
        if !text.isEmpty {
            let speaker: ImportedMessage.Speaker = role == "user" ? .user : (calls.isEmpty ? .assistant : .progress)
            rows.append(ImportedMessage(speaker: speaker, text: text).dated(date))
        }
        for call in calls {
            guard let name = call["name"] as? String else { continue }
            let args = HistoryActivity.object(call["arguments"])
            rows.append(HistoryActivity.call(name == "bash" ? "Bash" : name, args: args).dated(date))
        }
        return rows
    }

    // Keep the original request intact in the transcript. Skip expanded file and skill bodies in titles.
    private static func piTitle(_ text: String) -> String {
        var request = text[...]
        while request.hasPrefix("<file name=\"/"), let end = request.range(of: "</file>\n") {
            request = request[end.upperBound...]
        }
        if request.hasPrefix("<skill name=\""), let end = request.range(of: "\n</skill>") {
            let name = request.dropFirst("<skill name=\"".count).prefix { $0 != "\"" }
            request = request[end.upperBound...]
            if request.allSatisfy(\.isWhitespace) { return "/skill:\(name)" }
        }
        return request.split(whereSeparator: \.isNewline).first.map(String.init) ?? String(text.prefix(120))
    }
}
