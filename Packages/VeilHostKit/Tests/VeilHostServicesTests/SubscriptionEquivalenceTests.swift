import Foundation
import Testing
@testable import VeilClientRuntime
@testable import VeilEngine
@testable import VeilHostServices
import VeilProtocol
@testable import VeilProviders
import VeilTransport

@Suite("SubscriptionEquivalenceTests")
struct SubscriptionEquivalenceTests {
    // MARK: - INV-18: Live Incremental Delta Stream ≡ Fresh Thread Snapshot

    @Test("T2.4 / INV-18: Live ThreadModel delta stream equals fresh thread.subscribe snapshot across multi-turn events")
    func liveDeltaStreamEqualsFreshSnapshot() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try? FileManager.default.removeItem(atPath: fixture.socket)
        defer { try? FileManager.default.removeItem(atPath: fixture.socket) }

        let script = ReplayScript(turns: [
            [
                .reasoning(id: "rs-1", text: "Inspecting workspace"),
                .message(id: "msg-1", text: "Running verification now."),
                .command(id: "cmd-1", command: "swift test", approval: true, exitCode: 0, output: "ok"),
                .plan([
                    PlanDetails.Step(text: "Run suite", status: .completed),
                    PlanDetails.Step(text: "Summarize", status: .inProgress),
                ]),
                .question(id: "q-1", text: "Proceed with cleanup?", options: ["Yes", "No"]),
            ],
            [
                .fileChange(id: "fc-2", path: "Sources/App.swift", kind: .modify, additions: 4, deletions: 2, approval: false),
                .message(id: "msg-2", text: "Cleanup complete."),
            ],
        ])

        let host = try await fixture.start(script: script, pace: .zero)
        defer { Task { await host.shutdown() } }

        let client = try await fixture.client()
        defer { client.close() }

