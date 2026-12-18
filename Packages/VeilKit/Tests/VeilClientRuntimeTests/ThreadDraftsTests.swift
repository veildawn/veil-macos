import Foundation
import Testing
@testable import VeilClientRuntime
import VeilProtocol
import VeilTransport

@MainActor
@Suite struct ThreadDraftsTests {
    @Test(arguments: [true, false], ["written offline", ""])
    func draftWriteCommitsBetweenReconnectReadAndSave(ownWrite: Bool, offlineText: String) async throws {
        let registry = ThreadDraftRegistry()
        let draft = registry.draft(for: "thr_a")
        draft.text = "first"
        let send = try #require(draft.beginSend(threadID: "thr_a", delivery: .queue))
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        registry.attach(client)
        // Disconnect with the first save still in flight.
        var delayed: VPThreadDraftPutRequest?
        for try await frame in peer.inbound {
            guard case let .request(request) = frame.kind else { continue }
            if request.op == VPOperation.threadDraftPut.rawValue {
                delayed = try VPThreadDraftPutRequest(serializedBytes: request.payload)
                break
            }
            peer.send(.with { $0.response = .with { $0.id = request.id; $0.ok = Data() } })
        }
        registry.attach(nil)
        client.close()
        let original = try #require(delayed)
        #expect(original.draft.saved.map(\.text) == ["first"])
        draft.finish(send.id, accepted: false)
        draft.text = offlineText

        let (newEndpoint, newPeer) = InMemoryTransport.pair()
        let reconnected = VPClient(transport: newEndpoint)
        let server = Task {
            var writes: [VPThreadDraftPutRequest] = []
            for try await frame in newPeer.inbound {
                guard case let .request(request) = frame.kind else { continue }
                var response = VPThreadDraftResponse()
                if request.op == VPOperation.threadDraftPut.rawValue {
                    writes.append(try VPThreadDraftPutRequest(serializedBytes: request.payload))
                    response.revision = UInt64(writes.count)
                    if writes.count == 1 {
                        // The reconnect read returned revision zero, then a write won.
                        response.conflict = true
                        response.draft = ownWrite ? original.draft : .with { $0.text = "other window" }
                    }
                }
                let bytes = try response.serializedData()
                newPeer.send(.with { $0.response = .with { $0.id = request.id; $0.ok = bytes } })
            }
            return writes
        }
        registry.attach(reconnected)
        draft.finish(send.id, accepted: true)
        await registry.flush()
        reconnected.close()
        let writes = try await server.value
        #expect(draft.text == offlineText)
        if ownWrite {
            #expect(!draft.saveFailed && draft.saved.isEmpty)
            #expect(writes.map(\.expectedRevision) == [0, 1])
            #expect(writes.last?.hasDraft == !offlineText.isEmpty)
            #expect(writes.last?.draft.text == offlineText)
            #expect(writes.last?.draft.saved.isEmpty == true)
        } else {
            #expect(draft.saveFailed && draft.saved.map(\.text) == ["other window"])
            #expect(writes.count == 1)
        }
    }

    @Test func previewSourcesSurviveFailedSendAndStayLocal() throws {
        let draft = ThreadDraftModel()
        let uploaded = VPAttachment.with { $0.blobID = "blob_example" }
        var pasted = DraftAttachment(name: "paste.png", isImage: true, attachment: uploaded)
        pasted.previewPNG = Data([1, 2, 3])
        pasted.thumbnailPNG = Data([4])
        var file = DraftAttachment(name: "file.png", isImage: true, attachment: uploaded)
        file.sourceURL = URL(fileURLWithPath: "/tmp/file.png")
        draft.attachments = [pasted, file]

        let send = try #require(draft.beginSend(threadID: "thr_a", delivery: .queue))
        #expect(send.request.message.attachments == [uploaded, uploaded])
        draft.finish(send.id, accepted: false)
        draft.restoreFailed()
        #expect(draft.attachments == [pasted, file])
    }

    @Test func preservesAllDraftFieldsPerThreadAndClearsOnlyOnSuccess() {
        let registry = ThreadDraftRegistry()

        let draftA = registry.draft(for: "thr_a")
        draftA.text = "Unsent prompt on thread A"
        draftA.attachments = [
            DraftAttachment(name: "notes.md", isImage: false, attachment: .with {
                $0.fileName = "notes.md"
                $0.path = "/tmp/notes.md"
            }),
        ]
        draftA.threadRefs = [DraftThreadRef(id: "thr_ref", title: "Referenced")]
        draftA.route = VPModelSelection.with {
            $0.instanceID = "pin_1"
            $0.model = "gpt-6.2-sol"
        }
        draftA.delivery = .steer
        draftA.reviewComments = [
            ReviewComment(path: "Sources/App.swift", lineNumber: 42, side: "new", snippet: "let x = 1", body: "Check edge case"),
        ]

        let draftB = registry.draft(for: "thr_b")
        #expect(draftB.isEmpty)
        draftB.text = "Separate draft on B"

        // Switching away from A and pruning empty drafts must keep A's full state intact.
        let emptyC = registry.draft(for: "thr_c")
        let emptyKept = registry.draft(for: "thr_kept")
        let emptySending = registry.draft(for: "thr_sending")
        emptySending.isSending = true
        #expect(emptyC.isEmpty)
        registry.pruneEmpty(except: ["thr_b", "thr_kept"])

        #expect(registry.hasDraft(for: "thr_a"))
        #expect(registry.hasDraft(for: "thr_b"))
        #expect(!registry.hasDraft(for: "thr_c"))
        #expect(registry.draft(for: "thr_c") !== emptyC)
        #expect(registry.draft(for: "thr_kept") === emptyKept)
        #expect(registry.draft(for: "thr_sending") === emptySending)
        emptySending.isSending = false

        // Simulated failed send: draft stays intact.
        draftA.isSending = true
        registry.pruneEmpty()
        #expect(registry.hasDraft(for: "thr_a"))
        draftA.isSending = false
        #expect(draftA.text == "Unsent prompt on thread A")
        #expect(draftA.attachments.count == 1)
        #expect(draftA.threadRefs.map(\.id) == ["thr_ref"])
        #expect(draftA.route?.model == "gpt-6.2-sol")
        #expect(draftA.delivery == .steer)
        #expect(draftA.reviewComments.count == 1)

        // Switching back to thread A returns the same model and state.
        let restoredA = registry.draft(for: "thr_a")
        #expect(restoredA === draftA)
        #expect(restoredA.text == "Unsent prompt on thread A")

        // Successful send clears A without affecting B.
        registry.clear(for: "thr_a")
        #expect(restoredA.isEmpty)
        #expect(!registry.hasDraft(for: "thr_a"))
        #expect(registry.draft(for: "thr_b").text == "Separate draft on B")
    }
}
