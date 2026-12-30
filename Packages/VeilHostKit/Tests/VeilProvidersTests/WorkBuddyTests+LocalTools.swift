import Foundation
import os
import Testing
import VeilEngine
import VeilSystem
@testable import VeilProviders

extension WorkBuddyTests {
    /// A local model drives the real CLI, including its permission RPCs and
    /// persisted history. No account or hosted model is used.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_WORKBUDDY_CLI"] != nil), .timeLimit(.minutes(1)))
    func localCLIToolsQuestionsAndPersistentRewind() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["VEIL_TEST_WORKBUDDY_CLI"])
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("veil-workbuddy-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let workspace = root.appendingPathComponent("project")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = workspace.appendingPathComponent("sample.txt")
        try "Before\nBefore\n".write(to: file, atomically: true, encoding: .utf8)
        let command = "printf 'test output\\n'; exit 7"
        let question: JSONValue = ["questions": [
            ["header": "Type", "question": "Which type?", "multiSelect": false,
             "options": [["label": "One", "description": "First"], ["label": "Two", "description": "Second"]]],
            ["header": "Color", "question": "Which colors?", "multiSelect": true,
             "options": [["label": "Red", "description": "First"], ["label": "Blue", "description": "Second"]]],
        ]]
        let script: [(String, JSONValue)] = [
            ("TaskCreate", ["subject": "Verify sample", "description": "Check the text file", "activeForm": "Checking sample"]),
            ("Read", ["file_path": .string(file.path)]),
            ("Edit", ["file_path": .string(file.path), "old_string": "Before", "new_string": "After", "replace_all": true]),
            ("Bash", ["command": .string(command), "description": "Check status"]),
            ("AskUserQuestion", question),
            ("AskUserQuestion", question),
            ("TaskUpdate", ["taskId": "1", "status": "completed"]),
        ]
        let messages = OSAllocatedUnfairLock(initialState: [(body: String, effort: String?)]())
        let retry = OSAllocatedUnfairLock(initialState: true)
        let mock = try LoopbackHTTPServer { request in
            guard request.path == "/v1/chat/completions", let body = try? JSONValue.parse(request.body) else { return .text(404, "") }
            // The CLI also sends title requests without tools.
            let main = body["tools"]?.array?.isEmpty == false
            if main, retry.withLock({ pending in
                defer { pending = false }
                return pending
            }) {
                return .text(429, #"{"error":{"message":"Rate limit exceeded","type":"rate_limit_error","code":"429"}}"#, type: "application/json")
            }
            let index = main ? messages.withLock {
                $0.append((String(decoding: request.body, as: UTF8.self), body["reasoning_effort"]?.string))
                return $0.count - 2 // first turn is plain text
            } : -1
            let tool = script.indices.contains(index) ? script[index] : nil
            return Self.localReply(index: index, tool: tool)
        }
        defer { mock.stop() }
        let driver = ACPDriver(.workbuddy)
        let instance = InstanceID.make()
        let selection = ModelSelection(instance: instance, model: "custom-local:test-two")
        var environment = try Self.localEnvironment(home: root.appendingPathComponent("home"), url: "http://127.0.0.1:\(mock.port)", instance: instance)
        environment["CODEBUDDY_API_KEY"] = "ck_offline_test_key"
        environment["CODEBUDDY_INTERNET_ENVIRONMENT"] = "internal"
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: workspace.path,
                                     selection: selection, runtimeMode: .supervised, systemInstructions: "VEIL_SYSTEM_MARKER",
                                     environment: environment, executablePath: path)
        func run(_ session: any ProviderSession, _ text: String, effort: String? = nil) async throws -> [AgentEvent] {
            var model = selection
            model.options["effort"] = effort
            try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: text)], selection: model, runtimeMode: .supervised))
            var events: [AgentEvent] = []
            var asked = 0
            for await frame in session.events {
                events.append(frame.event)
                if case .turnCompleted = frame.event { break }
                guard case let .requestOpened(req) = frame.event else { continue }
                let decision: RequestDecision
                if req.kind == .question {
                    asked += 1
                    #expect(req.questions.map(\.id) == ["q_0", "q_1"])
                    decision = asked == 1
                        ? .init(kind: .answer, answers: [.init(questionID: "q_0", values: ["One"]),
                                                        .init(questionID: "q_1", values: ["Red", "Blue"])])
                        : .init(kind: .decline, feedback: "VEIL_KEEP_CURRENT_CHOICES")
                } else if (req.kind == .commandApproval && req.command == command)
                            || (req.kind == .permissionApproval && req.reason == "Read \(file.path)")
                            || (req.kind == .fileChangeApproval && req.paths == ["sample.txt"]) {
                    decision = .init(kind: .accept)
                } else {
                    Issue.record("Unexpected permission request \(req.kind) \(req.paths)")
                    decision = .init(kind: .decline)
                }
                let receipt = try await session.deliverDecision(requestID: .make(), nativeRequestID: req.nativeID, kind: req.kind, decision: decision)
                if req.kind == .question { #expect(receipt == .confirmed) }
            }
            #expect(events.last == .turnCompleted(.completed))
            return events
        }
        let session = try await driver.openSession(request)
        let context = try await run(session, "/context")
        #expect(messages.withLock { $0.isEmpty })
        #expect(context.contains { if case .textDelta(_, .assistantMessage, _) = $0 { true } else { false } })
        let first = try await run(session, "VEIL_KEEP_MARKER", effort: "low")
        let second = try await run(session, "VEIL_DROP_MARKER")
        await session.close()
        #expect(first.contains { if case let .itemStarted(item) = $0 { item.error?.code == "provider.upstream_retrying" } else { false } })
        #expect(first.contains { if case let .itemCompleted(item) = $0 { item.nativeID == "upstream-retry" } else { false } })
        let id = try #require(context.compactMap { if case let .sessionReady(id) = $0 { id } else { nil as String? } }.first)
        let boundary = try #require(second.compactMap { if case let .turnStarted(id) = $0 { id } else { nil as String? } }.last)
        #expect(ProviderRollback.hasBoundary(driver: "workbuddy", nativeTurnID: boundary))
        let items = second.compactMap { if case let .itemCompleted(item) = $0 { item } else { nil as AgentItem? } }
        #expect(items.first { $0.toolCall?.tool == "Read" }?.toolCall?.resultSummary == "Before\nBefore")
        #expect(items.first { $0.kind == .fileChange }?.fileChanges?.first?.preview == "-Before\n+After")
        let finalEdit = second.compactMap { event -> FileChangeRecord? in
            guard case let .itemUpdated(item) = event, item.status == .completed else { return nil }
            return item.fileChanges?.first
        }.last
        #expect(finalEdit?.additions == 2 && finalEdit?.deletions == 2)
        #expect(finalEdit?.preview?.contains("-Before\n-Before\n+After\n+After") == true)
        let shell = try #require(items.first { $0.kind == .command })
        #expect(shell.status == .failed && shell.command?.exitCode == 7)
        #expect(shell.commandFullOutput == "test output\n" && shell.command?.durationMillis != nil)
        let plans = second.compactMap { if case let .planUpdated(plan) = $0 { plan } else { nil as PlanDetails? } }
        #expect(plans.map { $0.steps.first?.status } == [.pending, .completed])
        let totals = second.compactMap { if case let .usageUpdated(value) = $0 { value } else { nil as Usage? } }
        #expect(totals.last?.inputTokens == 152 * UInt64(script.count + 1))
        #expect(second.filter { if case let .requestOpened(req) = $0 { req.kind == .question } else { false } }.count == 2)
        let history = messages.withLock { $0.last?.body ?? "" }
        #expect(messages.withLock { $0.first?.effort } == "low")
        let restoredEffort = messages.withLock { $0.last?.effort }
        #expect(history.contains("Red, Blue"))
        #expect(history.contains("chose not to answer"))
        #expect(history.contains("VEIL_KEEP_CURRENT_CHOICES"))
        #expect(history.components(separatedBy: "VEIL_SYSTEM_MARKER").count == 2)

        request.resumeNativeSessionID = id
        request.sessionID = .make()
        let restored = try await driver.openSession(request)
        let replacement = try await restored.rollback(.init(nativeTurnID: boundary, turns: 1))
        await restored.close()
        #expect(replacement == nil)
        request.sessionID = .make()
        let reopened = try await driver.openSession(request)
        let after = try await run(reopened, "VEIL_AFTER_MARKER")
        let final = messages.withLock { $0.last?.body ?? "" }
        #expect(restoredEffort == messages.withLock { $0.last?.effort })
        #expect(final.contains("VEIL_KEEP_MARKER") && final.contains("VEIL_AFTER_MARKER"))
        #expect(final.components(separatedBy: "VEIL_SYSTEM_MARKER").count == 2)
        #expect(!final.contains("VEIL_DROP_MARKER") && !final.contains("VEIL_KEEP_CURRENT_CHOICES"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "After\nAfter\n")
        #expect(!after.contains { if case .planUpdated = $0 { true } else { false } })
        try await reopened.compact()
        var phases: [CompactionUpdate.Phase] = []
        for await frame in reopened.events {
            if case let .compaction(update) = frame.event { phases.append(update.phase) }
            if case let .textDelta(_, _, text) = frame.event { #expect(!text.contains("conversation_history_summary")) }
            if case let .turnCompleted(outcome) = frame.event {
                #expect(outcome == .completed)
                break
            }
        }
        await reopened.close()
        #expect(phases == [.started, .completed])
    }

    private static func localReply(index: Int, tool: (String, JSONValue)?) -> LoopbackHTTPServer.Response {
        let delta: JSONValue
        if let (name, input) = tool, let arguments = try? input.serialized() {
            delta = ["role": "assistant", "content": .null, "tool_calls": [
                ["index": 0, "id": .string("call-\(index)"), "type": "function",
                 "function": ["name": .string(name), "arguments": .string(String(decoding: arguments, as: UTF8.self))]],
            ]]
        } else {
            delta = ["role": "assistant", "content": "VEIL_LOCAL_OK"]
        }
        let id = JSONValue.string("local-\(index)")
        let start: JSONValue = ["id": id, "object": "chat.completion.chunk", "model": "test-two",
                                "choices": [["index": 0, "delta": delta, "finish_reason": .null]]]
        let end: JSONValue = ["id": id, "object": "chat.completion.chunk", "model": "test-two",
                              "choices": [["index": 0, "delta": [:], "finish_reason": tool == nil ? "stop" : "tool_calls"]],
                              "usage": ["prompt_tokens": 152, "completion_tokens": 3, "total_tokens": 155]]
        guard let data = try? [start, end].map({ "data: " + String(decoding: try $0.serialized(), as: UTF8.self) + "\n\n" }).joined()
        else { return .text(500, "") }
        return .text(200, data + "data: [DONE]\n\n", type: "text/event-stream")
    }
}
