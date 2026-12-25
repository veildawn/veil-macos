import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

/// Exercises skill + handoff switching through the real VP routes, engine,
/// effect executor and session manager without a Unix socket (in-process).
@Suite(.serialized) struct SkillHandoffEndToEndTests {
    private func rawCall(_ host: VeilHost, _ op: VPOperation, _ payload: Data) async throws -> Data {
        let bytes = try await host.context.call(op, payload: payload, commandID: CommandID.make().rawValue, peer: .macApp)
        return Data(bytes)
    }

    private func waitSettled(_ host: VeilHost, _ turnRawID: String) async throws {
        let turnID = TurnID(turnRawID)
        for _ in 0..<400 {
            let done = await host.context.processor.read { state -> Bool in
                state.turns[turnID]?.status.isTerminal == true
            }
            if done { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("turn \(turnRawID) did not settle")
    }

    private func storedItems(_ host: VeilHost, _ threadRawID: String) throws -> [(item: ItemRecord, text: String)] {
        try host.context.store.items(in: ThreadID(threadRawID), before: nil, limit: 300, maxTextBytes: 500_000).items
            .map { (item: $0.item, text: $0.text) }
            .sorted { $0.0.ordinal < $1.0.ordinal }
    }

    private func makeWorkspaceSkill(_ root: String, name: String) throws {
        let directory = (root as NSString).appendingPathComponent(".agents/skills/\(name)")
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try "---\nname: \(name)\ndescription: test skill\n---\nFollow the skill instructions.\n"
            .write(toFile: (directory as NSString).appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }

    @Test(arguments: [false, true])
    func unlistedWorkspaceSkillLeadsAndCarriesHandoff(structured: Bool) async throws {
        let fixture = Fixture()
        let alpha = ForgetfulDriver(kind: "alpha", isSynthetic: false)
        let beta = ForgetfulDriver(kind: "beta", isSynthetic: false)
        let host = try await fixture.start(others: [alpha, beta])
        defer { Task { await host.shutdown() } }

        let providersData = try await rawCall(host, .providerList, try VPEmpty().serializedData())
        let providers = try VPProviderListResponse(serializedBytes: providersData)
        let alphaID = try #require(providers.providers.first { $0.driver == "alpha" }).id
        let betaID = try #require(providers.providers.first { $0.driver == "beta" }).id
        // The target's session catalog has not published this skill (nor any skill).
        var target = try #require(await host.context.processor.read { $0.instances[InstanceID(betaID)] })
        target.capabilities.structuredSkillInput = structured ? true : nil
        target.slashCommands = []
        try await host.context.processor.submit(.updateInstances([target]))

        let createdData = try await rawCall(host, .threadCreate, try VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = alphaID; $0.model = "replay" }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "Design plan alpha-unique" }
        }.serializedData())
        let created = try VPThreadCreateResponse(serializedBytes: createdData)
        try await waitSettled(host, created.turnID)

        let workspacePath: String = try await {
            guard let thread = await host.context.processor.read({ $0.threads[ThreadID(created.threadID)] }),
                  case let .ready(path, _, _) = thread.workspace else { return "" }
            return path
        }()
        try #require(!workspacePath.isEmpty)
        try makeWorkspaceSkill(workspacePath, name: "hidden-skill")

        let _: VPEmpty = try await {
            let data = try await rawCall(host, .threadSetSelection, try VPThreadSetSelectionRequest.with {
                $0.threadID = created.threadID
                $0.selection = .with { $0.instanceID = betaID; $0.model = "replay" }
            }.serializedData())
            return try VPEmpty(serializedBytes: data)
        }()
        let text = "/hidden-skill Continue with plan A"
        let sentData = try await rawCall(host, .turnSend, try VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.delivery = .automatic
            $0.message = .with { $0.text = text }
        }.serializedData())
        let sent = try VPTurnSendResponse(serializedBytes: sentData)
        try await waitSettled(host, sent.turnID)

