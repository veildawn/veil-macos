import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

@Suite struct PlanMappingTests {
    @Test func kimiUsesFullInputAndCommitsOnlySuccessfulWrites() throws {
        var updates = KimiSession.TodoUpdates()
        let long = String(repeating: "Inspect example files ", count: 30)
        let input: JSONValue = ["todos": [
            ["title": " Inspect ", "status": "done"], ["title": .string(long), "status": "in_progress"],
            ["title": "Test", "status": "pending"], ["title": "Check"], ["title": "Review"], ["title": "Finish"]
        ]]
        let start: JSONValue = ["type": "tool_call", "name": "TodoList", "item_id": "a", "input": input]
        let end: JSONValue = ["type": "tool_call", "name": "TodoList", "item_id": "a", "outcome": "completed"]
        #expect(updates.receive(start, ended: false) == nil)
        let finished = updates.receive(end, ended: true)
        let plan = try #require(finished)
        #expect(plan.steps.map(\.status) == [.completed, .inProgress, .pending, .pending, .pending, .pending])
        #expect(plan.steps.map(\.text) == ["Inspect", String(long.dropLast()), "Test", "Check", "Review", "Finish"])
        #expect(updates.receive(end, ended: true) == nil)
        let raw = String(decoding: try input.serialized(), as: UTF8.self)
        let encoded: JSONValue = ["type": "tool_call", "name": "TodoList", "item_id": "b", "outcome": "completed",
                                  "input": .null, "input_text": .string(raw)]
        #expect(updates.receive(encoded, ended: true) == plan)
        for outcome: JSONValue in ["failed", "cancelled", "interrupted"] {
            let failed: JSONValue = ["type": "tool_call", "name": "TodoList", "item_id": "a", "outcome": outcome, "input": input]
            #expect(updates.receive(failed, ended: true) == nil)
        }
    }

