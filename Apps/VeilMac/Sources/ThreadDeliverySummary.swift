import SwiftUI
import VeilProtocol
import VeilUI

/// Combine only sibling returns consumed together. A delivered notice may
/// represent a failed turn, even if its child has since completed a new turn.
struct ThreadDeliverySummary: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.isSecondarySplitPane) private var secondary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    let items: [VPItem]

    var body: some View {
        let issues = items.filter { issue($0) != nil }.count
        VStack(alignment: .leading, spacing: 6) {
            if items.count > 1 {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: issues > 0 ? "exclamationmark.circle.fill" : "person.2")
                            .foregroundStyle(issues > 0 ? VeilTheme.warning : VeilTheme.link)
                        Text("run.batch \(items.count)").fontWeight(.medium)
                        if issues > 0 {
                            Text(verbatim: String(localized: "run.attention") + " × " + issues.formatted())
                                .foregroundStyle(VeilTheme.warning).lineLimit(1)
                        } else if !expanded {
                            Text(verbatim: items.map(role).joined(separator: " · "))
                                .foregroundStyle(VeilTheme.secondaryText).lineLimit(1).layoutPriority(-1)
                        }
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText).rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                    .padding(.horizontal, 6).frame(minHeight: 26).contentShape(Rectangle())
                }.buttonStyle(HoverHighlightStyle())
                    .accessibilityIdentifier("run.deliveries")
            }
            if expanded || items.count == 1 {
                ForEach(items, id: \.id) { item in
                    if let id = item.notice.args["thread"] {
                        delivery(item, id: id)
                    }
                }.padding(.leading, items.count == 1 ? 6 : 28)
            }
        }
        .font(.system(size: 12.5))
    }

    private func delivery(_ item: VPItem, id: String) -> some View {
        Button {
            if secondary, id != window.selectedThread { window.splitThreadID = id }
            else { window.go(.thread(id)) }
        } label: {
            HStack(spacing: 6) {
                if let status = issue(item) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(VeilTheme.warning)
                    Text(verbatim: status).foregroundStyle(VeilTheme.warning)
                } else {
                    Image(systemName: "arrow.turn.down.right")
                    if items.count == 1 { Text("run.delivered").foregroundStyle(VeilTheme.secondaryText) }
                }
                Text(verbatim: role(item))
                if let child = host.shell[thread: id], !child.title.isEmpty {
                    Text(verbatim: HiddenControlVisuals.visualize(child.title))
                        .foregroundStyle(VeilTheme.primaryText).lineLimit(2).layoutPriority(-1)
                }
            }.frame(minHeight: 22).contentShape(Rectangle())
        }
        .buttonStyle(.link)
        .help(Text("run.openTask"))
    }

    private func issue(_ item: VPItem) -> String? {
        switch item.notice.args["outcome"] {
        case "failed": VeilLabels.status(.failed)
        case "limited": VeilLabels.status(.limited)
        case "interrupted": VeilLabels.status(.interrupted)
        default: nil
        }
    }

    private func role(_ item: VPItem) -> String {
        let value = RunLabels.roleName(item.notice.args["role"] ?? "")
        return value.isEmpty ? String(localized: "run.tab.tasks") : HiddenControlVisuals.visualize(value)
    }
}
