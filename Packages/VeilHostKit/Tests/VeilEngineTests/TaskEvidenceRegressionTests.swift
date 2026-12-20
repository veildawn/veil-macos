import Foundation
import Testing
@testable import VeilEngine

@Suite struct TaskEvidenceRegressionTests {
    @Test func successfulTurnCommandIsNotProjectVerification() {
        let delivery = makeDelivery(
            commandEvidence: [TaskCommandEvidence(itemID: .make(), command: "swift test", exitCode: 0, durationMs: 12, afterLastFileChange: true)]
        )
        #expect(delivery.evidenceLevel == .turnCommands)
        #expect(delivery.evidenceLevel != .hostVerified)
    }

    @Test func invalidatedSuccessfulVerificationCannotCountAsPassed() {
        let verification = TaskHostVerification(
            commandName: "verify", commandDigest: "old-digest", exitCode: 0, durationMs: 10,
            checkpoint: "old-checkpoint", ranAt: Date(timeIntervalSince1970: 1), invalidated: true
        )
        let delivery = makeDelivery(hostVerification: verification)
        #expect(delivery.evidenceLevel == .selfReport)
        #expect(delivery.evidenceLevel != .hostVerified)
    }

    private func makeDelivery(hostVerification: TaskHostVerification? = nil,
                              commandEvidence: [TaskCommandEvidence] = []) -> TaskDeliveryRecord {
        TaskDeliveryRecord(
            id: .make(), taskID: .make(), roundNumber: 1, turnID: nil, checkpoint: "checkpoint",
            baseCheckpoint: "base", workspaceMode: .worktree, isGit: true, attributedPaths: nil,
            changeStats: nil, summary: nil, finalReplyItemID: nil, finalReplyText: "done",
            hostVerification: hostVerification, commandEvidence: commandEvidence, hasChanges: true,
            superseded: false, createdAt: Date(timeIntervalSince1970: 1)
        )
    }
}