    @Test func clearRequiresAnExplicitEmptyList() {
        #expect(PlanMapping.tool("TodoList", input: ["todos": []]) == .init(steps: []))
        #expect(PlanMapping.tool("TodoList", input: [:]) == nil)
        #expect(PlanMapping.tool("TodoWrite", input: ["todos": [["title": "  "]]]) == nil)
        #expect(PlanMapping.tool("TodoWrite", input: ["todos": "bad"]) == nil)
        #expect(PlanMapping.tool("mcp__sample__TodoWrite", input: ["todos": []]) == nil)
        #expect(PlanMapping.tool("Task", input: ["todos": []]) == nil)
        #expect(PlanMapping.tool("update_plan", input: ["plan": [["step": "Check", "status": "inProgress"]]]) ==
                PlanDetails(steps: [.init(text: "Check", status: .inProgress)]))
    }

    @Test func claudePublishesOnlySuccessfulParentWrites() async {
        let (input, output) = AsyncStream<Data>.makeStream()
        defer { output.finish() }
        let instance = InstanceID.make()
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/work",
                                     selection: ModelSelection(instance: instance), runtimeMode: .supervised, environment: [:])
        let session = ClaudeSession(connection: ClaudeConnection(input: input, writer: { _ in true }),
                                    process: nil, nativeID: "session", request: request)
        session.state.withLock { $0.turn = "turn" }
        for id: JSONValue in ["failed", "mcp", "child", "native"] {
            let parent: JSONValue = id == "child" ? "parent" : .null
            let block: JSONValue = ["type": "tool_use", "name": "TodoWrite", "id": id,
                                    "input": ["todos": [["content": id, "status": "completed"]]]]
            session.handle(["type": "assistant", "parent_tool_use_id": parent, "message": ["content": [block]],
                            "tool_use_meta": id == "mcp" ? ["server_display_name": "Example"] : .null])
            session.handle(["type": "user", "parent_tool_use_id": parent, "message": ["content": [
                ["type": "tool_result", "tool_use_id": id, "is_error": .bool(id == "failed")],
            ]]])
        }
        await session.close()
        var plans: [PlanDetails] = []
        for await event in session.events {
            if case let .planUpdated(plan) = event.event { plans.append(plan) }
        }
        #expect(plans == [PlanDetails(steps: [.init(text: "native", status: .completed)])])
    }

    @Test func claudeTasksUseAssignedIDsAndRetainOtherSteps() {
        var tasks = ClaudeTasks()
        _ = tasks.apply(name: "TaskCreate", input: ["subject": "One"], result: ["task": ["id": "5"]], text: nil)
        _ = tasks.apply(name: "TaskCreate", input: ["subject": "Two"], result: nil, text: "Task #8 created successfully: Two")
        let update = tasks.apply(name: "TaskUpdate", input: ["taskId": "8", "status": "in_progress"], result: nil, text: nil)
        #expect(update?.steps == [.init(text: "One", status: .pending), .init(text: "Two", status: .inProgress)])
        let remove = tasks.apply(name: "TaskUpdate", input: ["taskId": "5", "status": "deleted"], result: nil, text: nil)
        #expect(remove?.steps == [.init(text: "Two", status: .inProgress)])
        let list = tasks.apply(name: "TaskList", input: [:], result: ["tasks": [["id": "8", "subject": "Two", "status": "completed"]]], text: nil)
        #expect(list?.steps == [.init(text: "Two", status: .completed)])
    }

    @Test func privateChecklistNamesCannotOverrideAnotherProfile() {
        let call: JSONValue = ["_meta": ["x.ai/tool": ["name": "TodoWrite"], "kiro": ["toolId": "todo_list"]]]
        #expect(ACPProfile.grok.extensions.checklist.writerName(call, id: "1") == "TodoWrite")
        #expect(ACPProfile.kiro.extensions.checklist.writerName(call, id: "1") == "todo_list")
        #expect(ACPProfile.workbuddy.extensions.checklist.writerName(call, id: "1") == nil)
    }

    @Test func kiroTracksChangesAcrossCalls() {
        var tasks = KiroTasks()
        func apply(_ input: JSONValue) -> PlanDetails? {
            tasks.apply(input, call: [:])
        }
        _ = apply(["command": "create", "tasks": [["task_description": "A"], ["task_description": "B"]]])
        _ = apply(["command": "remove", "remove_task_ids": ["1"]])
        _ = apply(["command": "add", "new_tasks": [["task_description": "C"]]])
        let changed = apply(["command": "complete", "completed_task_ids": ["2"]])
        #expect(changed?.steps == [.init(text: "B", status: .completed), .init(text: "C", status: .pending)])
        let listed = tasks.apply(["command": "list"], call: ["rawOutput": "Progress: 1/2 tasks completed\n[x] #8. A\n[ ] (NEXT) #9. B"])
        #expect(listed?.steps == [.init(text: "A", status: .completed), .init(text: "B", status: .inProgress)])
    }

    @Test func kiroAppliesEachAddOnceAndKeepsIDsAcrossTurns() throws {
        var updates = ACPPlans()
        func receive(_ id: String, _ input: JSONValue) throws -> PlanDetails? {
            let call: JSONValue = ["toolCallId": .string(id), "title": "Checklist", "status": "completed",
                                   "_meta": ["kiro": ["toolId": "todo_list"]], "rawInput": input]
            let item = try #require(ACPMapping.item(call, workspace: "/work", profile: .kiro))
            return updates.tool(call, item: item, format: .incrementalTasks).plan
        }
        _ = try receive("a", ["command": "create", "tasks": [["task_description": "A"]]])
        let add: JSONValue = ["command": "add", "new_tasks": [["task_description": "B"]]]
        _ = try receive("b", add)
        #expect(try receive("b", add) == nil)
        updates.endTurn()
        let plan = try receive("c", ["command": "complete", "completed_task_ids": ["2"]])
        #expect(plan?.steps == [.init(text: "A", status: .pending), .init(text: "B", status: .completed)])
    }

    @Test func zcodeUsesStreamedInputForSuccessfulResultsAndBatches() {
        let source = ZCodeEvents()
        var plans: [PlanDetails] = []
        func send(_ type: JSONValue, _ payload: JSONValue) {
            source.handle(["type": type, "turnId": "turn", "payload": payload], instance: InstanceID("example"), model: nil) { event in
                if case let .planUpdated(plan) = event.event { plans.append(plan) }
            }
        }
        send("turn.started", [:])
        for id: JSONValue in ["failed", "single", "batch"] {
            send("model.streaming", ["kind": "tool_call", "toolCallId": id, "toolName": "TodoWrite",
                                     "input": ["todos": [["content": id, "status": "in_progress"]]]])
            send("tool.updated", ["kind": "started", "toolCallId": id])
        }
        send("tool.updated", ["kind": "result", "toolCallId": "failed", "result": ["success": false]])
        send("tool.updated", ["kind": "result", "toolCallId": "single", "result": ["success": true]])
        send("tool.updated", ["kind": "batch", "toolCallIds": ["failed", "single", "batch"]])
        #expect(plans.map(\.steps) == [[.init(text: "single", status: .inProgress)], [.init(text: "batch", status: .inProgress)]])
    }
}
