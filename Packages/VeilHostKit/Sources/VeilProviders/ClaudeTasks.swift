import Foundation
import VeilEngine

/// TaskCreate and TaskUpdate mutate a session list. Only use successful tool
/// results, and correlate by the provider's ID, never by subject or position.
struct ClaudeTasks: Sendable {
    private var tasks: [(id: String, step: PlanDetails.Step)] = []

    mutating func apply(name: String, input: JSONValue, result: JSONValue?, text: String?) -> PlanDetails? {
        guard result?["success"] != false else { return nil }
        switch name {
        case "TaskCreate":
            let task = result?["task"]
            let created = text?.prefixMatch(of: /^Task #(\d+) created successfully/)
            guard let id = task?["id"]?.idString ?? result?["taskId"]?.idString ?? created.map({ String($0.1) }),
                  let subject = task.flatMap(PlanMapping.title) ?? PlanMapping.title(input) else { return nil }
            tasks.removeAll { $0.id == id }
            tasks.append((id, .init(text: subject, status: PlanMapping.status(task?["status"]))))
        case "TaskUpdate":
            guard let id = input["taskId"]?.idString, let index = tasks.firstIndex(where: { $0.id == id }) else { return nil }
            if input["status"] == "deleted" {
                tasks.remove(at: index)
            } else {
                if let subject = input["subject"]?.string, !subject.isEmpty { tasks[index].step.text = subject }
                if let status = input["status"] { tasks[index].step.status = PlanMapping.status(status) }
            }
        case "TaskList":
            guard let entries = result?["tasks"]?.array ?? result?.array else { return nil }
            let list = entries.compactMap { entry -> (String, PlanDetails.Step)? in
                guard let id = entry["id"]?.idString, let text = PlanMapping.title(entry) else { return nil }
                return (id, .init(text: text, status: PlanMapping.status(entry["status"])))
            }
            guard list.count == entries.count else { return nil }
            tasks = list
        default: return PlanMapping.tool(name, input: input)
        }
        return PlanDetails(steps: tasks.map(\.step))
    }
}
