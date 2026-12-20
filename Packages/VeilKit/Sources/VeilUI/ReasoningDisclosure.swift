import SwiftUI
import VeilProtocol

/// Keep reasoning between the steps it explains. Only lay out the full Markdown
/// when the reader opens the disclosure, including while the text streams in.
struct ReasoningDisclosure: View {
    let item: VPItem
    let live: Bool
    let expanded: Bool
    let preview: Bool
    let toggle: () -> Void
    let loadFullText: ((String) -> Void)?

    @Environment(\.timelineFindQuery) private var query

    var body: some View {
        let line = preview && !expanded ? ThoughtPreview.liveLine(item.text, streaming: live) : nil
        let available = item.textTruncated || !item.text.isEmpty
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 7) {
                    Image(systemName: "brain")
                        .font(.system(size: 12))
                        .frame(width: 16)
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .accessibilityLabel(Text("item.reasoning", bundle: .module))
                        .accessibilityHidden(live || line == nil)
                    if live || line == nil {
                        Text(live ? "activity.running.reasoning" : "item.reasoning", bundle: .module)
                            .foregroundStyle(live ? VeilTheme.primaryText.opacity(0.8) : VeilTheme.secondaryText)
                            .modifier(LiveShimmer(active: live))
                            .fixedSize()
                    }
                    if let line {
                        TimelineText(line)
                            .lineLimit(1)
                            .truncationMode(live ? .head : .tail)
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    if available {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    Spacer(minLength: 0)
                }
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.secondaryText)
                .timelineRowHover(enabled: available)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!available)
            .accessibilityHint(Text("activity.toggle", bundle: .module))

            if expanded && available {
                VStack(alignment: .leading, spacing: 6) {
                    if query.isEmpty {
                        AutoFollowingScrollView(isLive: live, topFadeHeight: 16) {
                            content
                                .padding(.trailing, 6)
                        }
                        .frame(maxHeight: ReasoningText.maxHeight, alignment: .top)
                    } else {
                        content
                    }
                    if item.textTruncated, let loadFullText {
                        Button { loadFullText(item.id) } label: {
                            Text("timeline.show_full", bundle: .module)
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.accent)
                        }
                        .buttonStyle(.plain)
                        .task(id: item.id) { loadFullText(item.id) }
                    }
                }
                .padding(.leading, 16)
                .overlay(alignment: .leading) {
                    Rectangle().fill(VeilTheme.separator).frame(width: 1)
                }
                .padding(.leading, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var content: some View {
        ReasoningText(item: item)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension EnvironmentValues {
    @Entry var reasoningDetail = false
}

/// A disclosure needs readable text during the first layout, even while the
/// worker is parsing a long thought. Only the expanded detail opts into this.
struct ReasoningText: View {
    static let maxHeight: CGFloat = 224
    let item: VPItem

    var body: some View {
        MarkdownView(item.text, fontSize: 13, muted: true).equatable()
            .environment(\.reasoningDetail, true)
    }
}
