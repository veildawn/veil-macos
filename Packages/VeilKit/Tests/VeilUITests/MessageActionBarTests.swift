import AppKit
import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct MessageActionBarTests {
    init() { _ = NSApplication.shared }

    @Test func repeatingCopyRenewsTheConfirmationAndPreservesTheSource() throws {
        @MainActor final class Feedback { var id: UUID? }
        let feedback = Feedback()
        let confirmation = Binding(get: { feedback.id }, set: { feedback.id = $0 })
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        VeilClipboard.copy("first", confirming: confirmation, to: board)
        let first = try #require(feedback.id)
        let source = "let greeting = \"你好 👋🏽\"\n// \u{202E}ABC"
        VeilClipboard.copy(source, confirming: confirmation, to: board)
        let second = try #require(feedback.id)
        #expect(first != second)
        #expect(board.string(forType: .string) == source)
    }

    @Test(arguments: [false, true])
    func showingInlineControlsPreservesTheMessageWidth(quote: Bool) {
        func size(_ hovering: Bool?, copied: Bool = false) -> CGSize {
            let view = MessageActionBar(hovering: .constant(hovering), placement: .inline(quote: quote), copied: copied) {
                AssistantMessageFooter(text: "Hello", meta: nil, onQuote: quote ? {} : nil,
                                       copyConfirmation: .constant(copied ? UUID() : nil)).fixedSize()
            }
            return NSHostingView(rootView: view.fixedSize()).fittingSize
        }
        #expect(size(nil) == size(true))
        #expect(size(false) == size(true))
        #expect(size(false, copied: true) == size(true))
    }

    @Test(arguments: [false, true])
    func editAndCopyLeaveTheSameRoomBeforeAndDuringHover(edit: Bool) {
        func size(_ hovering: Bool?) -> CGSize {
            let view = MessageActionBar(hovering: .constant(hovering), placement: .user(twoButtons: edit)) {
                HStack(spacing: MessageFooterIconButtonStyle.spacing) {
                    if edit { Button("Edit") {} }
                    Button("Copy") {}
                }
                .buttonStyle(MessageFooterIconButtonStyle())
            }
            return NSHostingView(rootView: view.fixedSize()).fittingSize
        }
        #expect(size(nil) == size(true))
        #expect(size(false) == size(true))
    }

    @Test(arguments: [CGFloat(240), 296, 336, 384, 460, 780])
    func revealingACompletedTurnDoesNotMoveTheNextMessage(width: CGFloat) {
        let meta = AssistantMessageMeta(modelLabel: "Test", timestampMs: 1_700_000_000_000, turnID: "turn",
                                        usage: .with { $0.outputTokens = 2345 },
                                        changeStats: .with { $0.files = 2; $0.additions = 301; $0.deletions = 18 })
        let retry = AssistantRetryActions(canRetrySame: true, usesRollback: true, modelGroups: [],
                                          onRetry: {}, onRetryWithModel: nil)
        func size(_ hovering: Bool?) -> CGSize {
            let view = MessageActionBar(hovering: .constant(hovering), placement: .footer) {
                AssistantMessageFooter(text: "Reply", meta: meta, onFork: {}, onQuote: {}, onOpenTurnDiff: { _ in },
                                       onRollbackTurn: { _ in }, retryActions: retry, copyConfirmation: .constant(nil))
            }
            return NSHostingView(rootView: view.frame(width: width).fixedSize()).fittingSize
        }
        #expect(size(nil) == size(true))
        #expect(size(false) == size(true))
    }

    @Test func aCustomAccessoryIsMeasuredBeforeHover() {
        let view = MessageActionBar(hovering: .constant(nil), placement: .inline(quote: false)) {
            AssistantMessageFooter(text: "Hello", meta: nil, copyConfirmation: .constant(nil)).fixedSize()
        }
        .environment(\.timelineMessageAccessory, AnyView(Color.clear.frame(width: 60, height: 34)))
        let size = NSHostingView(rootView: view.fixedSize()).fittingSize
        #expect(size.width > 60)
        #expect(size.height == 34)
    }
}
