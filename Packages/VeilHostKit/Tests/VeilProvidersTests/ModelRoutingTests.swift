import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
@testable import VeilProviders

/// Exercise the actual CLI wire formats without a vendor key, a user profile
/// or a remote inference request. Each endpoint accepts only its own model.
@Suite struct ModelRoutingTests {
    private let paths = ["chat": "/chat/v1/chat/completions", "answer": "/answer/v1/responses", "claude": "/anthropic/v1/messages"]

    private func fixture(_ observed: OSAllocatedUnfairLock<Set<String>>) throws -> LoopbackHTTPServer {
        try LoopbackHTTPServer { request in
            guard let json = try? JSONValue.parse(request.body), let id = json["model"]?.string,
                  self.paths[id] == request.path || (id == "claude" && request.path == "/anthropic/v1/messages?beta=true"),
                  request.headers["authorization"] == "Bearer fixture-key" else {
                Issue.record("Unexpected route or authorization at \(request.path)")
                return .text(400, "Unexpected route")
            }
            observed.withLock { _ = $0.insert(id) }
            let stream: String
            switch id {
            case "claude":
                #expect(request.headers["x-api-key"] == nil)
                #expect(request.headers["anthropic-version"] != nil)
                stream = #"""
                event: message_start
                data: {"type":"message_start","message":{"id":"msg_fixture","type":"message","role":"assistant","model":"claude","content":[],"usage":{"input_tokens":1,"output_tokens":0}}}

                event: content_block_start
                data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

                event: content_block_delta
                data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}

                event: content_block_stop
                data: {"type":"content_block_stop","index":0}

                event: message_delta
                data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":1}}

                event: message_stop
                data: {"type":"message_stop"}
                """#
            case "answer":
                stream = #"""
                event: response.created
                data: {"type":"response.created","response":{"id":"resp_fixture","model":"answer","object":"response","status":"in_progress","output":[]}}

                event: response.output_item.added
                data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","role":"assistant","id":"msg_fixture","content":[]}}

                event: response.content_part.added
                data: {"type":"response.content_part.added","item_id":"msg_fixture","output_index":0,"content_index":0,"part":{"type":"output_text","text":"","annotations":[]}}

                event: response.output_text.delta
                data: {"type":"response.output_text.delta","item_id":"msg_fixture","output_index":0,"content_index":0,"delta":"Hello"}

                event: response.output_item.done
                data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","role":"assistant","id":"msg_fixture","content":[{"type":"output_text","text":"Hello","annotations":[]}]}}

                event: response.completed
                data: {"type":"response.completed","response":{"id":"resp_fixture","model":"answer","object":"response","status":"completed","output":[{"type":"message","role":"assistant","id":"msg_fixture","content":[{"type":"output_text","text":"Hello","annotations":[]}]}],"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
                """#
            default:
                stream = #"""
                data: {"id":"example","object":"chat.completion.chunk","created":1,"model":"chat","choices":[{"index":0,"delta":{"role":"assistant","content":"Hello"},"finish_reason":null}]}

                data: {"id":"example","object":"chat.completion.chunk","created":1,"model":"chat","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

                data: [DONE]
                """#
            }
            return .text(200, stream + "\n\n", type: "text/event-stream")
        }
    }

    private func mixed(_ base: String) throws -> PiCustomProvider {
        var input = CustomModelProvider(baseURL: "", api: "", manualModelIDs: ["chat", "answer", "claude"], anthropicBearer: true)
        input.modelAPIs = ["chat": ["openai-completions"], "answer": ["openai-responses"], "claude": ["anthropic-messages"]]
        let config = try PiCustomProvider.explicitConfiguration(input, addresses: [
            "openai-completions": base + "/chat/v1", "openai-responses": base + "/answer/v1",
            "anthropic-messages": base + "/anthropic/v1",
        ], shared: true)
        return PiCustomProvider(id: "veil-fixture", config: config, modelIDs: input.manualModelIDs, usesKey: true)
    }

    @Test func mixedRelayUsesVerifiedDestinationsAndHeaders() async throws {
        let observed = OSAllocatedUnfairLock(initialState: Set<String>())
        let server = try fixture(observed)
        defer { server.stop() }
        let provider = try mixed("http://127.0.0.1:\(server.port)")
        var env = [provider.variable: "fixture-key"]
        let relay = try #require(try ProviderRelay.start(for: [provider], environment: &env)[provider.id])
        defer { relay.stop() }
        let token = try #require(env[provider.variable])
        #expect(token != "fixture-key")
        for (id, path) in paths {
            let relative = String(path.split(separator: "/", maxSplits: 2).last!)
            var request = URLRequest(url: try #require(URL(string: relay.baseURL + "/" + relative)))
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": id])
            if id == "claude" { request.setValue(token, forHTTPHeaderField: "x-api-key") }
            else { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
        }
        #expect(observed.withLock { $0 } == Set(paths.keys))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_PI"] == "1"))
    func pi() async throws { try await exercise(PiDriver()) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_DSH"] == "1"))
    func dsh() async throws { try await exercise(DSHDriver()) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_OPENCODE"] == "1"))
    func openCode() async throws { try await exercise(OpenCodeDriver()) }

    private func exercise(_ driver: any ProviderDriver) async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let observed = OSAllocatedUnfairLock(initialState: Set<String>())
        let server = try fixture(observed)
        defer { server.stop() }
        let provider = try mixed("http://127.0.0.1:\(server.port)")
        let instance = InstanceID.make()
        var env = ["HOME": root.path, "TMPDIR": root.path, "VEIL_AGENT_INSTANCE": instance.rawValue,
                   "PI_CODING_AGENT_DIR": root.path + "/.pi/agent", "PI_OFFLINE": "1", "DSH_HOME": root.path + "/.dsh",
                   "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "", provider.variable: "fixture-key"]
        try PiCustomProvider.inject([provider], into: &env, driver: driver.kind)
        func selection(_ id: String) -> ModelSelection {
            let model = driver.kind == "dsh" ? "[\"veil-fixture\",\"\(id)\"]" : "veil-fixture/" + id
            return ModelSelection(instance: instance, model: model)
        }
        let session = try await driver.openSession(SessionRequest(
            threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: root.path,
            selection: selection("chat"), runtimeMode: .supervised, environment: env))
        do {
            for id in provider.modelIDs {
                try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "test")],
                                                      selection: selection(id), runtimeMode: .supervised))
                var text = ""
                loop: for await event in session.events {
                    switch event.event {
                    case let .textDelta(_, .assistantMessage, chunk): text += chunk
                    case .turnCompleted: break loop
                    default: break
                    }
                }
                #expect(text == "Hello", "Missing response for \(driver.kind) / \(id)")
            }
            #expect(observed.withLock { $0 } == Set(paths.keys))
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }
}
