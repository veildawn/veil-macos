import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilTransport
@testable import VeilHostServices

/// Count actual driver opens, including resumes that would keep the same native id.
private actor CountingReplayDriver: ProviderDriver {
    nonisolated let kind: String
    private let replay = ReplayDriver(pace: .milliseconds(1))
    private(set) var opens = 0

    init(kind: String) { self.kind = kind }

    func probe(_ context: ProbeContext) async -> ProbeResult { await replay.probe(context) }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        opens += 1
        return try await replay.openSession(request)
    }
}

/// MA-21 over the socket: a thread moves to another agent, which starts from
/// a handoff of everything before, and the timeline shows the switch.
@Suite(.serialized) struct AgentSwitchEndToEndTests {
    @Test func followUpsAndRepeatedRoutesShareTheLiveProcess() async throws {
        let fixture = Fixture()
        let mainDriver = CountingReplayDriver(kind: "main")
        let otherDriver = CountingReplayDriver(kind: "other")
        let host = try await fixture.start(others: [mainDriver, otherDriver])
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let primary = try #require(providers.providers.first { $0.driver == mainDriver.kind }).id
        let borrowed = try #require(providers.providers.first { $0.driver == otherDriver.kind }).id
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = primary; $0.model = "primary-model" }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "First" }
        })
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        var model = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { $0.turns[created.turnID]?.status == .completed })
        #expect(model.thread?.driver == "main")
        let route = VPModelSelection.with { $0.instanceID = borrowed; $0.model = "replay" }
        let sends: [(target: VPModelSelection?, warm: Bool)] = [(nil, true), (route, false), (route, true), (nil, true)]
        for (index, send) in sends.enumerated() {
            let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = created.threadID
                $0.message = .with { $0.text = "Follow-up \(index)" }
                if let target = send.target { $0.route = target }
            })
            model = try await follow(stream.items, into: model, apply: apply, onUpdate: { snapshot in
                if send.warm { #expect(snapshot.thread?.status != .starting) }
            }, until: { $0.turns[sent.turnID]?.status == .completed })
            #expect(model.thread?.selection.instanceID == primary)
            #expect(model.thread?.driver == (send.target == nil ? "main" : "other"))
        }
        let contexts = model.timeline.filter { $0.notice.code == "context.sync" }
        #expect(contexts.map { $0.notice.args["mode"] } == ["full", "resumed"])
        #expect(contexts.first?.text.contains("First") == true)
        #expect(contexts.last?.text.contains("Follow-up 1") == true)
        #expect(contexts.last?.text.contains("Follow-up 2") == true)
        #expect(contexts.last?.text.contains("Follow-up 3") == false)
        #expect(!model.timeline.contains { $0.notice.code == "agent.switched" })
        #expect(await mainDriver.opens == 1)
        #expect(await otherDriver.opens == 1)

        // Make the borrowed session the default and tighten permissions.
        // Changing selection alone keeps the icon on the last-run provider until a turn runs.
        let _: VPEmpty = try await client.call(.threadSetSelection, VPThreadSetSelectionRequest.with {
            $0.threadID = created.threadID
            $0.selection = route
            $0.runtimeMode = .supervised
        })
        model = try await follow(stream.items, into: model, apply: apply, until: { $0.thread?.selection.instanceID == borrowed })
        #expect(model.thread?.driver == "main")
        let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Check again" }
        })
        model = try await follow(stream.items, into: model, apply: apply, until: {
            !$0.openRequests.isEmpty || $0.turns[sent.turnID]?.status == .completed
        })
        #expect(model.thread?.driver == "other")
        let request = try #require(model.openRequests.first)
        #expect(request.kind == .commandApproval)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = request.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        model = try await follow(stream.items, into: model, apply: apply, until: { $0.turns[sent.turnID]?.status == .completed })
        #expect(model.openRequests.isEmpty)
        #expect(await otherDriver.opens == 1)
    }

    @Test func repeatedHandoffsPreserveLongCorrectionsForReturningAndFreshAgents() async throws {
        let fixture = Fixture()
        let drivers = ["alpha", "beta", "gamma", "delta"].map { ForgetfulDriver(kind: $0) }
        let host = try await fixture.start(others: drivers)
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let ids = try drivers.map { driver in try #require(providers.providers.first { $0.driver == driver.kind }).id }
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = ids[0]
            $0.runtimeMode = .fullAccess
            $0.initialMessage.text = "Tag-0"
        })
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        var model = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { $0.turns[created.turnID]?.status == .completed })
        let correction = "Tag-6 " + String(repeating: "测", count: 3000) + "必须保留这条约束"
        var receipts: [String] = []
        for index in 1...10 {
            // A → B → C → A three times, then a fresh D.
            let target = index == 10 ? 3 : index % 3
            let _: VPEmpty = try await client.call(.threadSetSelection, VPThreadSetSelectionRequest.with {
                $0.threadID = created.threadID
                $0.selection.instanceID = ids[target]
            })
            let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = created.threadID
                $0.message.text = index == 6 ? correction : "Tag-\(index)"
            })
            model = try await follow(stream.items, into: model, apply: apply, until: { snapshot in
                snapshot.turns[sent.turnID]?.status == .completed &&
                    snapshot.timeline.contains { $0.turnID == sent.turnID && $0.notice.args["mode"] != nil }
            })
            let input = try #require(drivers[target].snapshot.delivered.last)
            let block = try #require(input.first { $0.handoffFrom != nil }).text
            receipts.append(block)
            let expected = Array((index == 10 ? 0 : max(0, index - 2))..<index)
            #expect((0...index).filter { block.contains("Looking into: Tag-\($0)") } == expected)
            #expect(block.contains(correction) == expected.contains(6))
            #expect(block.components(separatedBy: "<veil_handoff").count == 2)
        }
        let items = try host.context.store.items(in: ThreadID(created.threadID), before: nil, limit: 200, maxTextBytes: 200_000).items
        #expect(items.filter { $0.item.kind == .agentSwitch }.map(\.text) == receipts)
        #expect(items.contains { $0.item.kind == .userMessage && $0.text == correction })
    }

    @Test(arguments: [false, true], [false, true])
    func anotherAgentPicksUpTheThreadWithItsHistory(midTurn: Bool, skill: Bool) async throws {
        let fixture = Fixture()
        let script = ReplayScript(turns: [[
            .message(id: "initial", text: "Found the README."),
            .question(id: "proceed", text: "Proceed?", options: ["Yes", "No"]),
            .message(id: "final", text: "Finished after the switch.")
        ]])
        let host = try await fixture.start(script: midTurn ? script : nil, others: [ReplayDriver(pace: .milliseconds(1), kind: "replay2")])
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let first = try #require(providers.providers.first { $0.driver == "replay" }).id
        let second = try #require(providers.providers.first { $0.driver == "replay2" }).id

        let followUp = skill ? "/grill-me Now add a changelog" : "Now add a changelog"
        if skill {
            var target = try #require(await host.context.processor.read { $0.instances[InstanceID(second)] })
            target.capabilities.structuredSkillInput = CodexDriver.capabilities.structuredSkillInput
            target.slashCommands = [.init(name: "grill-me", kind: .skill)]
            try await host.context.processor.submit(.updateInstances([target]))
        }
        if midTurn {
            // Advertise steering on the source so automatic delivery must check its target.
            var source = try #require(await host.context.processor.read { $0.instances[InstanceID(first)] })
            source.capabilities.steer = true
            try await host.context.processor.submit(.updateInstances([source]))
        }
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = first }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "Tidy up the README"; $0.clientMessageID = "local-1" }
        })
        let thread = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let settled: @Sendable (ThreadModel, Int) -> Bool = { model, turns in
            model.turns.values.filter { $0.status == .completed }.count == turns && model.activeTurn == nil
        }
        var model = try await follow(thread.items, into: ThreadModel(), apply: apply, until: {
            midTurn ? !$0.openRequests.isEmpty : settled($0, 1)
        })
        if midTurn { try #require(await host.context.processor.read { $0.canSteer(ThreadID(created.threadID)) }) }

        let _: VPEmpty = try await client.call(.threadSetSelection, VPThreadSetSelectionRequest.with {
            $0.threadID = created.threadID
            $0.selection = .with { $0.instanceID = second }
        })
        let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.delivery = .automatic
            $0.message = .with { $0.text = followUp; $0.clientMessageID = "local-2" }
        })
        if midTurn {
            try #require(sent.queued && sent.turnID != created.turnID)
            let question = try #require(model.openRequests.first)
            let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
                $0.requestID = question.id
                $0.decision.kind = .answer
                $0.decision.answers = [.with { $0.questionID = "proceed"; $0.values = ["Yes"] }]
            })
        }
        model = try await follow(thread.items, into: model, apply: apply, until: { model in
            settled(model, 2) && model.timeline.contains { $0.kind == .agentSwitch && $0.status == .completed }
        })

        let timeline = model.timeline
        let marker = try #require(timeline.first { $0.kind == .agentSwitch })
        let message = try #require(timeline.first { $0.kind == .userMessage && $0.text == followUp })
        #expect(marker.ordinal + 1 == message.ordinal)
        #expect(marker.notice.code == "agent.switched")
        #expect(marker.notice.args["from"] == "replay")
        #expect(marker.notice.args["to"] == "replay2")
        #expect(marker.notice.args["from_model"] == "replay")
        #expect(marker.notice.args["from_model_name"] == "Replay")
        #expect(marker.notice.args["to_model_name"] == "Replay")
        #expect(marker.notice.args["mode"] == "full")
        #expect(marker.notice.args["request"] == "1")
        #expect(Int(marker.notice.args["messages"] ?? "") ?? 0 >= 2)
        #expect(marker.text.hasPrefix("<veil_handoff"))
        #expect(marker.text.contains("## Original request\nTidy up the README"))
        if midTurn {
            #expect(marker.text.contains("Found the README."))
            #expect(marker.text.contains("Finished after the switch."))
        }
        // The new agent read the background, and still answered the new message.
        // Settled native reasoning stays in the engine store for audit, not in the client timeline.
        let stored = try host.context.store.items(in: ThreadID(created.threadID), before: nil, limit: 50, maxTextBytes: 10_000).items
        #expect(stored.contains { $0.item.kind == .reasoning && $0.text.contains("background from replay") })
        #expect(!timeline.contains { $0.kind == .reasoning })
        #expect(timeline.contains { $0.kind == .assistantMessage && $0.text.contains("Looking into: \(followUp)") })
        client.close()
    }
}

