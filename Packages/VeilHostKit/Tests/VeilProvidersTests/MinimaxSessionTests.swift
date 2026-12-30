import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct MinimaxSessionTests {
    private let instance = InstanceID.make()

    @Test func customProviderErrorsAreOmittedFromProtocolTrace() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        do {
            let trace = try #require(ProtocolTrace(path: path.path))
            let failure: JSONValue = ["error": ["message": "BYOK provider custom_provider:veil upstream error: 401 Unauthorized: fixture-value"]]
            trace.record(direction: "in", try failure.serialized())
            trace.record(direction: "in", try JSONValue.object(["sessionUpdate": "usage_update"]).serialized())
        }
        let trace = try String(contentsOf: path, encoding: .utf8)
        #expect(trace.contains("usage_update"))
        #expect(!trace.contains("fixture-value"))
    }

    @Test func customProviderRejectionDoesNotPromptForMiniMaxLogin() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1],
            "session/new": ["sessionId": "s", "configOptions": [
                ["id": "permissionMode", "type": "select", "category": "_permission", "currentValue": "default"],
            ]],
        ])
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let selection = ModelSelection(instance: instance)
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/work",
                                     selection: selection, runtimeMode: .supervised, environment: [:])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .minimax, request: request)
        let prefix = "Internal error: MiniMax Code Runtime failed: BYOK provider custom_provider:veil upstream error: "
        let cases: [(String, String, String?)] = [
            (prefix + "401 Invalid API Key: fixture-value", VPErrorCode.providerTurnFailed, "invalid_api_key"),
            (prefix + "403 Permission denied", VPErrorCode.providerTurnFailed, "forbidden"),
            (prefix + "404 The model demo does not exist", VPErrorCode.providerModelUnavailable, nil),
            (prefix + "404 Unknown path", VPErrorCode.providerTurnFailed, nil),
            ("Authentication required", VPErrorCode.providerNotLoggedIn, nil),
        ]
        for (message, code, reason) in cases {
            try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .supervised))
            let prompt = try #require(server.requests.withLock { $0.last(where: { $0["method"] == "session/prompt" }) })
            server.reply(to: prompt, error: ["code": -32603, "message": .string(message)])
            for await event in session.events {
                guard case .turnCompleted(let result) = event.event else { continue }
                guard case .failed(let error) = result else { Issue.record("Expected a failed prompt"); break }
                #expect(error.code == code)
                #expect(error.args["reason"] == reason)
                #expect(error.recovery.isEmpty == (code != VPErrorCode.providerNotLoggedIn))
                #expect(!error.args.values.contains { $0.contains("fixture-value") })
                break
            }
        }
        await session.close()
    }

    @Test func missingResourceMustMatchTheSessionBeingResumed() async throws {
        for uri in ["mvs_gone", "file:///work/missing"] {
            let server = ScriptedACPServer(answers: [
                "initialize": ["protocolVersion": 1, "agentCapabilities": ["sessionCapabilities": ["resume": [:]]]],
            ])
            defer { server.finish() }
            let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
            let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/work",
                                         selection: ModelSelection(instance: instance), runtimeMode: .supervised,
                                         resumeNativeSessionID: "mvs_gone", environment: [:])
            let task = Task { try await ACPSession.open(rpc: rpc, process: nil, profile: .minimax, request: request) }
            let requests = await server.waitForRequests(2)
            let resume = try #require(requests.first { $0["method"] == "session/resume" })
            server.reply(to: resume, error: ["code": -32002, "message": .string("Resource not found: " + uri),
                                             "data": ["uri": .string(uri)]])
            do {
                _ = try await task.value
                Issue.record("Missing session accepted")
            } catch let failure as ProviderFailure {
                #expect(failure.error.code == (uri == "mvs_gone" ? VPErrorCode.providerSessionLost : VPErrorCode.providerTurnFailed))
            }
        }
    }

    @Test func resumeKeepsAccountDefaultsAndSeparatesSteeredMessages() async throws {
        let options: JSONValue = [
            ["id": "permissionMode", "type": "select", "category": "_permission", "currentValue": "default"],
            ["id": "model", "type": "select", "category": "model", "currentValue": "other", "options": [
                ["value": "base"], ["value": "other", "_meta": ["minimax-code/model": [
                    "variant": "thinking", "thinking": ["mode": "forced_on", "defaultEffort": "default", "effortOptions": ["default", "high"]],
                ]]],
            ]],
            ["id": "thinkingEffort", "type": "select", "category": "thought_level", "currentValue": "high",
             "options": [["value": "default"], ["value": "high"]]],
        ]
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["sessionCapabilities": ["resume": [:]]]],
            "session/resume": ["configOptions": options],
            "session/set_config_option": [:],
        ])
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let selection = ModelSelection(instance: instance, model: "other")
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/work",
                                     selection: selection, runtimeMode: .supervised, resumeNativeSessionID: "s", environment: [:])
        request.defaultModelID = "base"
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .minimax, request: request)
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .supervised))
        let sent = await server.waitForRequests(4)
        let prompt = try #require(sent.first { $0["method"] == "session/prompt" })
        #expect(sent.contains { $0["params"]?["configId"] == "thinkingEffort" && $0["params"]?["value"] == "default" })
        // Two assistant messages delivered in one prompt after mcode/session/steer.
        for (id, text) in [("a", "VEIL"), ("a", "_OK"), ("b", "SECOND"), ("b", "_OK")] {
            server.update(["sessionUpdate": "agent_message_chunk", "messageId": .string(id),
                           "content": ["type": "text", "text": .string(text)]], session: "s")
        }
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        var replies: [String: String] = [:]
        var observed = false
        for await event in session.events {
            if case .modelsPublished = event.event {
                Issue.record("A restored session must not replace account defaults")
            }
            if case .modelOptionsObserved(let models) = event.event {
                observed = true
                #expect(models.contains { $0.id == "other" && $0.defaultEffort == "default" })
            }
            if case .textDelta(let id, .assistantMessage, let text) = event.event { replies[id, default: ""] += text }
            if case .turnCompleted = event.event { break }
        }
        #expect(observed)
        #expect(Set(replies.values) == ["VEIL_OK", "SECOND_OK"])
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: ModelSelection(instance: instance),
                                              runtimeMode: .supervised))
        let next = server.requests.withLock { Array($0.dropFirst(sent.count)) }
        #expect(next.contains { $0["params"]?["configId"] == "model" && $0["params"]?["value"] == "base" })
        if let prompt = next.last { server.reply(to: prompt, result: ["stopReason": "end_turn"]) }
        await session.close()
    }
}
