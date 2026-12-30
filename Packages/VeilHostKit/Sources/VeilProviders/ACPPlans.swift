import Foundation
import VeilEngine

/// ACP clients may send a friendly title on the final frame. Remember the
/// original tool identity and read the merged arguments only on success.
struct ACPPlans: Sendable {
    private var plans = TurnPlans()
    private var writers: [String: String] = [:]
    private var applied: Set<String> = []
    private var tasks = KiroTasks()
    private var workBuddy = WorkBuddyTasks()

    mutating func endTurn() {
        writers.removeAll()
        applied.removeAll()
        plans = TurnPlans()
    }

    mutating func native(_ entries: JSONValue?) -> PlanDetails? {
        guard let plan = PlanMapping.snapshot(entries), plans.update(plan) else { return nil }
        return plan
    }

    mutating func tool(_ call: JSONValue, item: AgentItem, format: ACPExtensions.Checklist) -> (plan: PlanDetails?, suppress: Bool) {
        let id = item.nativeID
        guard item.toolCall?.server == nil, ACPToolMetadata.mcpServerName(call) == nil,
              !id.hasPrefix("mcp_call_tool:") else { return (nil, false) }
        if format == .workBuddy, let name = WorkBuddyTasks.writer(call) {
            if item.status == .inProgress || applied.contains(id) { return (nil, true) }
            guard item.status == .completed, let plan = workBuddy.apply(name, call: call) else { return (nil, false) }
            applied.insert(id)
            return (plans.update(plan, fromTool: true) ? plan : nil, true)
        }
        let nativeName = format.writerName(call, id: id)
        let name = writers[id] ?? nativeName ?? call["name"]?.string ?? call["title"]?.string ?? ""
        let input = call["rawInput"] ?? call["args"]
        // agy also sends a standalone status-less call and expects the
        // checklist itself to replace the generic tool row.
        let steps = format == .standaloneSteps && name == "Run update_steps"
        let incremental = format == .incrementalTasks && ["task", "todo_list"].contains(name) && input?["command"] != nil
        guard steps || incremental || PlanMapping.isWriter(name),
              ACPMapping.mcpToolTarget(call) == nil else { return (nil, false) }
        writers[id] = name
        guard item.status == .completed || (steps && call["status"] == nil),
              !applied.contains(id) else { return (nil, steps) }
        let plan: PlanDetails?
        if incremental, let input {
            plan = tasks.apply(input, call: call)
        } else {
            plan = PlanMapping.tool(steps ? "update_steps" : name, input: input)
        }
        guard let plan else { return (nil, steps) }
        applied.insert(id)
        return (plans.update(plan, fromTool: true) ? plan : nil, steps)
    }
}
