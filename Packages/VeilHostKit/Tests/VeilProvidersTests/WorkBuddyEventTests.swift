import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

/// Reduced stdio frames from CodeBuddy Code 2.192.0 with a local model.
@Suite(.timeLimit(.minutes(1))) struct WorkBuddyEventTests {
    private let selection = ModelSelection(instance: .make())

    private func server(_ answers: [String: JSONValue] = [:]) -> ScriptedACPServer {
        ScriptedACPServer(answers: answers.merging([
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]],
            "session/new": ["sessionId": "w"],
            "session/set_mode": [:],
        ]) { current, _ in current })
    }

    private func open(_ server: ScriptedACPServer, profile: ACPProfile = .workbuddy, resume: String? = nil,
                      instructions: String? = nil) async throws -> ACPSession {
        let rpc = JSONRPCConnection(input: server.toClient, writer: server.receive, includeVersion: true)
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: selection.instance, workspacePath: "/project",
                                     selection: selection, runtimeMode: .supervised, resumeNativeSessionID: resume,
                                     systemInstructions: instructions, environment: [:])
        return try await ACPSession.open(rpc: rpc, process: nil, profile: profile, request: request)
    }

    private func start(_ session: ACPSession, on server: ScriptedACPServer, mode: RuntimeMode = .supervised,
                       text: String = "Check files") async throws -> JSONValue {
        let previous = server.requests.withLock { $0.count }
        try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: text)],
                                          selection: selection, runtimeMode: mode))
        let calls = await server.waitForRequests(previous + 1)
        return try #require(calls.last { $0["method"] == "session/prompt" })
    }

    private func collect(_ session: ACPSession) async -> [AgentEvent] {
        var events: [AgentEvent] = []
        for await frame in session.events {
            events.append(frame.event)
            if case .turnCompleted = frame.event { break }
        }
        return events
    }

    private func sendTool(_ id: String, _ name: String, kind: String, input: JSONValue, title: String,
                          content: JSONValue = [], result: JSONValue, on server: ScriptedACPServer) {
        let meta: JSONValue = ["codebuddy.ai/toolName": .string(name)]
        server.update(["sessionUpdate": "tool_call", "toolCallId": .string(id), "title": .string(name),
                       "kind": "other", "status": "in_progress", "input": [:], "rawInput": [:], "_meta": meta], session: "w")
        server.update(["sessionUpdate": "tool_call_update", "toolCallId": .string(id), "rawInput": input,
                       "content": [["type": "content", "content": ["type": "text", "text": "partial arguments"]]],
                       "_meta": meta], session: "w")
        server.update(["sessionUpdate": "tool_call", "toolCallId": .string(id), "title": .string(title),
                       "kind": .string(kind), "status": "pending", "rawInput": input, "content": content,
                       "_meta": ["codebuddy.ai/toolName": .string(name), "codebuddy.ai/toolArgumentsComplete": true]], session: "w")
        var completion: [String: JSONValue] = ["sessionUpdate": "tool_call_update", "toolCallId": .string(id),
                                              "status": "completed", "_meta": meta]
        completion.merge(result.object ?? [:]) { _, new in new }
        server.update(.object(completion), session: "w")
    }

    @Test func defaultEffortRestoresTheSessionSettingOnANonDefaultModel() async throws {
        let model: JSONValue = ["id": "model", "type": "select", "currentValue": "one",
                                "options": [["value": "one"], ["value": "two"]]]
        let level: JSONValue = ["id": "thought_level", "type": "select", "currentValue": "enabled",
                                "options": [["value": "low"], ["value": "enabled"]]]
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1],
            "session/new": ["sessionId": "w", "configOptions": [model, level]],
            "session/prompt": ["stopReason": "end_turn"],
        ], configReply: { params in
            var currentModel = model.object ?? [:], currentLevel = level.object ?? [:]
            currentModel["currentValue"] = "two"
            if params["configId"] == "thought_level" { currentLevel["currentValue"] = params["value"] }
            return ["configOptions": [.object(currentModel), .object(currentLevel)]]
        })
        defer { server.finish() }
        let session = try await open(server)
        for effort in ["low", nil, nil] {
            var selected = ModelSelection(instance: selection.instance, model: "two")
            selected.options["effort"] = effort
            try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: "Check")],
                                              selection: selected, runtimeMode: .supervised))
            _ = await collect(session)
        }
        await session.close()
        let values = server.requests.withLock { $0.compactMap { $0["params"]?["value"]?.string } }
        #expect(values == ["two", "low", "enabled"])
    }

    private var questionInput: JSONValue {
        ["questions": [
            ["header": "Type", "question": "Which type?", "options": [["label": "One", "description": "First"], ["label": "Two"]]],
            ["header": "Color", "question": "Which colors?", "multiSelect": true, "options": [["label": "Red"], ["label": "Blue"]]],
        ]]
    }

    private func ask(_ server: ScriptedACPServer, id: JSONValue = 0, input: JSONValue? = nil, session: JSONValue = "w") {
        server.request("session/request_permission", id: id, params: [
            "sessionId": session, "options": [["kind": "allow_once", "optionId": "allow"]],
            "toolCall": ["toolCallId": "ask", "rawInput": input ?? questionInput, "_meta": ["codebuddy.ai/toolName": "AskUserQuestion"]],
        ])
    }

    @Test(arguments: [RuntimeMode.supervised, .autoAcceptEdits, .auto, .fullAccess])
    func nativeQuestionsUseTheAnswerChannelEvenInAutomaticModes(mode: RuntimeMode) async throws {
        let server = server(["_codebuddy.ai/resolveInterruption": ["resolved": true, "queued": false]])
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server, mode: mode)
        let initialize = try #require(server.requests.withLock { $0.first })
        #expect(initialize["params"]?["clientCapabilities"]?["_meta"]?["codebuddy.ai"]?["question"] == true)
        server.update(["sessionUpdate": "tool_call", "toolCallId": "ask", "title": "AskUserQuestion", "kind": "other",
                       "status": "pending", "rawInput": questionInput, "_meta": ["codebuddy.ai/toolName": "AskUserQuestion"]], session: "w")
        ask(server)
        var observed: [AgentEvent] = []
        for await frame in session.events {
            observed.append(frame.event)
            guard case let .requestOpened(request) = frame.event else { continue }
            #expect(request.kind == .question && request.nativeID == "0" && request.nativeItemID == "ask")
            #expect(request.questions.map(\.id) == ["q_0", "q_1"])
            #expect(request.questions.map(\.multiSelect) == [false, true])
            #expect(request.questions.first?.options.first?.description == "First")
            #expect(!request.autoApproveAfterGuardrails && request.options.isEmpty)
            let decision = RequestDecision(kind: .answer, answers: [.init(questionID: "q_1", values: ["Red", "Blue"]),
                                                                   .init(questionID: "q_0", values: ["One"])])
            let receipt = try await session.deliverDecision(requestID: .make(), nativeRequestID: request.nativeID,
                                                             kind: request.kind, decision: decision)
            #expect(receipt == .confirmed)
            await #expect(throws: DecisionSendError.notPending) {
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: decision)
            }
            break
        }
        let calls = server.requests.withLock { $0 }
        #expect(calls.dropLast().last?["method"] == "_codebuddy.ai/resolveInterruption")
        #expect(calls.dropLast().last?["params"] == [
            "sessionId": "w", "toolCallId": "ask", "decision": "allow", "answers": ["q_0": "One", "q_1": ["Red", "Blue"]],
        ])
        #expect(calls.last?["id"] == 0 && calls.last?["result"] == ["outcome": ["outcome": "cancelled"]])
        server.update(["sessionUpdate": "tool_call_update", "toolCallId": "ask", "status": "completed",
                       "rawOutput": ["text": "Which type? → One"], "_meta": ["codebuddy.ai/toolName": "AskUserQuestion"]], session: "w")
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        observed += await collect(session)
        await session.close()
        #expect(observed.last == .turnCompleted(.completed))
        #expect(!observed.contains { if case .itemStarted = $0 { true } else if case .itemCompleted = $0 { true } else { false } })
    }

    @Test(arguments: [JSONValue.bool(true), .bool(false), .null])
    func skippingAQuestionNeverCancelsTheTurnOrAssumesDelivery(ack: JSONValue) async throws {
        let server = server(["_codebuddy.ai/resolveInterruption": ["resolved": ack]])
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        ask(server)
        for await frame in session.events {
            guard case let .requestOpened(request) = frame.event else { continue }
            do {
                let receipt = try await session.deliverDecision(requestID: .make(), nativeRequestID: request.nativeID,
                                                                 kind: request.kind, decision: .init(kind: .cancel))
                #expect(ack != false && receipt == (ack == true ? .confirmed : .uncertain))
            } catch DecisionSendError.notPending {
                #expect(ack == false)
            }
            break
        }
        let calls = server.requests.withLock { $0 }
        #expect(calls.dropLast().last?["params"] == ["sessionId": "w", "toolCallId": "ask", "decision": "deny"])
        #expect(calls.last?["result"] == ["outcome": ["outcome": "cancelled"]])
        #expect(!calls.contains { $0["method"] == "session/cancel" })
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        #expect(await collect(session).last == .turnCompleted(.completed))
        await session.close()
    }

    @Test(arguments: [true, false])
    func skippingWithANoteWaitsForBothReceipts(steered: Bool) async throws {
        let server = server(["session/steer": ["steered": .bool(steered)], "_codebuddy.ai/resolveInterruption": ["resolved": true]])
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        ask(server)
        for await frame in session.events {
            guard case let .requestOpened(request) = frame.event else { continue }
            let receipt = try await session.deliverDecision(requestID: .make(), nativeRequestID: request.nativeID,
                                                             kind: .question, decision: .init(kind: .decline, feedback: " Use defaults "))
            #expect(receipt == (steered ? .confirmed : .uncertain))
            break
        }
        let calls = server.requests.withLock { $0.dropLast().suffix(2) }
        #expect(calls.compactMap { $0["method"]?.string } == ["session/steer", "_codebuddy.ai/resolveInterruption"])
        #expect(calls.first?["params"] == ["sessionId": "w", "contentBlocks": [["type": "text", "text": "Use defaults"]]])
        #expect(calls.last?["params"]?["decision"] == "deny")
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        #expect(await collect(session).last == .turnCompleted(.completed))
        await session.close()
    }

    @Test func malformedOrUnrelatedPermissionsCannotBecomeQuestions() async throws {
        let server = server()
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        let count = server.requests.withLock { $0.count }
        ask(server, id: 10, input: ["questions": [["question": "One"], [:]]])
        ask(server, id: 11, session: "another-session")
        server.update(["sessionUpdate": "tool_call", "kind": "other", "toolCallId": "ask", "rawInput": ["command": "pwd"],
                       "_meta": ["codebuddy.ai/toolName": "Bash"]], session: "w")
        ask(server, id: 12)
        server.request("session/request_permission", id: 13, params: [
            "sessionId": "w", "options": [["kind": "allow_once", "optionId": "once"]],
            "toolCall": ["toolCallId": "shell", "title": "AskUserQuestion", "kind": "execute", "rawInput": ["command": "pwd"]],
        ])
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        let events = await collect(session)
        await session.close()
        let replies = server.requests.withLock { $0.dropFirst(count) }
        #expect(replies.prefix(3).compactMap { $0["id"]?.int } == [10, 11, 12])
        #expect(replies.prefix(3).allSatisfy { $0["result"] == ["outcome": ["outcome": "cancelled"]] })
        let requests = events.compactMap { if case let .requestOpened(request) = $0 { request } else { nil as AgentRequest? } }
        #expect(requests.map(\.kind) == [.commandApproval])
    }

    @Test func protocolTraceOmitsQuestionAnswersFileContentsAndModelKeys() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        do {
            let trace = try #require(ProtocolTrace(path: path.path))
            let answer: JSONValue = ["method": "_codebuddy.ai/resolveInterruption", "params": ["answers": ["q_0": "private answer"]]]
            let echo: JSONValue = ["method": "session/update", "params": ["update": ["rawOutput": ["text": "private answer"],
                                  "_meta": ["codebuddy.ai/toolName": "AskUserQuestion"]]]]
            trace.record(direction: "out", try answer.serialized())
            trace.record(direction: "in", try echo.serialized())
            let note: JSONValue = ["method": "session/steer", "params": ["contentBlocks": [["type": "text", "text": "private note"]]]]
            trace.record(direction: "out", try note.serialized())
            let patch: JSONValue = ["method": "_codebuddy.ai/requestChangesDiff",
                                    "params": ["diff": ["patch": ["format": "git_patch", "text": "old file contents"]]]]
            trace.record(direction: "in", try patch.serialized())
            let failure: JSONValue = ["error": ["data": ["category": "custom_model_auth", "details": "bad key fixture-value"]]]
            trace.record(direction: "in", try failure.serialized())
            trace.record(direction: "in", try JSONValue.object(["sessionUpdate": "usage_update"]).serialized())
        }
        let trace = try String(contentsOf: path, encoding: .utf8)
        #expect(!trace.contains("private answer") && !trace.contains("private note") && trace.contains("usage_update"))
        #expect(!trace.contains("old file contents"))
        #expect(!trace.contains("fixture-value"))
    }

    @Test func retriesAndInternalCompactionHaveDedicatedRows() async throws {
        let server = server()
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        func text(_ value: String, _ meta: JSONValue) {
            server.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(value)], "_meta": meta], session: "w")
        }
        for _ in 0..<2 {
            server.update(["sessionUpdate": "session_info_update", "_meta": ["codebuddy.ai/agentPhase": ["phase": "retrying"]]], session: "w")
        }
        text("Member response", ["codebuddy.ai/memberEvent": "reviewer"])
        text("<conversation_history_summary>", [:])
        let internalMeta: JSONValue = ["codebuddy.ai/isCompactInternal": true, "codebuddy.ai/compactType": "user-command"]
        text("<conversation_history_summary><summary>", internalMeta)
        text("Private summary", internalMeta)
        text("<conversation_history_summary><summary>Done</summary></conversation_history_summary>", internalMeta)
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        let events = await collect(session)
        await session.close()
        let retries = events.compactMap { event -> AgentItem? in
            switch event {
            case let .itemStarted(item), let .itemUpdated(item), let .itemCompleted(item): item.kind == .error ? item : nil
            default: nil
            }
        }
        #expect(retries.map(\.status) == [.inProgress, .inProgress, .completed])
        #expect(Set(retries.map(\.nativeID)) == ["upstream-retry"])
        let phases = events.compactMap { if case let .compaction(update) = $0 { update.phase } else { nil as CompactionUpdate.Phase? } }
        #expect(phases == [.started, .completed])
        let messages = events.compactMap { if case let .textDelta(_, _, chunk) = $0 { chunk } else { nil as String? } }
        #expect(messages == ["<conversation_history_summary>"])
    }

    @Test func customEndpointErrorsDoNotInvalidateTheAccount() async throws {
        let server = server()
        defer { server.finish() }
        let session = try await open(server)
        let failures: [(JSONValue, String)] = [
            (["category": "custom_model_auth", "statusCode": 401, "details": "401 Invalid API Key: fixture-value"], VPErrorCode.providerTurnFailed),
            (["category": "internal", "statusCode": 404, "message": "The model demo does not exist"], VPErrorCode.providerModelUnavailable),
            (["category": "internal", "statusCode": 404, "message": "Unknown path"], VPErrorCode.providerTurnFailed),
            (["category": "auth", "statusCode": 401, "message": "Authentication failed"], VPErrorCode.providerNotLoggedIn),
        ]
        for (data, code) in failures {
            let prompt = try await start(session, on: server)
            server.reply(to: prompt, error: ["code": -32603, "message": "Internal error", "data": data])
            let events = await collect(session)
            guard case let .turnCompleted(.failed(error)) = events.last else {
                Issue.record("Expected a failed turn")
                continue
            }
            #expect(error.code == code)
            #expect(!error.args.values.contains { $0.contains("fixture-value") })
            if data["category"] == "custom_model_auth" {
                #expect(error.args["reason"] == "invalid_api_key" && error.recovery.isEmpty)
            }
        }
        await session.close()
    }

    @Test func failedPromptWithASavedUserMessageKeepsItsRetryBoundary() async throws {
        let server = server()
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        server.reply(to: prompt, error: ["code": -32603, "message": "Internal error", "data": [
            "statusCode": 400, "message": "Unsupported option", "codebuddy.ai/userMessageId": "saved",
        ]])
        let events = await collect(session)
        await session.close()
        #expect(events.contains(.turnStarted(nativeTurnID: "workbuddy:saved")))
        guard case .turnCompleted(.failed) = events.last else { Issue.record("Expected the original error"); return }
    }

    @Test func rewindUsesOnlyThePersistedMessageAndDoesNotTouchFiles() async throws {
        let server = server(["_codebuddy.ai/session/rollback": ["applied": true]])
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        let target = ProviderRollback(nativeTurnID: "workbuddy:message-42", turns: 1)
        await #expect(throws: ProviderFailure.self) { try await session.rollback(target) }
        server.reply(to: prompt, result: ["stopReason": "end_turn", "userMessageId": "message-42"])
        var boundaries: [SessionEvent] = []
        for await frame in session.events {
            if case .turnStarted = frame.event { boundaries.append(frame) }
            if case .turnCompleted = frame.event { break }
        }
        #expect(boundaries.map(\.nativeTurnID) == ["turn-1", "turn-1"])
        #expect(boundaries.last?.event == .turnStarted(nativeTurnID: "workbuddy:message-42"))
        for invalid in ["turn-1", "kimi:message-42", "workbuddy:"] {
            await #expect(throws: ProviderFailure.self) { try await session.rollback(.init(nativeTurnID: invalid, turns: 1)) }
        }
        let replacement = try await session.rollback(target)
        #expect(replacement == nil)
        let calls = server.requests.withLock { $0.filter { $0["method"] == "_codebuddy.ai/session/rollback" } }
        #expect(calls.count == 1 && calls.first?["params"] == [
            "sessionId": "w", "targetMessageId": "message-42", "reason": "resend_edit", "files": false,
        ])
        #expect(session.state.withLock { $0.lastCompletedTurn } == nil)
        await session.close()
    }

    @Test func unconfirmedRewindLeavesTheSessionUntouched() async throws {
        let server = server(["_codebuddy.ai/session/rollback": ["applied": false]])
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        server.reply(to: prompt, result: ["stopReason": "end_turn", "userMessageId": " "])
        let events = await collect(session)
        #expect(events.filter { if case .turnStarted = $0 { true } else { false } } == [.turnStarted(nativeTurnID: "turn-1")])
        await #expect(throws: ProviderFailure.self) { try await session.rollback(.init(nativeTurnID: "workbuddy:saved", turns: 1)) }
        #expect(session.state.withLock { $0.lastCompletedTurn } == "turn-1")
        await session.close()
    }

    @Test(arguments: [true, false])
    func nativeSessionRulesNeverBecomeUserMessages(resume: Bool) async throws {
        let server = server(["session/load": [:], "session/prompt": ["stopReason": "end_turn"]])
        defer { server.finish() }
        let session = try await open(server, resume: resume ? "w" : nil, instructions: "Session rules")
        let prompt = try await start(session, on: server, text: "/context")
        #expect(prompt["params"]?["prompt"] == [["type": "text", "text": "/context"]])
        _ = await collect(session)
        await session.close()
    }

    @Test func typedItemsStartOnceAndKeepTheirOutputAndDiff() async throws {
        let server = server()
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        #expect(prompt["params"]?["_meta"] == nil)
        sendTool("sh", "Bash", kind: "execute", input: ["command": "echo failed; exit 7", "description": "Check status"],
                 title: "Run command", content: [["type": "content", "content": ["type": "text", "text": "Check status"]]],
                 result: ["rawOutput": ["type": "text", "text": "Stdout: failed\r\n\nStderr: (empty)\nExit Code: 7\nSignal: (none)\nWall Time: 0.1s"],
                          "_meta": ["codebuddy.ai/toolName": "Bash", "codebuddy.ai/rawResponse": [
                            "exitCode": 7, "wallTimeMs": 103, "is_error": true, "stdout_bytes": 8, "stderr_bytes": 0,
                          ]]], on: server)
        sendTool("new", "Write", kind: "edit", input: ["file_path": "/project/a", "content": "One\nTwo\n"], title: "Write /project/a",
                 content: [["type": "diff", "path": "/project/a", "oldText": .null, "newText": "One\nTwo\n"]],
                 result: ["content": [["type": "content", "content": ["type": "text", "text": "Successfully created and wrote to new file: /project/a"]]]], on: server)
        sendTool("edit", "Edit", kind: "edit", input: ["file_path": "/project/b", "old_string": "One", "new_string": "Two"],
                 title: "Edit /project/b", content: [["type": "diff", "path": "/project/b", "oldText": "One", "newText": "Two"]],
                 result: ["content": [["type": "content", "content": ["type": "text", "text": "Successfully edited file: /project/b"]]]], on: server)
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        let events = await collect(session)
        await session.close()
        let started = events.compactMap { if case let .itemStarted(item) = $0 { item } else { nil as AgentItem? } }
        let completed = events.compactMap { if case let .itemCompleted(item) = $0 { item } else { nil as AgentItem? } }
        #expect(started.map(\.kind) == [.command, .fileChange, .fileChange])
        #expect(completed.map(\.kind) == started.map(\.kind))
        #expect(started.first?.command?.outputSummary == nil)
        let command = try #require(completed.first)
        #expect(command.status == .failed && command.command?.exitCode == 7)
        #expect(command.text == "Check status" && command.command?.command == "echo failed; exit 7")
        #expect(command.command?.durationMillis == 103)
        #expect(command.commandFullOutput == "failed\n" && command.command?.outputSummary == "failed\n")
        let chunks = events.compactMap { if case let .commandOutputDelta(_, chunk) = $0 { chunk } else { nil as String? } }
        #expect(chunks == ["failed\n"])
        let changes = completed.flatMap { $0.fileChanges ?? [] }
        #expect(changes.map(\.path) == ["a", "b"])
        #expect(changes.map(\.kind) == [.add, .modify])
        #expect(changes.map(\.preview) == ["+One\n+Two", "-One\n+Two"])
        #expect(changes.map(\.additions) == [2, 1] && changes.map(\.deletions) == [0, 1])
    }

    @Test func finalPatchRefinesOnlyTheMatchingSuccessfulOverwrite() async throws {
        let server = server(["initialize": ["protocolVersion": 1, "agentCapabilities": [
            "_meta": ["codebuddy.ai": ["requestChangesDiff": true]],
        ]]])
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        #expect(prompt["params"]?["_meta"]?["codebuddy.ai/requestChangesDiff"] == true)
        let path = "/project/新 file"
        func write(_ id: String, _ file: String, interrupted: Bool = false) {
            sendTool(id, "Write", kind: "edit", input: ["file_path": .string(file), "content": "new\n"], title: "Write",
                     content: [["type": "diff", "path": .string(file), "oldText": .null, "newText": "new\n"]],
                     result: ["rawOutput": ["text": .string("Successfully overwrote file: \(file)")],
                              "_meta": ["codebuddy.ai/toolName": "Write", "codebuddy.ai/requestId": "r",
                                        "codebuddy.ai/rawResponse": ["interrupted": .bool(interrupted)]]], on: server)
        }
        func notify(_ file: String, sessionID: JSONValue = "w", requestID: JSONValue = "r") {
            let header = file == path ? "\"/project/\\346\\226\\260 file\"" : file
            let patch = "diff --git \(header) \(header)\n--- \(header)\n+++ \(header)\n@@ -1 +1 @@\n-old\r\n+new\r\n"
            server.notify("_codebuddy.ai/requestChangesDiff", ["sessionId": sessionID, "requestId": requestID, "diff": [
                "changes": [["operation": "modify", "fileType": "text", "path": .string(file)]],
                "patch": ["format": "git_patch", "text": .string(patch)],
            ]])
        }
        write("overwrite", path)
        write("first", "/project/b")
        write("second", "/project/b")
        write("cancelled", "/project/c", interrupted: true)
        notify(path, sessionID: "wrong")
        notify(path, requestID: "earlier")
        notify("/project/b")
        notify("/project/c")
        notify(path)
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        let events = await collect(session)
        await session.close()
        let updates = events.compactMap { event -> AgentItem? in
            guard case let .itemUpdated(item) = event, item.status == .completed else { return nil }
            return item
        }
        #expect(updates.map(\.nativeID) == ["overwrite"])
        let edit = try #require(updates.first?.fileChanges?.first)
        #expect(edit.path == "新 file" && edit.kind == .modify)
        #expect(edit.additions == 1 && edit.deletions == 1)
        #expect(edit.preview?.contains("-old\n+new") == true)
    }

    @Test func nativeReadAndSearchUseStableNamesAndCleanSource() async throws {
        let server = server()
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        sendTool("read", "Read", kind: "read", input: ["file_path": "/project/a"], title: "Read /project/a",
                 result: ["content": [["type": "content", "content": ["type": "text",
                    "text": "   1→    first\n   2→a→b\n<system-reminder data-role=\"tool-hint\">Read lines 1-2 of 2 (15 bytes).</system-reminder>"]]]], on: server)
        sendTool("glob", "Glob", kind: "search", input: ["path": "/project", "pattern": "*.swift"], title: "Find /project *.swift",
                 result: ["content": [["type": "content", "content": ["type": "text", "text": "[\"/project/a.swift\"]"]]]], on: server)
        sendTool("grep", "Grep", kind: "search", input: ["pattern": "needle"], title: "grep \"needle\" /project",
                 result: ["content": [["type": "content", "content": ["type": "text", "text": "result"]]]], on: server)
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        let events = await collect(session)
        await session.close()
        let items = events.compactMap { if case let .itemCompleted(item) = $0 { item.toolCall } else { nil as ToolCallDetails? } }
        #expect(items.map(\.tool) == ["Read", "Glob", "Grep"])
        #expect(items.first?.resultSummary == "    first\na→b")
        #expect(items.first?.argumentsSummary?.contains("/project/a") == true)
    }

    @Test func similarlyNamedMCPToolsRemainOrdinaryExternalCalls() async throws {
        let server = server()
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        for name in ["TaskCreate", "AskUserQuestion"] {
            let tool = "mcp__fixture__\(name)"
            sendTool(name, tool, kind: "other", input: ["query": "check"], title: tool,
                     result: ["content": [["type": "content", "content": ["type": "text", "text": "External result"]]],
                              "_meta": ["codebuddy.ai/toolName": .string(tool), "codebuddy.ai/rawResponse": [
                                "todos": [["id": "1", "content": "External task", "status": "pending"]],
                              ]]], on: server)
        }
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        let events = await collect(session)
        await session.close()
        let starts = events.compactMap { if case let .itemStarted(item) = $0 { item.toolCall } else { nil as ToolCallDetails? } }
        #expect(starts.map(\.tool) == ["TaskCreate", "AskUserQuestion"])
        #expect(starts.map(\.server) == ["fixture", "fixture"])
        #expect(!events.contains { if case .planUpdated = $0 { true } else if case .requestOpened = $0 { true } else { false } })
    }

    @Test func nativeCommandEnvelopesPreserveRealOutputAndUnrecognizedErrors() throws {
        func bash(_ text: String, code: Int64 = 0, bytes: Int64 = 0, interrupted: Bool = false) throws -> AgentItem {
            let call: JSONValue = ["toolCallId": "bash", "kind": "execute", "status": "completed",
                                   "rawInput": ["command": "sample"], "rawOutput": ["type": "text", "text": .string(text)],
                                   "_meta": ["codebuddy.ai/toolName": "Bash", "codebuddy.ai/rawResponse": [
                                    "exitCode": .int(code), "stdout_bytes": .int(bytes), "stderr_bytes": 0, "interrupted": .bool(interrupted),
                                   ]]]
            let projected = try #require(WorkBuddyTools.presentation(call, previousContent: nil))
            return try #require(ACPMapping.item(projected, workspace: "/project", profile: .workbuddy))
        }
        let suffix = "\nStderr: (empty)\nExit Code: 0\nSignal: (none)\nWall Time: 0.0s"
        #expect(try bash("Stdout: (empty)" + suffix).commandFullOutput == "")
        #expect(try bash("Stdout: (empty)" + suffix, bytes: 7).commandFullOutput == "(empty)")
        let literal = "Stderr: example\nexited with code 37\n"
        let ok = try bash("Stdout: " + literal + suffix, bytes: Int64(literal.utf8.count))
        #expect(ok.commandFullOutput == literal && ok.status == .completed && ok.command?.exitCode == 0)
        let interrupted = try bash("Process stopped", code: 130, interrupted: true)
        #expect(interrupted.commandFullOutput == "Process stopped" && interrupted.status == .interrupted)
        #expect(try bash("Cannot start process", code: 2).status == .failed)
    }

    @Test func uncertainEditCountsAndIncompleteSourceAreNotFabricated() throws {
        let write: JSONValue = ["kind": "edit", "status": "completed", "rawInput": ["file_path": "/project/file"],
                                "rawOutput": ["text": "Successfully overwrote file: /project/file"],
                                "_meta": ["codebuddy.ai/toolName": "Write"]]
        #expect(WorkBuddyTools.changes(write, workspace: "/project") == [FileChangeRecord(path: "file", kind: .modify)])
        let edit: JSONValue = ["kind": "edit", "status": "completed", "rawInput": ["file_path": "/project/file", "replace_all": true],
                               "content": [["type": "diff", "path": "/project/file", "oldText": "one", "newText": "two"]],
                               "_meta": ["codebuddy.ai/toolName": "Edit"]]
        let change = try #require(WorkBuddyTools.changes(edit, workspace: "/project")?.first)
        #expect(change.preview == "-one\n+two" && change.additions == nil && change.deletions == nil)
        let broken = "   1→A\n   3→B\n<system-reminder data-role=\"tool-hint\">Read lines 1-3</system-reminder>"
        #expect(WorkBuddyTools.readSource(broken) == broken)
        let partial = "   3→A\n   4→B\n<system-reminder data-role=\"tool-hint\">[Truncated: 100 more lines]</system-reminder>"
        #expect(WorkBuddyTools.readSource(partial) == "A\nB\n…")
    }

    @Test func nativeTaskSnapshotsTrackProgressAndRetainTheFinalStep() async throws {
        let server = server()
        defer { server.finish() }
        let session = try await open(server)
        let prompt = try await start(session, on: server)
        func task(_ id: String, _ name: String, _ response: JSONValue, status: JSONValue = "completed") {
            sendTool(id, name, kind: "other", input: [:], title: name, result: [
                "status": status, "_meta": ["codebuddy.ai/toolName": .string(name), "codebuddy.ai/rawResponse": response],
            ], on: server)
        }
        let first: JSONValue = ["id": "1", "content": "Inspect", "status": "completed"]
        let second: JSONValue = ["id": "2", "content": "Verify", "status": "in_progress"]
        task("a", "TaskCreate", ["todos": [["id": "1", "content": "Inspect", "status": "pending"]]])
        task("b", "TaskUpdate", ["todos": [.null]], status: "failed")
        task("c", "TaskUpdate", ["todos": [first, second]])
        task("d", "TaskList", ["tasks": [first, second]])
        task("e", "TaskUpdate", ["todos": [], "task": ["id": "2", "subject": "Verify changes", "status": "completed"]])
        task("f", "TaskUpdate", ["todos": [], "deleted": true, "taskId": "1"])
        task("g", "TaskList", ["tasks": []])
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        let events = await collect(session)
        await session.close()
        let plans = events.compactMap { if case let .planUpdated(plan) = $0 { plan } else { nil as PlanDetails? } }
        #expect(plans.map { $0.steps.map(\.text) } == [["Inspect"], ["Inspect", "Verify"], ["Inspect", "Verify changes"], ["Verify changes"], []])
        #expect(plans.map { $0.steps.map(\.status) } == [[.pending], [.completed, .inProgress], [.completed, .completed], [.completed], []])
        let rows = events.compactMap { if case let .itemCompleted(item) = $0 { item } else { nil as AgentItem? } }
        #expect(rows.map(\.nativeID) == ["b"] && rows.first?.status == .failed)
    }

    @Test func usageCountsEachModelRequestOnceAndKeepsContextSeparate() async throws {
        let server = server()
        defer { server.finish() }
        let session = try await open(server)
        func usage(_ message: String, input: Int64) {
            server.update(["sessionUpdate": "usage_update", "used": .int(input), "size": 100000,
                           "_meta": ["codebuddy.ai/messageId": .string(message), "usage": [
                            "inputTokens": .int(input), "outputTokens": 30, "inputTokensDetails": ["cached_tokens": 12],
                            "outputTokensDetails": ["reasoning_tokens": 10],
                           ]]], session: "w")
            server.update(["sessionUpdate": "usage_update", "used": .int(input), "size": 100000,
                           "_meta": ["usage": ["prompt_tokens": .int(input), "completion_tokens": 30]]], session: "w")
        }
        for _ in 0..<2 {
            let prompt = try await start(session, on: server)
            usage("first", input: 152)
            usage("first", input: 152)
            usage("second", input: 250)
            usage("second", input: 252)
            server.reply(to: prompt, result: ["stopReason": "end_turn"])
            let events = await collect(session)
            let totals = events.compactMap { if case let .usageUpdated(value) = $0 { value } else { nil as Usage? } }
            #expect(totals == [Usage(inputTokens: 152, cachedInputTokens: 12, outputTokens: 30, reasoningTokens: 10),
                               Usage(inputTokens: 402, cachedInputTokens: 24, outputTokens: 60, reasoningTokens: 20),
                               Usage(inputTokens: 404, cachedInputTokens: 24, outputTokens: 60, reasoningTokens: 20)])
            #expect(events.last { if case .contextUpdated = $0 { true } else { false } } ==
                .contextUpdated(.init(usedTokens: 252, windowTokens: 100000)))
        }
        await session.close()
    }
}
