import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

/// Installed CLIs, isolated homes and a loopback model. No account or model credit required.
/// VEIL_LIVE_ROLLBACK=1 swift test --filter ProviderRollbackLiveTests
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VEIL_LIVE_ROLLBACK"] == "1"))
struct ProviderRollbackLiveTests {
    @Test(arguments: ["default", "sonnet"])
    func claudeReceivesForkHistory(model: String) async throws {
        let server = try MockOpenCodeServer { _, path, _ in
            guard path == "/v1/messages" else { return (404, .null) }
            return (200, .string("""
            event: message_start
            data: {"type":"message_start","message":{"id":"msg_test","type":"message","role":"assistant","content":[],"model":"claude-sonnet-4-6","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":12,"output_tokens":1}}}

            event: content_block_start
            data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"OK"}}

            event: content_block_stop
            data: {"type":"content_block_stop","index":0}

            event: message_delta
            data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":1}}

            event: message_stop
            data: {"type":"message_stop"}

            """ + "\n"))
        }
        defer { server.stop() }
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let env = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": home.path,
                   "TMPDIR": home.path, "CLAUDE_CONFIG_DIR": home.path, "ANTHROPIC_BASE_URL": server.baseURL.absoluteString,
                   "ANTHROPIC_API_KEY": "fixture", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"]
        let instance = InstanceID("pin_test")
        let selection = ModelSelection(instance: instance, model: model)
        let session = try await ClaudeDriver().openSession(SessionRequest(threadID: ThreadID("thr_test"), sessionID: SessionID("ses_test"),
            instanceID: instance, workspacePath: home.path, selection: selection, runtimeMode: .supervised, environment: env))
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            await session.close()
        }
        defer { timeout.cancel() }
        let input = [TurnInput(itemID: ItemID("itm_prefix"), text: "fork-history-111", handoffFrom: "claude"),
                     TurnInput(itemID: ItemID("itm_new"), text: "fork-prompt-222")]
        try await session.startTurn(TurnStart(turnID: TurnID("trn_1"), input: input, selection: selection, runtimeMode: .supervised))
        var completed = false
        for await event in session.events {
            if case let .turnCompleted(outcome) = event.event {
                completed = outcome == .completed
                break
            }
        }
        await session.close()
        #expect(completed)
        #expect(server.recordedRequests.contains { request in
            guard let data = try? request.body?.serialized() else { return false }
            let body = String(decoding: data, as: UTF8.self)
            return body.contains("fork-history-111") && body.contains("fork-prompt-222")
        })
    }

    @Test(arguments: ["codex", "pi", "kimi", "dsh"])
    func forkAndSupportedRollback(_ kind: String) async throws {
        let driver = try #require(DriverRegistry.builtInDrivers().first { $0.kind == kind })
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let server = try MockOpenCodeServer { _, path, _ in
            switch path {
            case "/v1/responses":
                return (200, .string("""
                event: response.created
                data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress"}}

                event: response.output_item.done
                data: {"type":"response.output_item.done","item":{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"OK"}]}}

                event: response.completed
                data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[]}}

                """ + "\n"))
            case "/v1/chat/completions":
                return (200, .string("""
                data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1,"model":"test","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":null}]}

                data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1,"model":"test","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

                data: [DONE]

                """ + "\n"))
            default: return (404, .null)
            }
        }
        defer { server.stop() }
        let url = server.baseURL.absoluteString + "/v1"
        let config = kind == "codex" ? """
            model = "gpt-5.4"
            model_provider = "fixture"
            [model_providers.fixture]
            name = "fixture"
            base_url = "\(url)"
            wire_api = "responses"
            """ : """
            default_model = "test"
            [providers.fixture]
            type = "openai"
            base_url = "\(url)"
            api_key = "fixture"
            [models.test]
            provider = "fixture"
            model = "test"
            max_context_size = 200000
            """
        try config.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        let models: JSONValue = ["providers": ["fixture": [
            "api": "openai-completions", "baseUrl": .string(url), "apiKey": "fixture", "models": [["id": "test", "name": "Test"]],
        ]]]
        try models.serialized().write(to: home.appendingPathComponent("models.json"))
        var env = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": home.path,
                   "TMPDIR": home.path, "CODEX_HOME": home.path, "PI_CODING_AGENT_DIR": home.path, "KIMI_CODE_HOME": home.path]
        if kind == "dsh" {
            let custom = try await PiCustomProvider.prepare(id: "veil-test", config: .init(
                baseURL: url, api: "openai-completions", manualModelIDs: ["test"]),
                key: "fixture", manualOnly: true, driver: kind)
            env["VEIL_AGENT_INSTANCE"] = "pin_test"
            env["DSH_HOME"] = home.path
            env[custom.variable] = "fixture"
            try PiCustomProvider.inject([custom], into: &env)
        }
        let instance = InstanceID("pin_test")
        let selection = ModelSelection(instance: instance, model: kind == "pi" ? "fixture/test" : nil)
        func open(_ resume: String? = nil) async throws -> any ProviderSession {
            try await driver.openSession(SessionRequest(threadID: ThreadID("thr_test"), sessionID: SessionID("ses_test"),
                instanceID: instance, workspacePath: home.path, selection: selection, runtimeMode: .supervised,
                resumeNativeSessionID: resume, environment: env))
        }
        let prompts = ["seed-111", "discard-222", "replacement-333", "fresh-444"]
        func ask(_ session: any ProviderSession, _ index: Int, keeping: [Int], handoff: Bool = false) async throws -> String {
            let timeout = Task {
                try await Task.sleep(for: .seconds(30))
                await session.close()
            }
            defer { timeout.cancel() }
            let previous = server.recordedRequests.count
            // A resend has a new input ID. Kimi deduplicates delivery by this key.
            var input = [TurnInput(itemID: ItemID("itm_\(previous)"), text: prompts[index])]
            if handoff {
                input.insert(TurnInput(itemID: ItemID("itm_prefix"), text: prompts[0], handoffFrom: kind), at: 0)
            }
            try await session.startTurn(TurnStart(turnID: TurnID("trn_\(previous)"),
                input: input, selection: selection, runtimeMode: .supervised))
            var boundary: String?
            for await event in session.events {
                switch event.event {
                case let .turnStarted(id): boundary = id
                case let .turnCompleted(outcome):
                    #expect(outcome == .completed)
                    let bodies = server.recordedRequests.dropFirst(previous).compactMap { $0.body }.compactMap { try? $0.serialized() }
                    let body = try #require(bodies.last { $0.range(of: Data(prompts[index].utf8)) != nil })
                    #expect(prompts.indices.filter { body.range(of: Data(prompts[$0].utf8)) != nil } == keeping + [index])
                    #expect(String(decoding: body, as: UTF8.self).components(separatedBy: prompts[index]).count == 2)
                    return try #require(boundary)
                default: break
                }
            }
            Issue.record("No completion for prompt \(index), handoff=\(handoff), requests before send=\(previous)")
            throw CancellationError()
        }

        var session = try await open()
        do {
            if kind != "dsh" {
                let first = try await ask(session, 0, keeping: [])
                let second = try await ask(session, 1, keeping: [0])
                let branch = try await session.rollback(.init(nativeTurnID: second, turns: 1))
                if kind == "pi" {
                    await session.close()
                    let id = try #require(branch)
                    session = try await open(id)
                }
                // Same-model retry: the provider must see exactly one copy.
                let retried = try await ask(session, 1, keeping: [0])
                _ = try await session.rollback(.init(nativeTurnID: retried, turns: 1))
                _ = try await ask(session, 2, keeping: [0])
                _ = try await session.rollback(.init(nativeTurnID: first, turns: 2))
                _ = try await ask(session, 3, keeping: [])
                await session.close()
                session = try await open()
            }
            _ = try await ask(session, 2, keeping: [0], handoff: true)
        } catch {
            await session.close()
            await driver.closeInstance(instance)
            throw error
        }
        await session.close()
        await driver.closeInstance(instance)
    }
}