        let delivered = try #require(beta.snapshot.delivered.last)
        #expect(delivered.allSatisfy { $0.skillInput != nil || $0.handoffFrom != nil })
        if structured {
            #expect(delivered.first?.handoffFrom == "alpha")
            #expect(delivered.dropFirst().first?.text == text)
        } else {
            // Leading skill stays the very first text the target receives.
            #expect(delivered.first?.text == text)
            #expect(delivered.first?.skillInput == .leading)
            #expect(delivered.last?.handoffFrom == "alpha")
            #expect(delivered.dropLast().allSatisfy { $0.handoffFrom == nil })
        }

        let items = try storedItems(host, created.threadID)
        let marker = try #require(items.first { $0.item.kind == .agentSwitch && $0.item.turnID == TurnID(sent.turnID) })
        let userItem = try #require(items.first { $0.item.kind == .userMessage && $0.text == text })
        #expect(marker.0.ordinal < userItem.0.ordinal)
        #expect(marker.item.status == .completed)
        #expect(marker.item.notice?.args["deferred"] == nil)
        #expect(marker.item.notice?.args["mode"] != nil)
        #expect(!marker.text.isEmpty)
    }

    @Test func nativeSlashCommandDefersVisiblyAndCatchesUpOnNextMessage() async throws {
        let fixture = Fixture()
        let alpha = ForgetfulDriver(kind: "alpha", isSynthetic: false)
        let beta = ForgetfulDriver(kind: "beta", isSynthetic: false)
        let host = try await fixture.start(others: [alpha, beta])
        defer { Task { await host.shutdown() } }

        let providers = try VPProviderListResponse(serializedBytes: try await rawCall(host, .providerList, try VPEmpty().serializedData()))
        let alphaID = try #require(providers.providers.first { $0.driver == "alpha" }).id
        let betaID = try #require(providers.providers.first { $0.driver == "beta" }).id

        let created = try VPThreadCreateResponse(serializedBytes: try await rawCall(host, .threadCreate, try VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = alphaID; $0.model = "replay" }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "Original request context" }
        }.serializedData()))
        try await waitSettled(host, created.turnID)

        _ = try await rawCall(host, .threadSetSelection, try VPThreadSetSelectionRequest.with {
            $0.threadID = created.threadID
            $0.selection = .with { $0.instanceID = betaID; $0.model = "replay" }
        }.serializedData())
        let command = "/native-only-command keep-raw-args"
        let sent = try VPTurnSendResponse(serializedBytes: try await rawCall(host, .turnSend, try VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.delivery = .automatic
            $0.message = .with { $0.text = command }
        }.serializedData()))
        try await waitSettled(host, sent.turnID)

        // Native command reached B verbatim with no handoff block prepended or appended.
        let commandInputs = try #require(beta.snapshot.delivered.last)
        #expect(commandInputs.map(\.text) == [command])
        #expect(commandInputs.allSatisfy { $0.handoffFrom == nil })

        let items = try storedItems(host, created.threadID)
        let deferredMarker = try #require(items.first { $0.item.kind == .agentSwitch && $0.item.turnID == TurnID(sent.turnID) })
        #expect(deferredMarker.item.status == .completed)
        #expect(deferredMarker.item.notice?.args["deferred"] == "1")
        #expect(deferredMarker.text.isEmpty)

        // The next regular message catches up everything missed, including the deferred command.
        let next = try VPTurnSendResponse(serializedBytes: try await rawCall(host, .turnSend, try VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.delivery = .automatic
            $0.message = .with { $0.text = "Now continue normally" }
        }.serializedData()))
        try await waitSettled(host, next.turnID)

        let nextInputs = try #require(beta.snapshot.delivered.last)
        let handoffBlock = try #require(nextInputs.first { $0.handoffFrom != nil })
        #expect(handoffBlock.text.contains("Original request context"))
        #expect(handoffBlock.text.contains(command))
        #expect(nextInputs.contains { $0.handoffFrom == nil && $0.text == "Now continue normally" })

        let afterItems = try storedItems(host, created.threadID)
        let catchUpMarker = try #require(afterItems.first {
            $0.item.kind == .agentSwitch && $0.item.turnID == TurnID(next.turnID) && $0.item.notice?.args["mode"] != nil
        })
        #expect(catchUpMarker.item.status == .completed)
        #expect(catchUpMarker.item.notice?.args["deferred"] == nil)
    }

    @Test func forkedFirstTurnFindsEnabledLibrarySkillOutsideCatalog() async throws {
        let fixture = Fixture()
        let alpha = ForgetfulDriver(kind: "alpha", isSynthetic: false)
        let beta = ForgetfulDriver(kind: "beta", isSynthetic: false)
        let host = try await fixture.start(others: [alpha, beta])
        defer { Task { await host.shutdown() } }

        let providers = try VPProviderListResponse(serializedBytes: try await rawCall(host, .providerList, try VPEmpty().serializedData()))
        let alphaID = try #require(providers.providers.first { $0.driver == "alpha" }).id
        let betaID = try #require(providers.providers.first { $0.driver == "beta" }).id

        let root = fixture.directory + "/lib-skill"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try "---\nname: lib-fork-skill\ndescription: library skill\n---\nLibrary skill body.\n"
            .write(toFile: root + "/SKILL.md", atomically: true, encoding: .utf8)
        let records = await host.context.processor.read { Array($0.instances.values) }
        let saved = try await host.context.library.change(.skillPut, request: .with { $0.importPath = root },
                                                         records: records, command: CommandID.make().rawValue)
        var skill = try #require(saved.skills.first)
        skill.enabled = true
        let enabled = try await host.context.library.change(.skillPut, request: .with {
            $0.revision = saved.revision; $0.id = skill.id; $0.skill = skill
        }, records: records, command: CommandID.make().rawValue)
        #expect(enabled.skills.first?.enabled == true)

        // Target catalog publishes nothing for this skill even after sessions open.
        var target = try #require(await host.context.processor.read { $0.instances[InstanceID(betaID)] })
        target.slashCommands = []
        try await host.context.processor.submit(.updateInstances([target]))

        let created = try VPThreadCreateResponse(serializedBytes: try await rawCall(host, .threadCreate, try VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = alphaID; $0.model = "replay" }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "Fork base history" }
        }.serializedData()))
        try await waitSettled(host, created.turnID)

        let forked = try VPThreadCreateResponse(serializedBytes: try await rawCall(host, .threadFork, try VPThreadForkRequest.with {
            $0.sourceThreadID = created.threadID
        }.serializedData()))
        _ = try await rawCall(host, .threadSetSelection, try VPThreadSetSelectionRequest.with {
            $0.threadID = forked.threadID
            $0.selection = .with { $0.instanceID = betaID; $0.model = "replay" }
        }.serializedData())
        let text = "/lib-fork-skill Branch from here"
        let sent = try VPTurnSendResponse(serializedBytes: try await rawCall(host, .turnSend, try VPTurnSendRequest.with {
            $0.threadID = forked.threadID
            $0.delivery = .automatic
            $0.message = .with { $0.text = text }
        }.serializedData()))
        try await waitSettled(host, sent.turnID)

        let delivered = try #require(beta.snapshot.delivered.last)
        #expect(delivered.first?.text == text)
        #expect(delivered.contains { $0.handoffFrom != nil && $0.text.contains("Fork base history") })

        let items = try storedItems(host, forked.threadID)
        let marker = try #require(items.first { $0.item.kind == .agentSwitch })
        #expect(marker.item.notice?.code == "context.sync")
        #expect(marker.item.status == .completed)
        #expect(marker.item.notice?.args["deferred"] == nil)
    }
}
