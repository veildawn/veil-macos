import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct DSHSlashCommandTests {
    private var request: SessionRequest {
        let id = InstanceID.make()
        return SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: "/example",
                              selection: .init(instance: id), runtimeMode: .supervised, environment: [:])
    }

    private func open(_ server: ScriptedACPServer) async throws -> ACPSession {
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        return try await ACPSession.open(rpc: rpc, process: nil, profile: .dsh, request: request)
    }

    private func waitForRequest(_ method: String, on server: ScriptedACPServer) async throws -> JSONValue {
        for _ in 0..<200 {
            if let call = server.requests.withLock({ $0.first { $0["method"]?.string == method } }) { return call }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Missing \(method) message")
        return .null
    }

    private func startTurn(_ session: ACPSession, _ text: String) async throws {
        try await session.startTurn(TurnStart(turnID: TurnID("trn_dsh"), input: [TurnInput(itemID: .make(), text: text)],
                                              selection: request.selection, runtimeMode: .supervised))
    }

    @Test func bridgeCommandsArePublishedToSession() async throws {
        let server = ScriptedACPServer(answers: ["initialize": ["protocolVersion": 1], "session/new": ["sessionId": "s"]])
        defer { server.finish() }
        let session = try await open(server)
        _ = try await waitForRequest("_veil/commandList", on: server)
        server.notify("_veil/commands", ["sessionId": "s", "commands": [
            ["name": "plan", "description": "Enter or leave plan mode", "input": ["hint": "[off|message]"]],
            ["name": "compact", "description": "Compact older conversation history"],
        ]])
        for await event in session.events {
            if case let .slashCommandsPublished(commands) = event.event {
                #expect(commands.map(\.name) == ["plan", "compact"])
                #expect(commands.first?.kind == .command)
                #expect(commands.first?.inputHint == "[off|message]")
                break
            }
        }
        await session.close()
    }

    @Test func nativeCommandRunsThroughRegistryBridge() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1], "session/new": ["sessionId": "s"],
            "session/prompt": ["stopReason": "end_turn"],
        ])
        defer { server.finish() }
        let session = try await open(server)
        try await startTurn(session, "/plan off")
        let call = try await waitForRequest("_veil/command", on: server)
        #expect(call["params"]?["line"] == "/plan off")
        #expect(call["params"]?["sessionId"] == "s")
        let seq = try #require(call["params"]?["seq"]?.int)

        server.notify("_veil/commandOutput", ["sessionId": "s", "seq": .int(seq), "text": "Plan mode off."])
        server.notify("_veil/commandResult", ["seq": .int(seq), "handled": true, "cancelled": false])

        var texts: [String] = []
        var outcome: TurnOutcome?
        for await event in session.events {
            switch event.event {
            case let .itemCompleted(item) where item.kind == .assistantMessage:
                if let text = item.text { texts.append(text) }
            case let .turnCompleted(value):
                outcome = value
            default:
                break
            }
            if outcome != nil { break }
        }
        #expect(outcome == .completed)
        #expect(texts == ["Plan mode off."])
        let prompts = server.requests.withLock { $0.filter { $0["method"]?.string == "session/prompt" } }
        #expect(prompts.isEmpty)
        await session.close()
    }

    @Test func commandTriggeredModelErrorFailsTurn() async throws {
        let server = ScriptedACPServer(answers: ["initialize": ["protocolVersion": 1], "session/new": ["sessionId": "s"]])
        defer { server.finish() }
        let session = try await open(server)
        try await startTurn(session, "/plan build a parser")
        let call = try await waitForRequest("_veil/command", on: server)
        let seq = try #require(call["params"]?["seq"]?.int)
        server.notify("_veil/commandResult", [
            "seq": .int(seq), "handled": true, "cancelled": false, "error": "model unavailable",
        ])
        for await event in session.events {
            if case let .turnCompleted(outcome) = event.event {
                guard case let .failed(error) = outcome else { Issue.record("Expected failed turn"); break }
                #expect(error.args["message"] == "model unavailable")
                break
            }
        }
        await session.close()
    }

    @Test func unknownSlashCommandFallsBackToPrompt() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1], "session/new": ["sessionId": "s"],
            "session/prompt": ["stopReason": "end_turn"],
        ])
        defer { server.finish() }
        let session = try await open(server)
        try await startTurn(session, "/unknown-thing hello")
        let call = try await waitForRequest("_veil/command", on: server)
        let seq = try #require(call["params"]?["seq"]?.int)
        server.notify("_veil/commandResult", ["seq": .int(seq), "handled": false])

        var outcome: TurnOutcome?
        for await event in session.events {
            if case let .turnCompleted(value) = event.event { outcome = value; break }
        }
        #expect(outcome == .completed)
        let prompts = server.requests.withLock { $0.filter { $0["method"]?.string == "session/prompt" } }
        #expect(prompts.count == 1)
        #expect(prompts.first?["params"]?["prompt"]?.array?.first?["text"]?.string == "/unknown-thing hello")
        await session.close()
    }

    @Test func skillsAndHandoffKeepPromptPath() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1], "session/new": ["sessionId": "s"],
            "session/prompt": ["stopReason": "end_turn"],
        ])
        defer { server.finish() }
        let session = try await open(server)
        var skill = TurnInput(itemID: .make(), text: "/my-skill go")
        skill.skillInput = .leading
        try await session.startTurn(TurnStart(turnID: TurnID("trn_skill"), input: [skill],
                                              selection: request.selection, runtimeMode: .supervised))
        let handoff = [TurnInput(itemID: .make(), text: "Earlier context", handoffFrom: "claude"),
                       TurnInput(itemID: .make(), text: "/plan off")]
        try await session.startTurn(TurnStart(turnID: TurnID("trn_handoff"), input: handoff,
                                              selection: request.selection, runtimeMode: .supervised))
        let prompts = server.requests.withLock { $0.filter { $0["method"]?.string == "session/prompt" } }
        #expect(prompts.count == 2)
        let bridged = server.requests.withLock { $0.filter { $0["method"]?.string == "_veil/command" } }
        #expect(bridged.isEmpty)
        await session.close()
    }

    @Test func harvestCollectsNativeBridgeCommands() async throws {
        let server = ScriptedACPServer(
            answers: ["initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
                      "session/new": ["sessionId": "s", "configOptions": [
                          ["id": "model", "category": "model", "type": "select", "currentValue": "m1",
                           "options": [["value": "m1", "name": "M1"]]],
                      ]]],
            lateNotifications: [("_veil/commands", ["sessionId": "s", "commands": [
                ["name": "goal", "description": "Set or view the goal", "input": ["hint": "[objective]"]],
            ]])]
        )
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        var profile = ACPProfile.dsh
        profile.probeModelOptions = false
        let harvested = try await ACPDriver.harvestResult(rpc: rpc, profile: profile, workspace: "/tmp/harvest",
                                                         instance: InstanceID("pin_dsh"), commandGrace: .milliseconds(200))
        #expect(harvested.slashCommands.map(\.name) == ["goal"])
        #expect(harvested.slashCommands.first?.inputHint == "[objective]")
    }
}
