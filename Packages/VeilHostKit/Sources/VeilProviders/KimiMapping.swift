import Foundation
import VeilEngine
import VeilProtocol

extension KimiSession {
    static func turnOutcome(_ turn: JSONValue?) -> TurnOutcome {
        switch turn?["outcome"]?.string {
        case "cancelled", "interrupted": return .interrupted
        case "failed":
            let error = turn?["error"]
            let detail = error?["message"]?.string ?? error?.string ?? ""
            if ProviderFailureClassifier.classify(message: detail, data: error) == .rateLimited {
                return ProviderFailureClassifier.limitOutcome(detail, resetAt: RateLimitResetParser.parseResetAt(from: detail),
                                                              confirmed: error?["code"] == "quota_exhausted")
            }
            var args = ["driver": "kimi"]
            // Kimi can keep working after a filtered tool step. Use the
            // terminal error or end_reason to explain why the turn stopped.
            if error?["code"] == "provider.filtered" || turn?["end_reason"] == "filtered" {
                args["reason"] = "content_filter"
            } else if let message = error?["message"]?.string ?? error?.string {
                args["message"] = ProcessDiagnostics.summary(Data(message.utf8))
            }
            return .failed(DomainError(VPErrorCode.providerTurnFailed, args))
        default: return .completed
        }
    }

    static func toolInput(_ item: JSONValue) -> JSONValue? {
        if let input = item["input"], !input.isNull { return input }
        return item["input_text"]?.string.flatMap { try? JSONValue.parse(Data($0.utf8)) }
    }

    struct TodoUpdates {
        private var pending: [String: PlanDetails] = [:]

        mutating func receive(_ item: JSONValue, ended: Bool) -> PlanDetails? {
            guard item["type"] == "tool_call", let id = item["item_id"]?.string else { return nil }
            let previous = pending.removeValue(forKey: id)
            guard let name = item["name"]?.string, PlanMapping.isWriter(name) else { return nil }
            let input = toolInput(item)
            let plan = input == nil ? previous : PlanMapping.tool(name, input: input)
            if !ended {
                pending[id] = plan
                return nil
            }
            return item["outcome"] == "completed" ? plan : nil
        }
    }

    static func item(_ item: JSONValue, workspace: String) -> AgentItem? {
        guard let id = item["item_id"]?.string else { return nil }
        let status: ItemStatus = switch item["outcome"]?.string {
        case "failed": .failed
        case "interrupted", "cancelled": .interrupted
        case "completed": .completed
        default: .inProgress
        }
        switch item["type"]?.string {
        case "assistant_message", "thinking", "reasoning":
            return AgentItem(nativeID: id, kind: item["type"] == "assistant_message" ? .assistantMessage : .reasoning,
                             status: status, text: item["text"]?.string ?? item["thinking"]?.string)
        case "tool_call":
            let name = item["name"]?.string ?? ""
            let kind: String = switch name {
            case "Bash": "execute"
            case "Edit", "Write": "edit"
            case "Read": "read"
            default: "other"
            }
            let input = toolInput(item) ?? [:]
            let call: JSONValue = [
                "toolCallId": .string(id), "title": .string(name), "kind": .string(kind),
                "status": .string(status == .interrupted ? "cancelled" : status.rawValue),
                "rawInput": input, "rawOutput": item["output"] ?? item["error"] ?? .null,
            ]
            return ACPMapping.item(call, workspace: workspace, driver: "kimi")
        default: return nil
        }
    }

    static func interaction(_ frame: JSONValue, id: String) -> AgentRequest? {
        guard let request = frame["request"] else { return nil }
        let tool = frame["tool_call_id"]?.string
        if frame["kind"] == "question" {
            let questions = (request["questions"]?.array ?? []).compactMap { q -> QuestionRecord? in
                guard let key = q["id"]?.string, let text = q["question"]?.string else { return nil }
                let options = (q["options"]?.array ?? []).compactMap { option in
                    option["label"]?.string.map { QuestionRecord.Option(label: $0, description: option["description"]?.string) }
                }
                return QuestionRecord(id: key, header: q["header"]?.string, text: text, options: options,
                                      allowOther: q["allow_other"]?.bool ?? true, multiSelect: q["multi_select"] == true)
            }
            return AgentRequest(nativeID: id, kind: .question, nativeItemID: tool, questions: questions)
        }
        guard frame["kind"] == "approval" else { return nil }
        let display = request["tool_input_display"]
        let command = display?["command"]?.string
        return AgentRequest(nativeID: id, kind: command == nil ? .permissionApproval : .commandApproval, nativeItemID: tool,
                            command: command, cwd: display?["cwd"]?.string, reason: request["action"]?.string,
                            paths: [display?["path"]?.string].compactMap { $0 })
    }

    static func reply(_ frame: JSONValue, _ decision: RequestDecision) -> JSONValue {
        if frame["kind"] == "question" {
            guard decision.kind == .answer else { return ["kind": "question", "dismissed": true] }
            var answers = [String: JSONValue]()
            for answer in decision.answers {
                let question = frame["request"]?["questions"]?.array?.first { $0["id"]?.string == answer.questionID }
                let options = question?["options"]?.array ?? []
                let ids = answer.values.compactMap { label in options.first { $0["label"]?.string == label }?["id"] }
                if ids.isEmpty {
                    answers[answer.questionID] = ["kind": "other", "text": .string(answer.values.joined(separator: "\n"))]
                } else if question?["multi_select"] == true {
                    let other = answer.values.filter { label in !options.contains { $0["label"]?.string == label } }
                    answers[answer.questionID] = other.isEmpty ? ["kind": "multi", "option_ids": .array(ids)] :
                        ["kind": "multi_with_other", "option_ids": .array(ids), "other_text": .string(other.joined(separator: "\n"))]
                } else {
                    answers[answer.questionID] = ["kind": "single", "option_id": ids[0]]
                }
            }
            return ["kind": "question", "answers": .object(answers)]
        }
        let result: JSONValue = switch decision.kind {
        case .accept, .acceptForSession: "approved"
        case .cancel: "cancelled"
        default: "rejected"
        }
        var fields: [String: JSONValue] = ["kind": "approval", "decision": result]
        if decision.kind == .acceptForSession { fields["scope"] = "session" }
        if let feedback = decision.feedback { fields["feedback"] = .string(feedback) }
        return .object(fields)
    }
}
