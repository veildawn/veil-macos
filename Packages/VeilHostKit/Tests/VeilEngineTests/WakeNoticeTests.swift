import Foundation
import Testing
@testable import VeilEngine

/// Internal host wake-ups (veil_wait, share answers) deliver their receipt text
/// to the model via pendingInput, while rendering a timeline notice instead of
/// a spoofed user bubble.
@Suite struct WakeNoticeTests {
    @Test func queuedWakeRendersNoticeAndDeliversReceiptTextToModel() throws {
        var harness = Harness()
        let project = try harness.addProject()
        let (thread, firstTurnID) = try harness.createThread(project: project, message: "deploy")
        let firstTurn = try #require(firstTurnID)
        try harness.agent(thread, firstTurn, .turnStarted(nativeTurnID: "t1"))
        _ = harness.takeOutbox()

        let receipt = "[veil_wait] job=wtj_test kind=exec label=ci state=completed exit=0"
        var message = MessageInput(text: receipt)
        message.notice = NoticeRecord(code: "wait.wake")
        let decision = try harness.run(
            .sendMessage(threadID: thread, message: message, delivery: .queue, route: nil),
            origin: .system
        )
        guard case let .sent(wakeTurnID, itemID, queued) = decision.result else {
            Issue.record("expected wake to be queued behind active turn")
            return
        }
        #expect(queued)
        let item = try #require(harness.state.items[itemID])
        #expect(item.kind == .notice)
        #expect(item.notice?.code == "wait.wake")
        #expect(item.textLength == 0)
        #expect(harness.state.turns[wakeTurnID]?.status == .queued)
        #expect(harness.state.turns[wakeTurnID]?.pendingInput.first?.text == receipt)

        // Notice wakes cannot be steered into a running user turn; they can be cancelled.
        #expect(throws: DomainError.self) {
            _ = try harness.run(.cancelQueuedTurn(threadID: thread, turnID: wakeTurnID, steer: true), origin: .system)
        }
        _ = try harness.run(.cancelQueuedTurn(threadID: thread, turnID: wakeTurnID, steer: false), origin: .system)
        #expect(harness.state.turns[wakeTurnID]?.status == .interrupted)

        // The turn input is what dequeue/startTurn hands to the model.
        #expect(harness.state.turns[wakeTurnID]?.inputItemIDs == [itemID])
    }
}
