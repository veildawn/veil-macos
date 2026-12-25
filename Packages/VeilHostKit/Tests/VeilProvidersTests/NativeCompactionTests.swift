import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct NativeCompactionTests {
    private var request: SessionRequest {
        let id = InstanceID.make()
        return SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: "/example",
                              selection: .init(instance: id), runtimeMode: .supervised, environment: [:])
    }

    private func open(_ profile: ACPProfile, _ server: ScriptedACPServer) async throws -> ACPSession {
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        return try await ACPSession.open(rpc: rpc, process: nil, profile: profile, request: request)
    }

    private func checkTurn(_ session: ACPSession, _ expected: TurnOutcome) async {
        var started = false
        for await event in session.events {
            if case .turnStarted = event.event { started = true }
            if case let .turnCompleted(outcome) = event.event {
                #expect(started)
                #expect(outcome == expected)
                return
            }
        }
        Issue.record("Missing compaction result")
    }

    @Test func advertisedCommandsUseOnlyTheBarePrompt() async throws {
        for profile in [ACPProfile.grok, .devin] {
            let server = ScriptedACPServer(answers: [
                "initialize": ["protocolVersion": 1], "session/new": ["sessionId": "s"],
                "session/prompt": ["stopReason": "end_turn"],
            ])
            defer { server.finish() }
            let session = try await open(profile, server)
            #expect(session.capabilities.compaction)
            server.update(["sessionUpdate": "available_commands_update", "availableCommands": [["name": "/compact"]]], session: "s")
            try await session.compact()
            await checkTurn(session, .completed)
            let prompts = server.requests.withLock { $0.filter { $0["method"] == "session/prompt" } }
            #expect(prompts.count == 1)
            #expect(prompts.first?["params"] == ["sessionId": "s", "prompt": [["type": "text", "text": "/compact"]]])
            await session.close()
        }
    }

    @Test func grokCompactionErrorDoesNotBecomeAnOrdinaryReply() {
        let error = JSONRPCConnection.RemoteError(code: -32603, message: "Internal error",
                                                  data: ["kind": "compact_failed", "message": "The request failed"])
        let outcome = ACPMapping.promptOutcome(error, driver: "grok", instance: .make())
        guard case let .failed(failure) = outcome else { Issue.record("Expected a failed turn"); return }
        #expect(failure.args["reason"] == "compact_failed")
    }

    @Test func missingKiroExtensionDoesNotSendAnUnadvertisedPrompt() async throws {
        let server = ScriptedACPServer(answers: ["initialize": ["protocolVersion": 1], "session/new": ["sessionId": "s"]])
        defer { server.finish() }
        let session = try await open(.kiro, server)
        session.handle(.notification(method: "session/update", params: [
            "sessionId": "s", "update": ["sessionUpdate": "available_commands_update", "availableCommands": []],
        ]))
        await #expect(throws: ProviderFailure(VPErrorCode.turnCompactionUnsupported, ["driver": "kiro"])) {
            try await session.compact()
        }
        #expect(server.requests.withLock { $0.count } == 2)
        await session.close()
    }

    @Test(arguments: [true, false])
    func kiroUsesNegotiatedExtension(success: Bool) async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["_meta": [
                "kiro": ["extensionMethods": ["_kiro/session/compact"]],
            ]]],
            "session/new": ["sessionId": "s"], "_kiro/session/compact": ["success": .bool(success)],
        ])
        defer { server.finish() }
        let session = try await open(.kiro, server)
        #expect(session.capabilities.compaction)
        try await session.compact()
        await checkTurn(session, success ? .completed : .failed(DomainError(VPErrorCode.providerTurnFailed,
                                                                          ["driver": "kiro", "reason": "compact_failed"])))
        let call = server.requests.withLock { $0.last }
        #expect(call?["method"] == "_kiro/session/compact")
        #expect(call?["params"] == ["sessionId": "s"])
        await session.close()
    }

    @Test(arguments: ["success", "empty", "cancelled", "failed"])
    func deepSeekWaitsForNativeResult(status: String) async throws {
        let server = ScriptedACPServer(answers: ["initialize": ["protocolVersion": 1], "session/new": ["sessionId": "s"]])
        defer { server.finish() }
        let session = try await open(.dsh, server)
        #expect(session.capabilities.compaction)
        try await session.compact()
        let call = try #require(server.requests.withLock { $0.last })
        #expect(call["method"] == "_veil/compact")
        #expect(call["params"]?["sessionId"] == "s")
        let seq = try #require(call["params"]?["seq"])
        session.handle(.notification(method: "_veil/compactResult", params: .object(["seq": seq, status: true])))
        let outcome: TurnOutcome = switch status {
        case "success": .completed
        case "empty": .failed(DomainError(VPErrorCode.turnNothingToCompact))
        case "cancelled": .interrupted
        default: .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": "dsh", "reason": "compact_failed"]))
        }
        await checkTurn(session, outcome)
        await session.close()
    }

    @Test(arguments: ["accepted", "already_running", "unknown"])
    func zcodeRequiresAcceptanceAndUsesRealTurnEvents(status: String) async throws {
        let peer = ScriptedZCodeServer(answers: [
            "session/create": ["session": ["sessionId": "s"],
                               "settings": ["model": ["current": ["providerId": "p", "modelId": "example"]]]],
            "session/subscribe": [:], "session/compact": ["compact": ["state": .string(status)]], "session/close": [:],
        ])
        let rpc = JSONRPCConnection(input: peer.toClient, writer: { data in
            if let frame = try? JSONValue.parse(Data(data.dropLast())), frame["method"] == "session/compact", status == "accepted" {
                peer.event(["sessionId": "s", "turnId": "t", "type": "turn.failed", "payload": ["error": ["message": "failed"]]])
            }
            return peer.receive(data)
        })
        let server = ZCodeAppServer(rpc: rpc, process: nil, observer: nil)
        let session = try await server.openSession(request)
        #expect(session.capabilities.compaction)
        if status == "accepted" {
            try await session.compact()
            for await event in session.events {
                if case let .turnCompleted(outcome) = event.event {
                    if case .failed = outcome {} else { Issue.record("Acceptance masked the failure") }
                    break
                }
            }
        } else {
            await #expect(throws: ProviderFailure.self) { try await session.compact() }
        }
        let call = peer.requests.withLock { $0.last }
        #expect(call?["method"] == "session/compact")
        #expect(call?["params"]?["sessionId"] == "s")
        #expect(call?["params"]?["inputId"]?.string?.isEmpty == false)
        await session.close()
    }
}
