import Foundation
import VeilEngine

/// Decode the original provider payload before tool summaries truncate long lists.
enum PlanMapping {
    static func status(_ value: JSONValue?) -> PlanStepStatus {
        switch value?.string?.lowercased() {
        case "completed", "done": .completed
        case "in_progress", "inprogress", "in-progress": .inProgress
        default: .pending
        }
    }

    static func title(_ entry: JSONValue) -> String? {
        for key in ["content", "step", "title", "subject", "task_description", "activeForm"] {
            if let text = entry[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    /// An explicit empty array clears the panel. Missing or unusable input must
    /// leave the last valid snapshot intact.
    static func snapshot(_ entries: JSONValue?, explanation: String? = nil) -> PlanDetails? {
        guard let list = entries?.array else { return nil }
        let steps = list.compactMap { entry -> PlanDetails.Step? in
            guard let text = title(entry) else { return nil }
            return .init(text: text, status: status(entry["status"]))
        }
        guard list.isEmpty || !steps.isEmpty else { return nil }
        return PlanDetails(explanation: explanation, steps: steps)
    }

    static func isWriter(_ name: String) -> Bool {
        switch name.lowercased() {
        case "todolist", "todo_list", "todowrite", "todo_write", "write_todos", "update_todos", "update_plan", "update_steps": true
        default: false
        }
    }

    static func tool(_ name: String, input: JSONValue?) -> PlanDetails? {
        guard isWriter(name), let input else { return nil }
        let value = input.string.flatMap { try? JSONValue.parse(Data($0.utf8)) } ?? input
        return snapshot(value["todos"] ?? value["plan"] ?? value["steps"], explanation: value["explanation"]?.string)
    }
}

/// Some transports publish both the tool call and a native plan for the same
/// change. Prefer native snapshots once the turn has supplied one.
struct TurnPlans: Sendable {
    private var native = false
    private var latest: PlanDetails?

    mutating func update(_ plan: PlanDetails, fromTool: Bool = false) -> Bool {
        if fromTool && native { return false }
        if !fromTool { native = true }
        guard latest != plan else { return false }
        latest = plan
        return true
    }
}