extension AgentSwitchEndToEndTests {
    @Test(arguments: [false, true])
    func manualSwitchAfterFailureCarriesImageOnlyRequestAndAnswers(limited: Bool) async throws {
        let fixture = Fixture()
        let target = ForgetfulDriver(kind: "backup", isSynthetic: false)
        let script = ReplayScript(turns: [[
            .question(id: "color", text: "Which color?", options: ["Blue", "Green"]),
            limited ? .limit : .fail(code: VPErrorCode.providerTurnFailed),
        ]])
        let source = ReplayDriver(script: script, pace: .milliseconds(1), kind: "primary", isSynthetic: false)
        let host = try await fixture.start(others: [source, target])
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let main = try #require(providers.providers.first { $0.driver == source.kind })
        let backup = try #require(providers.providers.first { $0.driver == target.kind })
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        let uploaded: VPAttachment = try await client.call(.blobPut, VPBlobPutRequest.with {
            $0.fileName = "design.png"
            $0.mediaType = "image/png"
            $0.data = png
        })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = main.id
            $0.runtimeMode = .fullAccess
            $0.initialMessage.attachments = [uploaded]
        })
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        var model = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { !$0.openRequests.isEmpty })
        let question = try #require(model.openRequests.first)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = question.id
            $0.decision.kind = .answer
            $0.decision.answers = [.with { $0.questionID = "color"; $0.values = ["Green"] }]
        })
        model = try await follow(stream.items, into: model, apply: apply, until: {
            $0.turns[created.turnID]?.status == (limited ? .limited : .failed)
        })
        #expect(model.thread?.selection.instanceID == main.id)
        let _: VPEmpty = try await client.call(.threadSetSelection, VPThreadSetSelectionRequest.with {
            $0.threadID = created.threadID
            $0.selection.instanceID = backup.id
        })
        model = try await follow(stream.items, into: model, apply: apply, until: { $0.thread?.selection.instanceID == backup.id })
        #expect(target.snapshot.delivered.isEmpty)
        let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message.text = "Continue"
        })
        model = try await follow(stream.items, into: model, apply: apply, until: {
            $0.turns[sent.turnID]?.status == .completed && $0.timeline.contains { $0.notice.args["mode"] != nil }
        })
        let input = try #require(target.snapshot.delivered.last)
        #expect(input.count == 2)
        #expect(input.last?.text == "Continue")
        #expect(input.last?.attachments.isEmpty == true)
        let block = try #require(input.first)
        #expect(block.handoffFrom == source.kind)
        #expect(block.text.contains(limited ? "(limited)" : "(failed)"))
        #expect(block.text.contains("Which color? → Green"))
        #expect(block.attachments.map(\.blobID) == [uploaded.blobID])
        let path = try #require(block.attachments.first?.path)
        #expect(FileManager.default.contents(atPath: path) == png)
        #expect(!block.text.contains(path))
        let marker = try #require(model.timeline.first { $0.notice.args["mode"] != nil })
        #expect(marker.notice.args["attachments"] == "1")
        #expect(marker.text == block.text)
    }
}
