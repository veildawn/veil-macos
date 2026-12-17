import Foundation
import Testing
@testable import VeilClientRuntime
import VeilProtocol

@MainActor
@Suite struct ThreadDraftsTests {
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
