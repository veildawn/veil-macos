import Foundation
import VeilEngine

enum CodexHistory {
    static func normalize(_ text: String, user: Bool, progress: Bool) -> ImportedMessage? {
        if !user {
            let activity = progress || text.hasPrefix("::browser-complete{")
            return ImportedMessage(speaker: activity ? .progress : .assistant, text: assistant(text))
        }
        guard let prompt = prompt(text) else { return nil }
        let row = ImportedMessage(speaker: .user, text: prompt)
        let open = "<send_user_message_question_reply>", close = "</send_user_message_question_reply>"
        if text.hasPrefix(open), text.hasSuffix(close) {
            let body = text.dropFirst(open.count).dropLast(close.count)
            if let replies = try? JSONDecoder().decode([ImportedMessage.Answer].self, from: Data(body.utf8)),
               !replies.isEmpty {
                return HistoryActivity.reply(replies)
            }
        }
        return row
    }

    private static func prompt(_ text: String) -> String? {
        guard text.contains("<") else { return text }
        for tag in ["codex_internal_context", "guardian_tool_descriptions", "subagent_notification", "external_codex_apps_open_page"] {
            if (text.hasPrefix("<\(tag)>") || text.hasPrefix("<\(tag) ")), text.hasSuffix("</\(tag)>") { return nil }
        }
        if text.hasPrefix("<in-app-browser-context"), let end = text.range(of: "</in-app-browser-context>") {
            let rest = text[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            return rest.isEmpty ? nil : rest
        }
        guard text.contains("<image ") else { return text }
        return text.replacingOccurrences(of: #"<image name=\[(Image #\d+)\](?: path="[^"\r\n]*")?>\s*</image>"#,
                                         with: "[$1]", options: .regularExpression)
    }

    private static func assistant(_ text: String) -> String {
        let open = "<proposed_plan>", close = "</proposed_plan>"
        if text.hasPrefix(open), text.hasSuffix(close) {
            let body = text.dropFirst(open.count).dropLast(close.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return HistoryContent.card(.plan, body)
        }
        guard text.contains("::") || text.contains("\u{e200}") else { return text }
        var fence: Substring?
        return text.components(separatedBy: "\n").map { line in
            let trimmed = line.drop(while: { $0.isWhitespace })
            if let marker = fence {
                if trimmed.hasPrefix(marker) { fence = nil }
                return line
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = trimmed.prefix(while: { $0 == trimmed.first })
                return line
            }
            if line.contains("\u{e200}visualize") {
                return visualization(line)
            }
            guard line.hasSuffix("}"), line.hasPrefix("::browser-complete{") || line.hasPrefix("::code-comment{") else { return line }
            let fields = attributes(line)
            guard let title = fields["title"] else { return line }
            if line.hasPrefix("::browser-complete{") { return "✓ " + title }
            let location = fields["file"].map { file in file + (fields["start"].map { ":" + $0 } ?? "") }
            let body = ["**\(title)**", fields["body"], location.map { "`\($0)`" }]
                .compactMap { $0 }.joined(separator: "\n")
            return HistoryContent.card(.note, body) + "\n"
        }.joined(separator: "\n")
    }

    private static func visualization(_ line: String) -> String {
        struct Visualization: Decodable { let path: String }
        let start = "\u{e200}visualize\u{e202}"
        guard line.hasPrefix(start), line.hasSuffix("\u{e201}"),
              let payload = try? JSONDecoder().decode(Visualization.self, from: Data(line.dropFirst(start.count).dropLast().utf8)),
              payload.path.hasPrefix("/") else { return line }
        return HistoryContent.file(payload.path)
    }

    private static func attributes(_ text: String) -> [String: String] {
        var values = [String: String]()
        for match in text.matches(of: #/([a-z]+)=("(?:[^"\\]|\\.)*"|[0-9]+)/#) {
            let raw = String(match.2)
            values[String(match.1)] = (try? JSONDecoder().decode(String.self, from: Data(raw.utf8))) ?? raw
        }
        return values
    }
}
