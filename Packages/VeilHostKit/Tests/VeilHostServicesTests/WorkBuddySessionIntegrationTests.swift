import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
@testable import VeilHostServices

/// Exercise the installed CLI through a disposable host without probing or
/// changing any of the user's instances, accounts, or local model settings.
private struct LocalWorkBuddy: ProviderDriver {
    let kind = "workbuddy"
    let executable: String
    let environment: [String: String]
    let driver = ACPDriver(.workbuddy)
    var declaredCapabilities: Capabilities { driver.declaredCapabilities }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        ProbeResult(state: .ready, version: "2.192.0", executablePath: executable, capabilities: declaredCapabilities,
                    models: [.init(id: "custom-local:fixture", isDefault: true)])
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        var local = request
        local.environment = environment
        local.environment["VEIL_AGENT_INSTANCE"] = request.instanceID.rawValue
        local.executablePath = executable
        return try await driver.openSession(local)
    }
}

@Suite(.serialized) struct WorkBuddySessionIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_WORKBUDDY_CLI"] != nil),
          .timeLimit(.minutes(1)), arguments: [false, true])
    func questionAndRetryThroughTheHost(restart: Bool) async throws {
        let fixture = Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(atPath: fixture.directory) }
        let repo = try await fixture.repository()
        let existing = repo + "/原始 file.txt"
        try "Before\r\n".write(toFile: existing, atomically: true, encoding: .utf8)
        let home = URL(fileURLWithPath: fixture.directory).appendingPathComponent("home")
        let config = home.appendingPathComponent(".codebuddy")
        try fm.createDirectory(at: config.appendingPathComponent("auth"), withIntermediateDirectories: true)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let server = try LoopbackHTTPServer { req in
            guard req.path == "/v1/chat/completions", let body = try? JSONValue.parse(req.body) else { return .text(404, "") }
            let number = body["tools"]?.array?.isEmpty == false ? calls.withLock {
                $0.append(String(decoding: req.body, as: UTF8.self))
                return $0.count
            } : 0
            if number > 0, String(decoding: req.body, as: UTF8.self).contains("VEIL_TEST_BAD_MODEL_KEY") {
                let error = #"{"error":{"message":"Invalid API Key: fixture-value","type":"invalid_request_error","code":"401"}}"#
                return .text(401, error, type: "application/json")
            }
            let tool: (String, JSONValue)? = switch number {
            case 1: ("AskUserQuestion", ["questions": [
                ["question": "Which type?", "header": "Type", "multiSelect": false,
                 "options": [["label": "One", "description": "First"], ["label": "Two", "description": "Second"]]],
            ]])
            case 2: ("Bash", ["command": "printf 'failed output\\n'; exit 7", "description": "Check exit status"])
            case 3: ("Write", ["file_path": .string(repo + "/new.txt"), "content": "Test\n"])
            case 4: ("Read", ["file_path": .string(existing)])
            case 5: ("Write", ["file_path": .string(existing), "content": "After\nAnother line\n"])
            default: nil
            }
            let delta: JSONValue
            if let (name, args) = tool, let json = try? args.serialized() {
                delta = ["role": "assistant", "content": .null, "tool_calls": [
                    ["index": 0, "id": .string("step\(number)"), "type": "function",
                     "function": ["name": .string(name), "arguments": .string(String(decoding: json, as: UTF8.self))]],
                ]]
            } else { delta = ["role": "assistant", "content": "Finished"] }
            let id = JSONValue.string("model-\(number)")
            let start: JSONValue = ["id": id, "object": "chat.completion.chunk", "model": "fixture",
                                    "choices": [["index": 0, "delta": delta, "finish_reason": .null]]]
            let end: JSONValue = ["id": id, "object": "chat.completion.chunk", "model": "fixture",
                                  "choices": [["index": 0, "delta": [:], "finish_reason": tool == nil ? "stop" : "tool_calls"]],
                                  "usage": ["prompt_tokens": 152, "completion_tokens": 3, "total_tokens": 155]]
            guard let sse = try? [start, end].map({ "data: " + String(decoding: try $0.serialized(), as: UTF8.self) + "\n\n" }).joined()
            else { return .text(500, "") }
            return .text(200, sse + "data: [DONE]\n\n", type: "text/event-stream")
        }
        defer { server.stop() }
        let url = "http://127.0.0.1:\(server.port)"
        let models: JSONValue = ["models": [
            ["id": "fixture", "name": "fixture", "vendor": "OpenAI", "url": .string(url + "/v1/chat/completions"),
             "apiKey": "local-test-only", "maxInputTokens": 100000, "maxOutputTokens": 8192, "supportsToolCall": true],
        ], "availableModels": ["fixture"]]
        try models.serialized().write(to: config.appendingPathComponent("models.json"))
        let env = ProcessInfo.processInfo.environment
        let driver = LocalWorkBuddy(executable: try #require(env["VEIL_TEST_WORKBUDDY_CLI"]), environment: [
            "PATH": env["PATH"] ?? "/usr/bin:/bin", "HOME": home.path, "TMPDIR": home.path + "/",
            "CODEBUDDY_CONFIG_DIR": config.path, "CODEBUDDY_BASE_URL": url, "CODEBUDDY_API_KEY": "ck_offline_test_key",
            "CODEBUDDY_AUTH_FILE_PATH": config.appendingPathComponent("auth/session.info").path, "CODEBUDDY_INTERNET_ENVIRONMENT": "internal",
            "DISABLE_TELEMETRY": "1", "DISABLE_AUTOUPDATER": "1",
        ])
        var configuration = fixture.configuration(others: [driver])
        configuration.apiKeyVault = InMemorySecretVault()
        configuration.secretVault = InMemorySecretVault()
        configuration.inboundMCPSecretVault = InMemorySecretVault()
        var host = try await VeilHost.start(configuration)
        do {
            try await host.probeProviders()
            var client = try await fixture.client()
            defer { client.close() }
            let providers: VPProviderListResponse = try await client.call(.providerList)
            let instance = try #require(providers.providers.first { $0.driver == driver.kind })
            let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
            let turn: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
                $0.projectID = project.projectID
                $0.workspaceMode = .main
                $0.selection.instanceID = instance.id
                $0.selection.model = "custom-local:fixture"
                $0.runtimeMode = .fullAccess
                $0.initialMessage.text = "VEIL_DROP_PROMPT"
            })
            let subscription = VPThreadSubscribeRequest.with { $0.threadID = turn.threadID }
            var sub = client.subscribe(.threadSubscribe, subscription)
            func followThread(_ model: ThreadModel, until condition: @escaping @Sendable (ThreadModel) -> Bool) async throws -> ThreadModel {
                try await follow(sub.items, into: model, timeout: .seconds(20), apply: { model, item in
                    model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
                }, until: condition)
            }
            let waiting = try await followThread(ThreadModel()) { !$0.openRequests.isEmpty || $0.turns[turn.turnID]?.status == .failed }
            let question = try #require(waiting.openRequests.first)
            #expect(question.kind == .question && question.questions.first?.id == "q_0")
            let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
                $0.requestID = question.id
                $0.decision.kind = .answer
                $0.decision.answers = [.with { $0.questionID = "q_0"; $0.values = ["Two"] }]
            })
            let done = try await followThread(waiting) { $0.turns[turn.turnID]?.status == .completed && $0.thread?.settling == false }
            #expect(done.recentDecisions.first?.delivery == .confirmed)
            #expect(done.openRequests.isEmpty)
            #expect(done.timeline.contains { $0.kind == .command && $0.status == .failed && $0.command.exitCode == 7 })
            let edits = done.timeline.filter { $0.kind == .fileChange && $0.status == .completed }.flatMap(\.fileChanges)
            #expect(edits.map(\.path) == ["new.txt", "原始 file.txt"])
            #expect(edits.map(\.kind) == [.add, .modify])
            #expect(edits.map(\.additions) == [1, 2])
            #expect(edits.map(\.deletions) == [0, 1])
            #expect(done.turns[turn.turnID]?.rollbackSessionID.isEmpty == false)
            #expect(fm.fileExists(atPath: repo + "/new.txt"))
            #expect(try String(contentsOfFile: existing, encoding: .utf8) == "After\r\nAnother line\r\n")
            if restart {
                client.close()
                await host.shutdown()
                host = try await VeilHost.start(configuration)
                try await host.probeProviders()
                client = try await fixture.client()
                sub = client.subscribe(.threadSubscribe, subscription)
            }
            let result: VPThreadRollbackResponse = try await client.call(.threadRollback, VPThreadRollbackRequest.with {
                $0.threadID = turn.threadID
                $0.targetTurnID = turn.turnID
                $0.restoreFiles = true
            })
            #expect(result.rolledBackTurns == 1)
            #expect(!fm.fileExists(atPath: repo + "/new.txt"))
            #expect(try String(contentsOfFile: existing, encoding: .utf8) == "Before\r\n")
            let next: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = turn.threadID
                $0.message.text = "VEIL_FRESH_PROMPT"
            })
            let fresh = try await followThread(restart ? ThreadModel() : done) {
                $0.turns[next.turnID]?.status == .completed && $0.thread?.settling == false
            }
            let (first, last) = calls.withLock { ($0.first ?? "", $0.last ?? "") }
            #expect(last.contains("VEIL_FRESH_PROMPT") && !last.contains("VEIL_DROP_PROMPT"))
            for body in [first, last] {
                let messages = try JSONValue.parse(Data(body.utf8))["messages"]?.array ?? []
                let roles = try messages.compactMap { message -> String? in
                    let text = String(decoding: try message.serialized(), as: UTF8.self)
                    return text.contains(BranchGuard.instructions) ? message["role"]?.string : nil
                }
                #expect(roles == ["system"])
            }
            let rejected: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = turn.threadID
                $0.message.text = "VEIL_TEST_BAD_MODEL_KEY"
            })
            let failed = try await followThread(fresh) { $0.turns[rejected.turnID]?.status == .failed && $0.thread?.settling == false }
            let error = try #require(failed.turns[rejected.turnID]?.error)
            #expect(error.code == VPErrorCode.providerTurnFailed)
            #expect(error.args["reason"] == "invalid_api_key")
            #expect(!error.args.values.contains { $0.contains("fixture-value") })
            #expect(failed.thread?.status == .failed)
            await host.shutdown()
        } catch {
            await host.shutdown()
            throw error
        }
    }
}
