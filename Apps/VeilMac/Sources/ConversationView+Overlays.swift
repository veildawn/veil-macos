import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension ThreadPageContent {
    /// Chat places the jump action in the composer, clear of selectable text and table controls.
    var usesChatJump: Bool {
        guard chat != nil, let thread, thread.pipelineTemplate.isEmpty else { return false }
        return host.shell.threads[thread.parentThreadID]?.pipelineTemplate.isEmpty ?? true
    }

    func bottomOverlays(proxy: ScrollViewProxy, reduceMotion: Bool) -> some View {
        func scrollToBottom() {
            viewport.pendingRestore = nil
            viewport.navigationEpoch &+= 1
            viewport.perform(viewport.requestScrollToBottom(animated: !reduceMotion), proxy: proxy, reduceMotion: reduceMotion)
        }
        return ZStack {
            chatWaitingHint(scrollToBottom: scrollToBottom)
                .padding(.horizontal, chat == nil ? 0 : 58)
            if !usesChatJump {
                TimelineJumpButton(follow: viewport.follow, chat: chat != nil, scrollToBottom: scrollToBottom)
            }
        }
        .padding(.bottom, dockHeight + 12)
    }
}

/// Crossing the jump threshold should only update the floating button.
private struct TimelineJumpButton: View {
    let follow: TimelineFollowState
    let chat: Bool
    let scrollToBottom: () -> Void

    var body: some View {
        if follow.showsJump {
            Button { scrollToBottom() } label: {
                Image(systemName: "arrow.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .frame(width: chat ? 32 : 30, height: chat ? 32 : 30)
                    .background(VeilTheme.surfaceRaised, in: Circle())
                    .overlay(Circle().strokeBorder(VeilTheme.border))
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .help(Text("conversation.scroll_to_bottom"))
            .accessibilityLabel(Text("conversation.scroll_to_bottom"))
            .frame(maxWidth: chat ? ChatLayout.column : nil, alignment: .trailing)
            .padding(.horizontal, chat ? ChatLayout.inset : 0)
            .transition(.opacity.combined(with: .scale(scale: 0.9)))
        }
    }
}
