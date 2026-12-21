import SwiftUI
import VeilUI

extension ThreadPageContent {
    func bottomOverlays(proxy: ScrollViewProxy) -> some View {
        let member = waitingMemberName
        return TimelineJumpButton(follow: viewport.follow, title: Text("conversation.scroll_to_bottom"),
                                  hint: member.isEmpty ? nil : Text("team.waiting.hint \(member)")) {
            viewport.jumpToBottom(proxy: proxy, animated: true)
        }
        .accessibilityIdentifier(member.isEmpty ? "conversation.scroll_to_bottom" : "team.waiting.hint")
        .padding(.bottom, dockHeight + 12)
    }
}
