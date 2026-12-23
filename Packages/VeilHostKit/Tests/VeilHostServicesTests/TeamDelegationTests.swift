import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

extension TeamEndToEndTests {
    @Test(arguments: [true, false])
    func humanCanReviewGroupDeliveryWhileLeadIsWaitingOrLimited(limited: Bool) async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let leader = ReplayScript(turns: [
            [.tool(id: "job", name: "veil_delegate_task", arguments: #"{"task":"Write a note","member":"Bee"}"#)],
            limited ? [.limit] : [.question(id: "hold", text: "Continue?", options: ["Yes"])],
        ])
        let worker = ReplayScript(turns: [[.writeFile(id: "note", path: "note.txt", content: "Example", approval: false)]])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: leader), TeamRecordingDriver(kind: "other", script: worker))
        let rig = try await start(fixture, agents)
        let client = rig.client
        defer { client.close(); Task { await rig.host.shutdown() } }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let bee = try await member(client, name: "Bee", duty: "", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: bee, opening: "Write a note")
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = chat.threadID })
        _ = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { model in
            limited ? model.turns.values.contains { $0.status == .limited } : model.openRequests.contains { $0.kind == .question }
        })
        let context = rig.host.context
        let task = try #require(await context.processor.read { $0.tasks.values.first { $0.isDelegatedSubtask } })
        #expect(limited ? task.stage == .awaitingReview : task.substate == .leadReview)
        let delivery = try #require(task.currentDelivery)
        let path = try #require(task.workspacePath)
        let request = VPTaskReviewRequest.with {
            $0.taskID = task.id.rawValue
            $0.deliveryID = delivery.id.rawValue
            $0.verdict = .accepted
        }
        // A temporarily inaccessible worktree must produce a workspace error, never a verdict.
        if limited {
            try FileManager.default.moveItem(atPath: path, toPath: path + "-offline")
            do {
                let _: VPTaskReviewResponse = try await client.call(.taskReview, request)
                Issue.record("Unexpected acceptance without a worktree")
            } catch let err as VPRemoteError {
                #expect(err.error.code == VPErrorCode.workspaceFileNotFound)
            }
            try FileManager.default.moveItem(atPath: path + "-offline", toPath: path)
        }
        let extra = path + "/extra.txt"
        try "drift".write(toFile: extra, atomically: true, encoding: .utf8)
        do {
            let _: VPTaskReviewResponse = try await client.call(.taskReview, request)
            Issue.record("Unexpected acceptance of changed worktree")
        } catch let err as VPRemoteError {
            #expect(err.error.code == VPErrorCode.taskDeliveryStale)
        }
        try FileManager.default.removeItem(atPath: extra)
        let accepted: VPTaskReviewResponse = try await client.call(.taskReview, request)
        #expect(accepted.task.summary.stage == .done)
        #expect(accepted.task.summary.substate == .accepted)
        #expect(accepted.task.summary.integration == .unmerged)
        #expect(try context.store.task(task.id)?.leadReview == nil)
        #expect(agents.fox.spoken.count == 2)
        #expect(!FileManager.default.fileExists(atPath: repo + "/note.txt"))
    }

    @Test func groupLeadCanReviewOnlyTheCurrentDeliveryWithoutApplyingIt() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let leader = ReplayScript(turns: [
            [.tool(id: "job", name: "veil_delegate_task", arguments: #"{"task":"Write a note","member":"Bee"}"#)],
            [.question(id: "hold", text: "Hold review open", options: ["Continue"])],
        ])
        let worker = ReplayScript(turns: [
            [.writeFile(id: "note", path: "note.txt", content: "Example", approval: false)],
        ])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: leader), TeamRecordingDriver(kind: "other", script: worker))
        let rig = try await start(fixture, agents)
        let client = rig.client
        defer { client.close(); Task { await rig.host.shutdown() } }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let bee = try await member(client, name: "Bee", duty: "", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: bee, opening: "Write a note")
        let context = rig.host.context
        let parent = try #require(ThreadID(validating: chat.threadID))
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = chat.threadID })
        _ = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.openRequests.contains { $0.kind == .question } })
        let task = try #require(await context.processor.read { $0.tasks.values.first { $0.leadReview?.chatID == parent } })
        #expect(task.stage == .inProgress)
        #expect(task.substate == .leadReview)
        let delivery = try #require(task.currentDelivery)
        let review = try #require(task.leadReview?.turnID)
        let session = try #require(await context.processor.read { $0.turns[review]?.sessionID })
        let prompt = try #require(agents.fox.spoken.last?.message)
        #expect(prompt.contains(delivery.id.rawValue))
        #expect(prompt.contains(#""verdict":"accepted""#))
        #expect(prompt.contains("changes_requested"))
        #expect(prompt.contains(#""comment""#))
        #expect(prompt.contains("complete the authorized local merge yourself"))
        #expect(prompt.contains("Task branch: veil/"))
        #expect(agents.fox.opened.first?.tools.contains("veil_task_review") == true)
        let server = try #require(context.mcp)
        let endpoint = server.issue(for: parent, sessionID: session, scope: .init(.chat(.group), canDelegate: true))
        defer { server.revoke(endpoint.token) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let network = URLSession(configuration: configuration)
        defer { network.invalidateAndCancel() }
        func call(_ name: String, _ args: JSONValue) async throws -> JSONValue {
            var request = URLRequest(url: try #require(URL(string: endpoint.url)))
            request.httpMethod = "POST"
            request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let rpc: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                  "params": ["name": .string(name), "arguments": args]]
            request.httpBody = try rpc.serialized()
            let (data, _) = try await network.data(for: request)
            let reply = try JSONValue.parse(data)
            let text = try #require(reply["result"]?["content"]?.array?.first?["text"]?.string)
            return try JSONValue.parse(Data(text.utf8))
        }
        func status() async throws -> JSONValue {
            let result = try await call("veil_task_status", [:])
            return try #require(result["children"]?.array?.first)
        }
        let row = try await status()
        #expect(row["status"]?.string == "idle")
        #expect(row["task_substate"]?.string == "leadReview")
        #expect(row["review_assigned_to_this_turn"]?.bool == true)
        #expect(row["delivery_id"]?.string == delivery.id.rawValue)
        let invalid = try await call("veil_task_review", ["task_id": .string(task.id.rawValue), "verdict": "accepted"])
        #expect(invalid["error"]?.string == "invalid_review")
        #expect(invalid["inputSchema"]?["required"]?.array?.compactMap(\.string) == ["task_id", "delivery_id", "verdict", "comment"])
        func accept(_ id: TaskDeliveryID) async throws -> JSONValue {
            try await call("veil_task_review", ["task_id": .string(task.id.rawValue), "delivery_id": .string(id.rawValue),
                                               "verdict": "accepted", "comment": "Note checked"])
        }
        #expect(try await accept(.make())["ok"] != true)
        #expect(try await accept(delivery.id)["ok"] == true)
        let after = try await status()
        #expect(after["task_stage"]?.string == "done")
        #expect(after["task_substate"]?.string == "accepted")
        #expect(after["review_assigned_to_this_turn"]?.bool == false)
        let done = try #require(try context.store.task(task.id))
        #expect(done.substate == .accepted)
        #expect(done.latestReview?.comment == "Note checked")
        #expect(done.integration == .unmerged)
        #expect(!FileManager.default.fileExists(atPath: repo + "/note.txt"))
    }

    /// MA-31/53. Some clients pass the thread ID returned by delegation to
    /// the task-board waiter. The host already owns the single return.
    @Test(arguments: [false, true])
    func waitingForADelegatedThreadDoesNotArmASecondReturn(explicitLimit: Bool) async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let leader = ReplayScript(turns: [
            [.tool(id: "job", name: "veil_delegate_task", arguments: #"{"task":"Check","member":"Bee"}"#),
             .question(id: "hold", text: "Continue?", options: ["Yes"])],
            [.message(id: "report", text: "Reviewed.")],
        ])
        let worker = ReplayScript(turns: [[.command(id: "test", command: "make test", approval: true, exitCode: 0, output: "")]])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: leader), TeamRecordingDriver(kind: "other", script: worker))
        let rig = try await start(fixture, agents)
        let client = rig.client
        defer { client.close(); Task { await rig.host.shutdown() } }
        let repo = try await fixture.repository()
        if explicitLimit {
            let folder = URL(fileURLWithPath: repo).appendingPathComponent(".veil")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let config = #"{"maxTokens":200000,"maxSeconds":1800}"#
            try config.write(to: folder.appendingPathComponent("orchestrator.json"), atomically: true, encoding: .utf8)
        }
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let bee = try await member(client, name: "Bee", duty: "", handbook: "", instance: rig.instances[1], ceiling: .supervised)
        let chat = try await group(client, project: project.projectID, fox: fox, tester: bee, opening: "Review")
        let subscribe = { client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = chat.threadID }) }
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let waiting = try await follow(subscribe().items, into: ThreadModel(), apply: apply, until: { $0.openRequests.count == 2 })
        let question = try #require(waiting.openRequests.first { $0.kind == .question })
        let approval = try #require(waiting.openRequests.first { $0.kind == .commandApproval })
        let child = try #require(ThreadID(validating: approval.threadID))
        let parent = try #require(ThreadID(validating: chat.threadID))
        let source = try #require(TurnID(validating: chat.turnID))
        let context = rig.host.context
        let job = try #require(await context.processor.read { $0.threads[child]?.delegation })
        #expect(job.excludesCacheReads == !explicitLimit)
        let later = Date().addingTimeInterval(1_801)
        let due = await context.processor.read { $0.delegationDue(at: later) }
        #expect(due == explicitLimit)
        let tasks: VPDelegationList = try await client.call(.delegationList, VPDelegationListRequest.with { $0.threadID = chat.threadID })
        let task = try #require(tasks.children.first)
        #expect(task.status == .waitingApproval)
        #expect(TeamPlan.taskColumn(of: task) == .needsYou)
        #expect(TeamPlan.requestingTaskMember(approval, in: chat.threadID, threads: [task.id: task]) == bee.id)

        let server = try #require(context.mcp)
        let session = try #require(await context.processor.read { $0.turns[source]?.sessionID })
        let endpoint = server.issue(for: parent, sessionID: session, scope: .init(.chat(.group), canDelegate: true))
        defer { server.revoke(endpoint.token) }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let network = URLSession(configuration: config)
        defer { network.invalidateAndCancel() }
        func waitFor(_ id: String) async throws -> JSONValue {
            var request = URLRequest(url: try #require(URL(string: endpoint.url)))
            request.httpMethod = "POST"
            request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let args: JSONValue = ["kind": "task", "task_id": .string(id), "timeout_seconds": 120]
            let rpc: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                  "params": ["name": "veil_wait_start", "arguments": args]]
            request.httpBody = try rpc.serialized()
            let (data, _) = try await network.data(for: request)
            let reply = try JSONValue.parse(data)
            let text = try #require(reply["result"]?["content"]?.array?.first?["text"]?.string)
            return try JSONValue.parse(Data(text.utf8))
        }
        let response = try await waitFor(child.rawValue)
        #expect(response["ok"] == true)
        #expect(response["armed"] == false)
        #expect(response["automatic_return"] == true)
        #expect(try await waitFor(parent.rawValue)["error"]?.string == VPErrorCode.taskNotFound)
        #expect(await context.waitManager.list(threadID: chat.threadID, all: true).isEmpty)
        let boardItem = try await context.workBoard.create(title: "Check", projectID: project.projectID)
        let boardWait = try await waitFor(boardItem.id)
        #expect(boardWait["armed"] == true)
        let waitID = try #require(boardWait["job"]?["id"]?.string)
        let active: VPWaitListResponse = try await client.call(.waitList, VPWaitListRequest())
        #expect(active.jobs.contains { $0.id == waitID })
        let cancelRequest = VPWaitCancelRequest.with { $0.jobID = waitID }
        let cancelled: VPWaitCancelResponse = try await client.call(.waitCancel, cancelRequest)
        #expect(cancelled.cancelled)
        let remaining: VPWaitListResponse = try await client.call(.waitList, VPWaitListRequest())
        #expect(!remaining.jobs.contains { $0.id == waitID })
        let repeated: VPWaitCancelResponse = try await client.call(.waitCancel, cancelRequest)
        #expect(!repeated.cancelled)

        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = question.id
            $0.decision.kind = .answer
            $0.decision.answers = [.with { $0.questionID = "hold"; $0.values = ["Yes"] }]
        })
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = approval.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        let done = try await follow(subscribe().items, into: ThreadModel(), apply: apply, until: {
            $0.turns.values.contains { $0.cause.kind == .delegationReturn && $0.status == .completed }
        })
        #expect(done.turns.values.filter { $0.cause.kind == .delegationReturn }.map(\.memberID) == [fox.id])
        #expect(agents.fox.spoken.count == 2)
    }
}
