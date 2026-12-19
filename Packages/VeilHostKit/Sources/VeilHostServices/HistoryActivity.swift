import Foundation
import VeilEngine
import VeilProviders

/// Adapters select the fields that can be shown. Never replay calls or copy
/// arbitrary arguments, tool output, or private reasoning into the timeline.
enum HistoryActivity {
    typealias Object = [String: Any]

    static func object(_ value: Any?) -> Object {
        if let object = value as? Object { return object }
        guard let raw = value as? String else { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object) ?? [:]
    }

    // Titles are visible outside the thread. Handle conversational labels as
    // well as the key formats already recognized by diagnostic redaction.
    static func safePreview(_ text: String) -> String {
        ProcessDiagnostics.redact(text).replacingOccurrences(
            of: #"(?i)((?:密码|密碼|密钥|金鑰|口令|\bpassword|\bpasswd|\bapi[ _-]?key)(?:\s*[:=：]\s*|\s+|是|为|為))\S+"#,
            with: "$1[redacted]", options: .regularExpression
        )
    }

    static func command(_ value: String) -> ImportedMessage {
        let first = value.prefix(2048).prefix { !$0.isNewline }
        let safe = ProcessDiagnostics.redact(String(first))
        return .init(speaker: .command, text: safe + (first.utf8.count < value.utf8.count ? "…" : ""))
    }

    static func tool(_ name: String, detail: String = "") -> ImportedMessage {
        .init(speaker: .tool(String(name.prefix(128))), text: ProcessDiagnostics.redact(String(detail.prefix(600))))
    }

    static func card(_ kind: HistoryContent.Card, _ body: String) -> ImportedMessage {
        .init(speaker: .assistant, text: HistoryContent.card(kind, body))
    }

    static func questions(_ list: [Object]) -> ImportedMessage? {
        let prompts = list.compactMap { field -> String? in
            guard let prompt = field["question"] as? String else { return nil }
            let options = (field["options"] as? [Any] ?? []).compactMap { option -> String? in
                (option as? String) ?? (option as? Object)?["label"] as? String
            }
            return ([prompt] + options.map { "- " + $0 }).joined(separator: "\n")
        }
        return prompts.isEmpty ? nil : card(.question, prompts.joined(separator: "\n\n"))
    }

    static func answers(_ values: Object, order: [String]) -> ImportedMessage? {
        let keys = order.filter { values[$0] != nil } + values.keys.filter { !order.contains($0) }.sorted()
        let pairs = keys.compactMap { question -> ImportedMessage.Answer? in
            let value = values[question]
            let selected = (value as? Object)?["selected"] as? [String]
            let answer = value as? String ?? (value as? [String] ?? selected)?.joined(separator: ", ")
            guard let answer, !answer.isEmpty else { return nil }
            return .init(question: question, answer: answer)
        }
        guard !pairs.isEmpty else { return nil }
        return reply(pairs)
    }

    static func reply(_ pairs: [ImportedMessage.Answer]) -> ImportedMessage {
        let text = pairs.map { $0.question + "\n" + $0.answer }.joined(separator: "\n\n")
        var row = ImportedMessage(speaker: .user, text: text)
        if text.utf8.count <= 12_000 { row.answers = pairs }
        return row
    }

    static func steps(_ list: [Object]) -> ImportedMessage? {
        let lines = list.compactMap { step -> String? in
            guard let title = (step["content"] ?? step["step"] ?? step["title"]) as? String else { return nil }
            let mark = switch step["status"] as? String {
            case "completed", "done": "[x]"
            case "in_progress": "◉"
            case "skipped", "cancelled": "↷"
            default: "[ ]"
            }
            return "- \(mark) \(title)"
        }
        return lines.isEmpty ? nil : card(.steps, lines.joined(separator: "\n"))
    }

    static func call(_ name: String, args: Object) -> ImportedMessage {
        if ["Bash", "exec", "exec_command", "shell_command", "run_command"].contains(name),
           let command = (args["command"] ?? args["cmd"] ?? args["CommandLine"]) as? String, !command.isEmpty {
            return self.command(command)
        }
        if ["AskUserQuestion", "ask_user_question", "ask_question"].contains(name),
           let questions = questions(args["questions"] as? [Object] ?? []) { return questions }
        if ["TodoWrite", "todo_write", "update_plan", "update_steps"].contains(name),
           let steps = steps((args["todos"] ?? args["plan"] ?? args["steps"]) as? [Object] ?? []) { return steps }
        if ["ExitPlanMode", "exit_plan_mode"].contains(name), let plan = args["plan"] as? String, !plan.isEmpty {
            return card(.plan, plan)
        }
        return tool(name, detail: (args["file_path"] ?? args["path"] ?? args["Path"]) as? String ?? "")
    }
}
