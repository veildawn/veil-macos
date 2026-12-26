import SwiftUI
import VeilUI

extension ThreadPageContent {
    func bottomOverlays(proxy: ScrollViewProxy) -> some View {
        let member = waitingMemberName
        return TimelineJumpButton(follow: viewport.follow, title: Text("conversation.scroll_to_bottom"),
                                  isRunning: store.activeTurn?.status == .running,
                                  hint: member.isEmpty ? nil : Text("team.waiting.hint \(member)")) {
            viewport.jumpToBottom(proxy: proxy, animated: true)
        }
        .accessibilityIdentifier(member.isEmpty ? "conversation.scroll_to_bottom" : "team.waiting.hint")
        .padding(.bottom, dockHeight + 12)
    }
}

// Keep activation and keyboard focus out of ThreadPageContent's dependencies.
// Switching pages should not rebuild the timeline or its row closures.
struct ActiveThreadOverlay<Content: View>: View {
    @Environment(\.isThreadPageActive) private var active
    @ViewBuilder let content: () -> Content

    var body: some View {
        if active { content() }
    }
}

struct ThreadDockAvailability: ViewModifier {
    @Environment(\.isThreadPageActive) private var active
    let failed: Bool

    func body(content: Content) -> some View {
        content.disabled(!active || failed)
    }
}

struct ThreadFindPresentation<Overlay: View>: ViewModifier {
    @Environment(\.isThreadPageActive) private var active
    @Environment(\.isSecondarySplitPane) private var secondary
    @Environment(WindowModel.self) private var window
    let onFind: () -> Void
    @ViewBuilder let overlay: () -> Overlay

    func body(content: Content) -> some View {
        content
            .onChange(of: window.findRequest) {
                if active && !secondary { onFind() }
            }
            .overlay(alignment: .topTrailing) {
                if active { overlay() }
            }
    }
}