        let rawInstID: InstanceID? = await host.context.processor.read { $0.instances.keys.first }
        let replayID = try #require(rawInstID).rawValue
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = fixture.directory
            $0.name = "sub-eq"
        })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = replayID }
            $0.runtimeMode = .auto
            $0.initialMessage = .with { $0.text = "Turn 1"; $0.clientMessageID = "c-1" }
        })

        let liveSub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = created.threadID
            $0.window = 100
        })
        defer { client.cancel(stream: liveSub.sid) }

        var live = ThreadModel()
        var iterator = liveSub.items.makeAsyncIterator()

        func pumpUntil(_ predicate: (ThreadModel) -> Bool) async throws {
            while !predicate(live) {
                guard let frame = try await iterator.next() else {
                    Issue.record("Stream ended unexpectedly while pumping ThreadModel")
                    return
                }
                live.apply(try VPThreadUpdate(serializedBytes: frame.payload), seq: frame.seq)
            }
        }

        // Wait for command approval request, accept it
        try await pumpUntil { !$0.openRequests.isEmpty }
        let cmdReq = try #require(live.openRequests.first)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = cmdReq.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })

        // Wait for question request, answer it
        try await pumpUntil { $0.openRequests.contains { $0.kind == .question } }
        let qReq = try #require(live.openRequests.first { $0.kind == .question })
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = qReq.id
            $0.decision = .with {
                $0.kind = .answer
                $0.answers = [VPAnswer.with { $0.questionID = "q-1"; $0.values = ["Yes"] }]
            }
        })

        // Wait for Turn 1 idle
        try await pumpUntil { $0.hasSnapshot && $0.thread?.status == .idle && $0.openRequests.isEmpty }
        try await assertMatchesFreshSnapshot(client: client, threadID: created.threadID, live: live)

        // Start Turn 2 and wait until idle
        let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Turn 2"; $0.clientMessageID = "c-2" }
        })
        try await pumpUntil { $0.turns.count >= 2 && $0.thread?.status == .idle }
        try await assertMatchesFreshSnapshot(client: client, threadID: created.threadID, live: live)
    }

    private func assertMatchesFreshSnapshot(
        client: VPClient,
        threadID: String,
        live: ThreadModel
    ) async throws {
        let freshSub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = threadID
            $0.window = 100
        })
        defer { client.cancel(stream: freshSub.sid) }

        var it = freshSub.items.makeAsyncIterator()
        let first = try #require(try await it.next())
        var fresh = ThreadModel()
        fresh.apply(try VPThreadUpdate(serializedBytes: first.payload), seq: first.seq)

        #expect(live.thread?.id == fresh.thread?.id)
        #expect(live.thread?.status == fresh.thread?.status)
        #expect(live.turns.keys == fresh.turns.keys)
        for id in live.turns.keys {
            #expect(live.turns[id]?.status == fresh.turns[id]?.status)
        }
        #expect(live.order == fresh.order)
        for itemID in fresh.order {
            #expect(live.items[itemID]?.kind == fresh.items[itemID]?.kind)
            #expect(live.items[itemID]?.status == fresh.items[itemID]?.status)
            #expect(live.items[itemID]?.text == fresh.items[itemID]?.text)
        }
        #expect(live.openRequests.map(\.id) == fresh.openRequests.map(\.id))
    }

    @Test("Settled reasoning is pruned from live stream, omitted from snapshots/pages, and excluded from wire budget")
    func inProcessSettledReasoningEquivalenceAndWireBudget() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }

        let heavyThought = String(repeating: "Analyzing architecture and edge cases in detail. ", count: 420) // ~20 KB per turn
        let turnCount = 20
        let turns: [[ReplayScript.Action]] = (1...turnCount).map { idx in
            [
                .reasoning(id: "rs-\(idx)", text: heavyThought),
                .command(id: "cmd-\(idx)", command: "swift test --filter Suite\(idx)", approval: false, exitCode: 0, output: "ok"),
                .message(id: "msg-\(idx)", text: "Completed step \(idx) cleanly."),
            ]
        }
        var config = fixture.configuration(script: ReplayScript(turns: turns), pace: .zero)
        config.socketPath = nil
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()

        let (serverSide, clientSide) = InMemoryTransport.pair()
        host.serve(serverSide)
        let client = VPClient(transport: clientSide)
        defer { client.close() }
        _ = try await client.handshake(kind: .macApp, appVersion: "test")

        let rawInstID: InstanceID? = await host.context.processor.read { $0.instances.keys.first }
        let replayID = try #require(rawInstID).rawValue
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = fixture.directory
            $0.name = "wire-reasoning"
        })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = replayID }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "Prompt 1"; $0.clientMessageID = "p-1" }
        })

        let liveSub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = created.threadID
            $0.window = 200
        })
        defer { client.cancel(stream: liveSub.sid) }
        var live = ThreadModel()
        var iterator = liveSub.items.makeAsyncIterator()

        func pumpUntil(_ predicate: (ThreadModel) -> Bool) async throws {
            while !predicate(live) {
                let frame = try #require(try await iterator.next())
                live.apply(try VPThreadUpdate(serializedBytes: frame.payload), seq: frame.seq)
            }
        }

        try await pumpUntil { $0.hasSnapshot && $0.turns.count == 1 && $0.thread?.status == .idle }
        for idx in 2...turnCount {
            let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = created.threadID
                $0.message = .with { $0.text = "Prompt \(idx)"; $0.clientMessageID = "p-\(idx)" }
            })
            try await pumpUntil { $0.turns.count == idx && $0.thread?.status == .idle }
        }

        // All 20 turns settled (~400 KB of raw reasoning in SQLite), yet 0 reasoning items remain in live model,
        // and a fresh 100 KB-bounded snapshot fits all 20 turns (60 conversation/command items) in one frame!
        #expect(!live.timeline.contains { $0.kind == .reasoning })
        #expect(live.timeline.count == turnCount * 3)
        try await assertMatchesFreshSnapshot(client: client, threadID: created.threadID, live: live)

        let freshSub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = created.threadID
            $0.window = 200
        })
        defer { client.cancel(stream: freshSub.sid) }
        var freshIt = freshSub.items.makeAsyncIterator()
        let snapFrame = try #require(try await freshIt.next())
        let snapUpdate = try VPThreadUpdate(serializedBytes: snapFrame.payload)
        let wireBytes = try ThreadSubscription.wireBytes(of: snapUpdate)
        #expect(wireBytes < 25_000)
        #expect(!snapUpdate.snapshot.hasMoreBefore_p)
        #expect(snapUpdate.snapshot.items.count == turnCount * 3)

        let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
            $0.threadID = created.threadID
            $0.limit = 200
        })
        #expect(!page.items.contains { $0.kind == .reasoning })
        #expect(page.items.count == turnCount * 3)
    }
}
