import Foundation
import os
import Testing
import VeilEngine
@testable import VeilProviders

@Suite struct NativeSubagentTests {
    @Test func minimaxTaskCanStartWithoutOutputAndFinishWithNestedDetails() {
        var children = MinimaxChildren()
        let start = children.toolCall(call: [
            "name": "task", "toolCallId": "a", "status": "in_progress",
            "rawInput": ["description": "Review changes"]
        ], turn: "turn", activeTurn: "turn")
        #expect(start.handled)
        #expect(start.changes.first?.kind == .started)
        let finish = children.toolCall(call: [
            "name": "task", "toolCallId": "a", "status": "completed",
            "rawOutput": ["details": ["status": "failed"]]
        ], turn: "turn", activeTurn: "turn")
        #expect(finish.changes.first?.kind == .completed)
        #expect(finish.changes.first?.item.status == .failed)
    }

    @Test func interleavedKiroWorkStaysWithItsOwnLaunch() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s"],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID.make()
        let selection = ModelSelection(instance: instance)
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                     selection: selection, runtimeMode: .supervised, environment: [:])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .kiro, request: request)
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .supervised))
        let sent = await server.waitForRequests(3)
        #expect(sent.last?["method"] == "session/prompt")
        for id: JSONValue in ["a", "b"] {
            server.update(["sessionUpdate": "tool_call", "toolCallId": id, "title": "Sub-agent execution", "kind": "other",
                           "status": "in_progress", "_meta": ["kiro": ["kind": "agent-subtask", "agentSubtaskId": id]],
                           "rawInput": ["name": "reviewer", "prompt": id]], session: "s")
        }
        func chunk(_ kind: String, _ text: String, _ task: JSONValue? = nil) {
            var fields: [String: JSONValue] = ["sessionUpdate": .string(kind), "content": ["type": "text", "text": .string(text)]]
            if let task { fields["_meta"] = ["kiro": ["agentSubtaskId": task]] }
            server.update(.object(fields), session: "s")
        }
        chunk("agent_message_chunk", "par")
        chunk("agent_thought_chunk", "nested", "b")
        chunk("agent_message_chunk", "child text", "a")
        server.update(["sessionUpdate": "tool_call", "toolCallId": "read", "title": "Read File", "kind": "read",
                       "_meta": ["kiro": ["agentSubtaskId": "b"]]], session: "s")
        chunk("agent_message_chunk", "ent")
        server.update(["sessionUpdate": "tool_call_update", "toolCallId": "b", "status": "failed", "rawOutput": "failure"], session: "s")
        chunk("agent_message_chunk", "late", "b")
        chunk("agent_message_chunk", "orphan", "unknown")
        server.update(["sessionUpdate": "tool_call_update", "toolCallId": "a", "status": "completed", "rawOutput": "done"], session: "s")
        server.update(["sessionUpdate": "plan", "entries": []], session: "s")
        var changes: [String: [AgentItem]] = [:]
        var messages: [String: String] = [:]
        for await event in session.events {
            switch event.event {
            case let .textDelta(id, kind, text):
                #expect(kind == .assistantMessage)
                messages[id, default: ""] += text
            case let .itemStarted(item), let .itemUpdated(item), let .itemCompleted(item):
                #expect(event.nativeTurnID == "turn-1")
                if item.kind != .assistantMessage {
                    changes[item.nativeID, default: []].append(item)
                }
            case .turnCompleted: Issue.record("Child ended the parent")
            default: break
            }
            if case .planUpdated = event.event { break }
        }
        #expect(Array(messages.values) == ["parent"])
        #expect(Set(changes.keys) == ["a", "b"])
        #expect(changes["a"]?.map(\.status) == [.inProgress, .inProgress, .completed])
        #expect(changes["b"]?.map(\.status) == [.inProgress, .inProgress, .failed])
        let a = try #require(changes["a"]?.last?.toolCall)
        let b = try #require(changes["b"]?.last?.toolCall)
        #expect(a.subagent?.driver == "kiro" && a.subagent?.name == "reviewer")
        #expect(a.argumentsSummary == "a" && a.resultSummary == "done" && a.subagent?.progress == "child text")
        #expect(b.subagent?.toolCount == 1 && b.subagent?.progress == "Read File" && b.resultSummary == "failure")
        #expect(changes["a"]?.flatMap(\.subagentContext) == [
            .init(.task, "a"), .init(.message, "child text", ordinal: 1), .init(.result, "done")
        ])
        #expect(changes["b"]?.flatMap(\.subagentContext) == [
            .init(.task, "b"), .init(.action, "Read File", ordinal: 1), .init(.result, "failure")
        ])
        await session.close()
        server.finish()
    }

    @Test func fullContextIsSeparateFromPreviewsAndStreamingWritesAreNotReplayed() throws {
        var children = AgentTools()
        let task = String(repeating: "review", count: 1000)
        let start = children.start(id: "a", tool: "Agent", input: ["description": "short", "prompt": .string(task)], driver: "claude")
        #expect(start.subagentContext == [.init(.task, task)])
        #expect(start.toolCall?.argumentsSummary?.utf8.count == 512)
        for (index, text) in ["hel", "lo"].enumerated() {
            let frame: JSONValue = ["parent_tool_use_id": "a", "event": ["delta": ["text": .string(text)]]]
            let update = children.claude(frame)
            let item = try #require(update)
            #expect(item.subagentContext == [.init(.message, text, ordinal: 1, append: index == 1)])
        }
        let confirmed = children.claude(["parent_tool_use_id": "a", "message": ["content": [["type": "text", "text": "hello"]]]])
        #expect(confirmed?.subagentContext == [.init(.message, "hello", ordinal: 1)])
        let result = children.result(id: "a", text: task, failed: false, background: false)
        #expect(result?.subagentContext == [.init(.result, task)])
        #expect(result?.toolCall?.subagent?.stepCount == 1)
    }

    @Test func acpLaunchMetadataSurvivesPartialUpdates() throws {
        for (format, driver, name) in [(ACPSubagentFormat.kimi, "kimi", "Agent"), (.antigravity, "antigravity", "Run invoke_subagent")] {
            var children = ACPChildren()
            let input: JSONValue = format == .kimi ? ["description": "check", "subagent_type": "Explore"] : ["Role": "Explore", "Prompt": "check"]
            let start: JSONValue = ["toolCallId": "1", "title": .string(name), "rawInput": input, "kind": "other"]
            let first = children.launch(start, update: start, format: format, driver: driver, turn: "t")
            #expect(first?.status == .inProgress)
            let end: JSONValue = ["toolCallId": "1", "title": "finished", "status": "completed", "rawOutput": "ok"]
            let finished = children.launch(end, update: end, format: format, driver: driver, turn: "t")
            let last = try #require(finished)
            #expect(last.status == .completed && last.toolCall?.resultSummary == "ok")
            #expect(last.toolCall?.argumentsSummary == "check" && last.toolCall?.subagent?.name == "Explore")
            #expect(!format.isLaunch(["title": .string(name), "_meta": ["is_mcp_tool_call": true]]))
            #expect(!format.isLaunch(["title": "Read File"]))
        }
    }

    @Test func grokSpawnAcknowledgementIsNotAResult() throws {
        var children = ACPChildren()
        let call: JSONValue = ["toolCallId": "call", "title": "spawn_subagent", "kind": "other", "status": "completed",
                               "rawInput": ["prompt": "check", "subagent_type": "explore"],
                               "rawOutput": ["type": "Text", "text": "Subagent started in background.\nsubagent_id: child\n"]]
        #expect(children.launch(call, update: call, format: .grok, driver: "grok", turn: "first")?.status == .inProgress)
        children.endPrompt()
        let result: JSONValue = ["sessionUpdate": "tool_call_update", "toolCallId": "call", "status": "completed", "rawOutput": ["content": "done"]]
        #expect(children.receive(result, session: "unrelated") == nil)
        let report = children.receive(result, session: "child")
        let (last, turn) = try #require(report)
        #expect(turn == "first" && last.status == .completed && last.toolCall?.resultSummary == "done")
        #expect(children.receive(result, session: "child") == nil)
    }

    @Test func codexWaitUpdatesTheOriginalReceivers() throws {
        var children = CodexChildren()
        for id: JSONValue in ["a", "b"] {
            let spawn: JSONValue = ["tool": "spawnAgent", "id": id, "receiverThreadIds": [id], "status": "completed", "prompt": "inspect"]
            #expect(children.collaboration(spawn, turn: "parent", completed: true).first?.child.status == .inProgress)
        }
        let nested = children.notification("item/agentMessage/delta", params: ["delta": "working"], receiver: "b")
        #expect(nested?.child.info.progress == "working")
        let stats: JSONValue = ["tokenUsage": ["total": ["totalTokens": 91]]]
        let usage = children.notification("thread/tokenUsage/updated", params: stats, receiver: "b")
        #expect(usage?.child.info.reportedTokens == 91)
        #expect(children.notification("thread/tokenUsage/updated", params: stats, receiver: "b") == nil)
        let wait: JSONValue = ["id": "wait", "tool": "wait", "receiverThreadIds": ["a", "b"],
                               "agentsStates": ["a": ["status": "completed", "message": "ok"], "b": ["status": "errored", "message": "oops"]]]
        let result = children.collaboration(wait, turn: "later", completed: true)
        #expect(result.map(\.child.id) == ["a", "b"])
        #expect(result.map(\.child.status) == [.completed, .failed])
        #expect(result.map(\.child.result) == ["ok", "oops"])
        #expect(result.allSatisfy { $0.turn == "parent" })
        #expect(result.first?.child.info.reportedTokens == nil)
        #expect(result.last?.child.info.reportedTokens == 91)
        #expect(children.notification("turn/completed", params: [:], receiver: "unrelated") == nil)
    }

    @Test func claudeTasksKeepTheLaunchingToolAndDoNotTreatBashAsAnAgent() {
        var tools = AgentTools()
        let start = tools.start(id: "a", tool: "Agent", input: ["description": "check", "subagent_type": "Explore"], driver: "claude")
        #expect(start.toolCall?.argumentsSummary == "check")
        #expect(tools.claude(["type": "system", "subtype": "task_started", "tool_use_id": "bash", "task_id": "shell"]) == nil)
        let progress = tools.claude(["type": "system", "subtype": "task_progress", "tool_use_id": "a", "task_id": "t",
                                     "description": "checking", "usage": ["tool_uses": 4, "total_tokens": 37]])
        #expect(progress?.toolCall?.subagent?.reportedTokens == 37)
        #expect(progress?.toolCall?.subagent?.toolCount == 4)
        let launched = tools.result(id: "a", text: nil, failed: false, background: true)
        #expect(launched?.status == .inProgress)
        let final = tools.claude(["type": "system", "subtype": "task_notification", "task_id": "t", "status": "completed", "summary": "verified"])
        #expect(final?.status == .completed && final?.toolCall?.resultSummary == "verified")
        #expect(final?.toolCall?.subagent?.reportedTokens == 37)
    }

    @Test func zcodeMirroredToolsAreProgressOnTheParentAgent() {
        let events = ZCodeEvents()
        var items: [AgentItem] = []
        for payload: JSONValue in [
            ["kind": "scheduled", "toolName": "Agent", "toolCallId": "a", "input": ["description": "test"]],
            ["kind": "started", "source": "subagent", "parentToolCallId": "a", "toolCallId": "b", "toolName": "Read"],
            ["kind": "result", "toolCallId": "a", "result": ["content": [["type": "text", "text": "ok"]]]],
        ] {
            events.handle(["turnId": "t", "type": "tool.updated", "payload": payload], instance: .make(), model: nil) { envelope in
                switch envelope.event {
                case let .itemStarted(item), let .itemUpdated(item), let .itemCompleted(item): items.append(item)
                default: break
                }
            }
        }
        #expect(items.map(\.nativeID) == ["a", "a", "a"])
        #expect(items.last?.status == .completed && items.last?.toolCall?.resultSummary == "ok")
        #expect(items.last?.toolCall?.subagent?.progress == "Read")
    }

    @Test func openCodeChildrenKeepBackgroundAckOpenAndMergeFollowUps() {
        var children = OpenCodeChildren()
        let pending = children.launch(call: ["toolCallId": "tc1", "title": "subagent", "name": "subagent", "status": "pending",
                                             "rawInput": [:]], turn: "t1", activeTurn: "t1")
        #expect(pending.isEmpty)

        // Child lifecycle can arrive before the tool acknowledgement.
        #expect(children.receive(["type": "status", "childSessionId": "cs1", "status": "created"],
                                 activeTurn: "t1").isEmpty)
        let started = children.launch(call: [
            "toolCallId": "tc1", "title": "subagent", "name": "subagent", "status": "in_progress",
            "rawInput": ["agent": "explore", "description": "查资料", "prompt": "完整调研任务"],
        ], turn: "t1", activeTurn: "t1")
        #expect(started.count == 1 && started.first?.kind == .started)
        #expect(started.first?.item.nativeID == "tc1" && started.first?.item.toolCall?.subagent?.name == "explore")

        let ack = children.launch(call: [
            "toolCallId": "tc1", "status": "completed",
            "content": [["type": "content", "content": ["type": "text", "text": "The subagent is working in the background (sessionID: cs1)."]]],
            "rawOutput": ["metadata": ["sessionID": "cs1", "status": "running"]],
        ], turn: "t1", activeTurn: "t1")
        #expect(ack.allSatisfy { $0.item.status == .inProgress && $0.item.toolCall?.resultSummary == nil })

        let progress = children.receive(["type": "update", "childSessionId": "cs1", "update": [
            "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "正在阅读文档"],
        ]], activeTurn: "t1")
        #expect(progress.first?.item.toolCall?.subagent?.progress == "正在阅读文档")

        // Parent turn is now over: in-progress deltas are held, not emitted early.
        #expect(children.receive(["type": "update", "childSessionId": "cs1", "update": [
            "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "的最终结论"],
        ]], activeTurn: nil).isEmpty)
        let done = children.receive(["type": "status", "childSessionId": "cs1", "status": "completed"], activeTurn: nil)
        #expect(done.count == 1 && done.first?.kind == .completed)
        #expect(done.first?.turn == "t1" && done.first?.item.status == .completed)
        #expect(done.first?.item.toolCall?.resultSummary == "正在阅读文档的最终结论")
        #expect(done.first?.item.toolCall?.subagent?.reportedOutcome == true)
        #expect(done.first?.item.subagentContext.contains { $0.kind == .result } == true)

        // A follow-up call naming the same session reuses the original card and reopens it.
        let follow = children.launch(call: [
            "toolCallId": "tc2", "title": "subagent", "status": "in_progress",
            "rawInput": ["sessionID": "cs1", "prompt": "再查一下性能"],
        ], turn: "t2", activeTurn: "t2")
        #expect(follow.isEmpty) // original item lives on t1; terminal update will land there
        let round2 = children.receive(["type": "status", "childSessionId": "cs1", "status": "completed"], activeTurn: "t2")
        #expect(round2.count == 1 && round2.first?.item.nativeID == "tc1" && round2.first?.turn == "t1")
        #expect(round2.first?.item.subagentContext.contains { $0.kind == .task && $0.text == "再查一下性能" } == true)
    }

    @Test func openCodeACPEndsParentBeforeChildCompletionAndApprovesChildAfterTurn() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s"],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID.make()
        let selection = ModelSelection(instance: instance)
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                     selection: selection, runtimeMode: .fullAccess, environment: [:])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: OpenCodeDriver.acp, request: request)
        #expect(session.capabilities.nativeSubagents)
        #expect(OpenCodeDriver.capabilities.nativeSubagents)

        let items = OSAllocatedUnfairLock(initialState: [AgentItem]())
        let finishedTurns = OSAllocatedUnfairLock(initialState: 0)
        let collector = Task {
            for await event in session.events {
                switch event.event {
                case let .itemStarted(item), let .itemUpdated(item), let .itemCompleted(item):
                    items.withLock { $0.append(item) }
                case .turnCompleted:
                    finishedTurns.withLock { $0 += 1 }
                default: break
                }
            }
        }

        func waitUntil(_ condition: @escaping () -> Bool) async -> Bool {
            for _ in 0..<300 {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .fullAccess))
        let sent = await server.waitForRequests(3)
        let initReq = try #require(sent.first)
        #expect(initReq["params"]?["clientCapabilities"]?["_meta"]?["opencode/child-session-updates"]?.bool == true)
        let promptReq = try #require(sent.last?["method"]?.string == "session/prompt" ? sent.last : nil)

        server.update(["sessionUpdate": "tool_call", "toolCallId": "tc1", "name": "subagent", "title": "subagent",
                       "kind": "think", "status": "in_progress",
                       "rawInput": ["agent": "general", "description": "调研 Lody", "prompt": "调研 Lody 的功能和架构"]], session: "s")
        server.update(["sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed",
                       "content": [["type": "content", "content": ["type": "text", "text": "The subagent is working in the background (sessionID: cs1)."]]],
                       "rawOutput": ["metadata": ["sessionID": "cs1", "status": "running"]]], session: "s")

        let launched = await waitUntil {
            items.withLock { $0.last?.toolCall?.subagent != nil }
        }
        #expect(launched)
        let initial = items.withLock { $0.filter { $0.nativeID == "tc1" } }
        #expect(!initial.isEmpty && initial.allSatisfy { $0.toolCall?.subagent != nil && $0.status == .inProgress })

        // Child finishes after the parent prompt has already returned.
        server.reply(to: promptReq, result: ["stopReason": "end_turn"])
        #expect(await waitUntil { finishedTurns.withLock { $0 } == 1 })

        server.notify("opencode/session/child_update", [
            "rootSessionId": "s", "childSessionId": "cs1", "parentSessionId": "s", "depth": 1,
            "type": "update", "update": ["sessionUpdate": "agent_message_chunk",
                                         "content": ["type": "text", "text": "子智能体最终报告"]],
        ])
        server.notify("opencode/session/child_update", [
            "rootSessionId": "s", "childSessionId": "cs1", "parentSessionId": "s", "depth": 1,
            "type": "status", "status": "completed",
        ])
        #expect(await waitUntil {
            items.withLock { $0.last(where: { $0.nativeID == "tc1" })?.status == .completed }
        })
        let final = items.withLock { $0.last(where: { $0.nativeID == "tc1" }) }
        #expect(final?.toolCall?.subagent?.reportedOutcome == true)
        #expect(final?.toolCall?.resultSummary == "子智能体最终报告")
        #expect(items.withLock { $0.filter { $0.nativeID == "tc1" && $0.toolCall?.subagent == nil }.isEmpty })

        // A child permission request arriving after the parent turn still auto-approves in full access.
        server.request("session/request_permission", id: 77, params: [
            "sessionId": "s",
            "toolCall": ["toolCallId": "cs1:inner", "title": "Fetch URL", "kind": "fetch",
                         "rawInput": ["url": "https://example.com"],
                         "_meta": ["opencode/child-session": ["id": "cs1", "parentID": "s", "depth": 1]]],
            "options": [["optionId": "once", "kind": "allow_once", "name": "Allow once"]],
        ])
        #expect(await waitUntil {
            server.requests.withLock { reqs in
                reqs.contains { $0["method"] == nil && $0["id"] == 77 }
            }
        })
        let response = server.requests.withLock { reqs in
            reqs.first { $0["method"] == nil && $0["id"] == 77 }
        }
        #expect(response?["result"]?["outcome"]?["optionId"] == "once")

        collector.cancel()
        await session.close()
        server.finish()
    }

    @Test func kimiChildrenTrackTasksRefsAndChildConversation() {
        var children = KimiChildren()
        let launch = children.mainTool(id: "tc1", patch: [
            "type": "tool_call", "name": "Agent", "outcome": "running",
            "input": ["subagent_type": "explore", "description": "核查远程", "prompt": "详细核查远程主机支持"],
            "agent_refs": [["agent_id": "ka1", "role": "child"]],
        ], failed: false, turn: "kt1", activeTurn: "kt1")
        #expect(launch.subscribe == ["ka1"])
        #expect(launch.changes.count == 1 && launch.changes.first?.item.nativeID == "ka1")
        #expect(launch.changes.first?.item.toolCall?.subagent?.name == "explore")

        let task = children.task([
            "type": "task", "kind": "subagent", "task_id": "k_task1", "child_agent_id": "ka1",
            "parent_tool_call_id": "tc1", "status": "running", "description": "核查远程", "model": "k3",
        ], turn: "kt1", activeTurn: "kt1")
        #expect(task.subscribe.isEmpty) // already subscribed via agent_refs

        let toolProgress = children.childFrame(agentID: "ka1", frame: [
            "type": "item.started", "agent_id": "ka1",
            "item": ["type": "tool_call", "item_id": "kt_inner", "name": "Read"],
        ], activeTurn: "kt1")
        #expect(toolProgress.first?.item.toolCall?.subagent?.toolCount == 1)

        _ = children.childFrame(agentID: "ka1", frame: [
            "type": "item.started", "agent_id": "ka1",
            "item": ["type": "assistant_message", "item_id": "km1", "text": ""],
        ], activeTurn: "kt1")
        let delta = children.childFrame(agentID: "ka1", frame: [
            "type": "item.delta", "agent_id": "ka1", "item_id": "km1", "field": "text", "delta": "子流文本",
        ], activeTurn: "kt1")
        #expect(delta.first?.item.toolCall?.subagent?.progress == "子流文本")
        // Tool output deltas never masquerade as the child's reply.
        #expect(children.childFrame(agentID: "ka1", frame: [
            "type": "item.delta", "agent_id": "ka1", "item_id": "km1", "field": "output", "delta": "噪音",
        ], activeTurn: "kt1").isEmpty)

        let ended = children.task([
            "type": "task", "kind": "subagent", "task_id": "k_task1", "child_agent_id": "ka1",
            "parent_tool_call_id": "tc1", "status": "ended", "outcome": "failed", "error": "超时了",
        ], turn: "kt1", activeTurn: "kt1")
        #expect(ended.changes.count == 1 && ended.changes.first?.kind == .completed)
        #expect(ended.changes.first?.item.status == .failed)
        #expect(ended.changes.first?.item.toolCall?.resultSummary == "超时了")

        // Swarm references create one card per child agent with its own item task.
        let swarm = children.mainTool(id: "tc_swarm", patch: [
            "type": "tool_call", "name": "AgentSwarm",
            "input": ["subagent_type": "coder", "description": "并行改造", "prompt_template": "改造 {{item}}",
                      "items": ["模块A", "模块B"]],
            "agent_refs": [
                ["agent_id": "ks1", "role": "child", "swarm_index": 0],
                ["agent_id": "ks2", "role": "child", "swarm_index": 1],
            ],
        ], failed: false, turn: "kt1", activeTurn: "kt1")
        #expect(swarm.changes.map(\.item.nativeID) == ["ks1", "ks2"])
        #expect(swarm.changes.compactMap(\.item.subagentContext.last?.text) == ["改造 模块A", "改造 模块B"])
        #expect(swarm.subscribe.sorted() == ["ks1", "ks2"])
    }
}
