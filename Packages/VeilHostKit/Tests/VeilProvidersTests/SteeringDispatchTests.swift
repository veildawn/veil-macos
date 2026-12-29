import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct SteeringDispatchTests {
    private var request: SessionRequest {
        let id = InstanceID.make()
        return SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: "/example",
                              selection: .init(instance: id), runtimeMode: .supervised, environment: [:])
    }

    private func open(_ profile: ACPProfile, _ server: ScriptedACPServer) async throws -> ACPSession {
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        return try await ACPSession.open(rpc: rpc, process: nil, profile: profile, request: request)
    }

    @Test func olderAgentsRequireUpdateInsteadOfSilentQueueOnlySessions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cases: [(any ProviderDriver, String)] = [
            (ACPDriver(.kimi), "2.9.1"), (ACPDriver(.antigravity), "1.5.27"), (ACPDriver(.kiro), "3.10.0"),
            (ACPDriver(.grok), "1.0.92"), (ACPDriver(.devin), "3000.17.16"), (OpenCodeDriver(), "2.6.4"),
            (DSHDriver(), "0.3.0-rc.2"),
        ]
        for (driver, version) in cases {
            let path = directory.appendingPathComponent(driver.kind).path
            let arguments = driver.descriptor.versionArguments.joined(separator: " ")
            try "#!/bin/sh\n[ \"$*\" = \"\(arguments)\" ] || exit 1\necho \(version)\n".write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
            let probe = await driver.probe(.init(instanceID: .make(), environment: ["VEIL_AGENT_INSTANCE": "example"], executablePath: path))
            #expect(probe.state == .versionTooLow, "\(driver.kind)")
            #expect(probe.error?.code == VPErrorCode.providerVersionTooLow, "\(driver.kind)")
            #expect(probe.error?.args["minimum"] == driver.descriptor.minimumVersion?.description)
        }
    }

    private var attachmentOnly: TurnInput {
        .init(itemID: .make(), text: "", attachments: [.init(blobID: "", fileName: "a\"\nfile.pdf",
              mediaType: "application/pdf", byteSize: 64, path: "/example/a\"\nfile.pdf")])
    }

    @Test func attachmentsRemainDataAndUnresolvedPathsFail() throws {
        let text = try ProviderMapping.textWithFiles([attachmentOnly])
        let json = try JSONValue.parse(Data(text.utf8))
        #expect(json["attachment"]?["path"]?.string == attachmentOnly.attachments.first?.path)
        #expect(!text.contains("\n"))
        var unresolved = attachmentOnly
        unresolved.attachments[0].path = nil
        #expect(throws: ProviderFailure.self) { try ProviderMapping.textWithFiles([unresolved]) }
    }

    @Test func nativeImageOrReference() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        try png.write(to: file)
        var input = attachmentOnly
        input.attachments.append(.init(blobID: "", fileName: "sample.png", mediaType: "image/png", byteSize: 8, path: file.path))
        let blocks = try #require(ClaudeSession.userContent([input]).array)
        #expect(blocks.count == 2)
        #expect(blocks.first?["source"]?["data"]?.string == png.base64EncodedString())
        #expect(blocks.last?["text"]?.string?.contains("file.pdf") == true)
        let fallback = try ProviderMapping.prompt([input], imageLimit: 4)
        #expect(fallback.images.isEmpty && fallback.text.contains("sample.png"))
    }

    @Test func unreadableVideoKeepsOriginalReference() async {
        var input = attachmentOnly
        input.attachments[0].mediaType = "video/mp4"
        let blocks = await CodexMapping.mediaInput([input]).array ?? []
        #expect(blocks.count == 1)
        #expect(blocks.first?["text"]?.string?.contains("file.pdf") == true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_VIDEO"] != nil))
    func sampledVideoKeepsPathAndBoundedFrames() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["VEIL_TEST_VIDEO"])
        let file = AttachmentRef(blobID: "", fileName: "example.mp4", mediaType: "video/mp4", byteSize: 0, path: path)
        let input = TurnInput(itemID: .make(), text: "", attachments: [file, file, file])
        let blocks = await CodexMapping.mediaInput([input]).array ?? []
        #expect(blocks.filter { $0["text"]?.string?.contains("attachment") == true }.count == 3)
        #expect(blocks.filter { $0["text"]?.string?.contains("sampleSeconds") == true }.count == 8)
        #expect(blocks.filter { $0["url"]?.string?.hasPrefix("data:image/jpeg;base64,") == true }.count == 8)
    }

    @Test(arguments: [JSONValue.object(["steered": true, "ownerRequestId": "run"]),
                      ["steered": false, "reason": "idle"], [:]])
    func workBuddyMidTurnInput(reply: JSONValue) async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1],
            "session/new": ["sessionId": "s"], "session/set_mode": [:], "session/steer": reply,
        ])
        defer { server.finish() }
        let session = try await open(.workbuddy, server)
        try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: "first")],
                                          selection: request.selection, runtimeMode: .supervised))
        try #require(session.capabilities.steer)
        let input = TurnInput(itemID: .make(), text: "second")
        switch reply["steered"]?.bool {
        case true:
            try await session.steer(input)
        case false:
            await #expect(throws: ProviderFailure(VPErrorCode.threadNotRunning)) { try await session.steer(input) }
        case nil:
            await #expect(throws: SteeringError.self) { try await session.steer(input) }
        }
        let requests = server.requests.withLock { $0 }
        #expect(requests.filter { $0["method"] == "session/prompt" }.count == 1)
        #expect(requests.last?["method"] == "session/steer")
        #expect(requests.last?["params"] == ["sessionId": "s", "contentBlocks": [["type": "text", "text": "second"]]])
        await session.close()
    }

    @Test func negotiatedMethodsAndPayloads() async throws {
        for (profile, method, field) in [(ACPProfile.kiro, "_session/steer", "message"),
                                          (.grok, "_x.ai/interject", "text"),
                                          (OpenCodeDriver.acp, "_session/steering", "prompt")] {
            let server = ScriptedACPServer(answers: [
                "initialize": ["protocolVersion": 1, "_meta": ["steering": ["supported": true]],
                               "agentCapabilities": ["_meta": ["kiro": ["extensionMethods": ["_kiro/session/compact"]]]]],
                "session/new": ["sessionId": "s"], method: profile.kind == "kiro" ? ["queued": true, "messageId": "steer-1"] : ["outcome": "injected", "accepted": true],
            ])
            defer { server.finish() }
            let session = try await open(profile, server)
            #expect(session.capabilities.steer)
            session.state.withLock { $0.turn = "first"; $0.followUps = [] }
            try await session.steer(.init(itemID: .make(), text: "second"))
            let message = try #require(server.requests.withLock { $0.last })
            #expect(message["method"]?.string == method)
            #expect(message["params"]?["sessionId"] == "s")
            let value = message["params"]?[field]
            #expect((value?.string ?? value?.array?.first?["text"]?.string) == "second")
            try await session.steer(attachmentOnly)
            let sent = try #require(server.requests.withLock { $0.last?["params"]?[field] })
            if profile.kind == "opencode" {
                #expect(sent.array?.first?["type"] == "resource_link")
            } else {
                #expect(sent.string?.contains("file.pdf") == true)
            }
        }
    }

    @Test func missingNegotiationAndRejection() async throws {
        for profile in [ACPProfile.kiro, .devin, .antigravity, OpenCodeDriver.acp, .kimi] {
            #expect(!profile.canSteer(ACPMapping.features(["agentInfo": ["version": "1.5.27"]])))
        }
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "_meta": ["steering": ["supported": true]]],
            "session/new": ["sessionId": "s"], "_session/steering": ["outcome": "promptRequired"],
        ])
        defer { server.finish() }
        let session = try await open(OpenCodeDriver.acp, server)
        session.state.withLock { $0.turn = "first"; $0.followUps = [] }
        await #expect(throws: ProviderFailure.self) { try await session.steer(.init(itemID: .make(), text: "second")) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [ACPProfile.antigravity, .devin], [false, true])
    func concurrentPromptAcceptsAnotherSteerAfterThePreviousReply(profile: ACPProfile, interrupt: Bool) async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentInfo": ["version": "1.6.1"],
                           "agentCapabilities": ["_meta": ["cognition.ai/midTurnPrompts": true]]],
            "session/new": ["sessionId": "s"], "session/set_mode": [:],
        ])
        defer { server.finish() }
        let session = try await open(profile, server)
        try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: "first")],
                                          selection: request.selection, runtimeMode: .supervised))
        func prompts() -> [JSONValue] {
            server.requests.withLock { $0.filter { $0["method"] == "session/prompt" } }
        }
        try await session.steer(.init(itemID: .make(), text: "second"))
        // agy 1.6.1 answers the previous prompt while the new one is still running.
        try #require(prompts().count == 2)
        server.reply(to: prompts()[0], result: ["stopReason": "end_turn", "usage": ["outputTokens": 1]])
        var events = session.events.makeAsyncIterator()
        while let event = await events.next() {
            if case .usageUpdated = event.event { break }
        }
        try await session.steer(.init(itemID: .make(), text: "third"))
        let sent = prompts()
        #expect(sent.map { $0["params"]?["prompt"]?.array?.first?["text"]?.string } == ["first", "second", "third"])
        try #require(sent.count == 3)
        server.reply(to: sent[1], result: ["stopReason": "end_turn"])
        if interrupt { try await session.interrupt() }
        let reason: JSONValue = interrupt ? "cancelled" : "end_turn"
        server.reply(to: sent[2], result: ["stopReason": reason, "usage": ["outputTokens": 3]])
        var usage: Usage?
        var completion: TurnOutcome?
        while let event = await events.next() {
            if case let .usageUpdated(value) = event.event { usage = value }
            if case let .turnCompleted(outcome) = event.event {
                completion = outcome
                break
            }
        }
        #expect(completion == (interrupt ? .interrupted : .completed))
        #expect(usage?.outputTokens == 3)
        await #expect(throws: ProviderFailure.self) { try await session.steer(.init(itemID: .make(), text: "too late")) }
        #expect(prompts().count == 3)
    }

    @Test func lateRejectionRetainsOriginalInputBeforeCompletion() async throws {
        for profile in [ACPProfile.devin, .antigravity] {
            let server = ScriptedACPServer(answers: [
                "initialize": ["protocolVersion": 1, "agentInfo": ["version": "1.5.31"],
                               "agentCapabilities": ["_meta": ["cognition.ai/midTurnPrompts": true]]],
                "session/new": ["sessionId": "s"], "session/set_mode": [:],
            ])
            defer { server.finish() }
            let session = try await open(profile, server)
            try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: "first")],
                                              selection: request.selection, runtimeMode: .supervised))
            let issued = TurnInput(itemID: .make(), text: "original")
            try await session.steer(.init(itemID: issued.itemID, text: "expanded"), issued: issued)
            let prompts = server.requests.withLock { $0.filter { $0["method"] == "session/prompt" } }
            try #require(prompts.count == 2)
            server.reply(to: prompts[0], result: ["stopReason": "end_turn"])
            server.reply(to: prompts[1], error: ["code": -32600, "message": "busy"])
            var rejected: TurnInput?
            for await event in session.events {
                if case let .steerRejected(input) = event.event { rejected = input }
                if case .turnCompleted = event.event { break }
            }
            #expect(rejected == issued)
        }
    }

    @Test(arguments: [false, true]) func claudeCoalescedOrSeparateResult(coalesced: Bool) async throws {
        let (stream, input) = AsyncStream<Data>.makeStream()
        defer { input.finish() }
        let connection = ClaudeConnection(input: stream, writer: { _ in true })
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "s", request: request)
        session.state.withLock { $0.turn = "first" }
        try await session.steer(.init(itemID: .make(), text: "second"))
        let key = try #require(session.state.withLock { $0.pendingSteers.first })
        let started: JSONValue = ["type": "command_lifecycle", "state": "started", "command_uuid": .string(key)]
        if coalesced { session.handle(started) }
        session.handle(["type": "result", "is_error": false, "user_message_uuids": ["first"]])
        if !coalesced {
            #expect(session.state.withLock { $0.turn } == "first")
            session.handle(started)
            session.handle(["type": "result", "is_error": false, "user_message_uuids": [.string(key)]])
        }
        #expect(session.state.withLock { $0.turn } == nil)
    }

    @Test func zcodeUsesGuideOnTheActiveSession() async throws {
        let server = ScriptedACPServer(answers: ["v4/command": ["status": "accepted", "result": ["type": "inputAccepted", "delivery": "queue"]]])
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let app = ZCodeAppServer(rpc: rpc, process: nil, observer: nil)
        let session = ZCodeSession(server: app, nativeSessionID: "s", workspace: "/example", instanceID: .make(),
                                   currentMode: "default", catalog: [], currentModel: nil, currentEffort: nil, systemInstructions: nil)
        let input = TurnInput(itemID: .make(), text: "second")
        await #expect(throws: ProviderFailure.self) { try await session.steer(input) }
        session.handle(event: ["type": "turn.started", "turnId": "first"])
        try await session.steer(input)
        let params = try #require(server.requests.withLock { $0.last?["params"] })
        #expect(params["commandId"]?.string == input.itemID.rawValue)
        #expect(params["sessionId"] == "s")
        #expect(params["payload"]?["requestedDelivery"] == "guide")
        #expect(params["payload"]?["text"] == "second")
        try await session.steer(attachmentOnly)
        let guided = try #require(server.requests.withLock { $0.last?["params"]?["payload"] })
        #expect(guided["text"]?.string?.contains("file.pdf") == true)
        #expect(guided["requestedDelivery"] == "guide" && guided["attachments"] == nil)
    }
}
