import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct SidebarThreadRow: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let threadID: String
    let indent: CGFloat
    var fallback: VPThreadSummary? = nil
    // Only ambiguous Recent titles need labels. A missing project in that
    // table still gets the scratch subtitle.
    var subtitleLabels: [String: String]? = nil

    var body: some View {
        // A conditional child directly inside a lazy ForEach makes a jump
        // evaluate every preceding row. Keep one layout child per ID even
        // while a conversation moves between its project and Needs You.
        ZStack(alignment: .leading) {
            if let thread = host.shell[thread: threadID] ?? fallback, !TeamPlan.isChat(thread) {
                SidebarThreadRowContent(thread: thread, fallback: fallback, indent: indent, showProjectSubtitle: subtitleLabels != nil,
                                        projectName: thread.projectID.isEmpty ? nil : subtitleLabels?[thread.projectID],
                                        selected: window[selected: threadID])
                    .equatable()
            }
        }
    }
}

private struct SidebarThreadRowContent: View, Equatable {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    let fallback: VPThreadSummary?
    let indent: CGFloat
    let showProjectSubtitle: Bool
    let projectName: String?
    let selected: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.selected == rhs.selected, lhs.indent == rhs.indent,
              lhs.showProjectSubtitle == rhs.showProjectSubtitle, lhs.projectName == rhs.projectName,
              lhs.fallback == rhs.fallback else { return false }
        // Layout, tooltip and accessibility only use these fields. Resolve
        // the latest lifecycle and permissions separately for menu actions.
        let a = lhs.thread, b = rhs.thread
        return a.id == b.id && a.status == b.status && a.pendingRequests == b.pendingRequests
            && a.pinned == b.pinned && a.driver == b.driver && a.taskID == b.taskID && a.memberID == b.memberID
            && a.title == b.title && a.initialPrompt == b.initialPrompt && a.completionSummary == b.completionSummary
    }

    var body: some View {
        let task = thread.taskID.isEmpty ? nil : host.shell[task: thread.taskID]
        let taskMember = task.flatMap { TaskStageStyle.assigneeMember(for: $0, host: host) }
            ?? (!thread.taskID.isEmpty && !thread.memberID.isEmpty ? host.team.member(id: thread.memberID) : nil)
        let title = VeilLabels.title(thread)
        let status = VeilLabels.status(thread.status)
        let details = [
            taskMember?.name ?? VeilLabels.driver(thread.driver),
            status,
            thread.pendingRequests > 0 ? "\(VeilLabels.group(.needsYou)) \(thread.pendingRequests.formatted())" : "",
            thread.pinned ? VeilLabels.group(.pinned) : "",
            thread.taskID.isEmpty ? "" : String(localized: "launch.intent.task"),
            task.map { TaskStageStyle.localizedTitle(for: $0.stage) } ?? ""
        ].filter { !$0.isEmpty }.joined(separator: ", ")
        return Button {
            if let current = host.shell[thread: thread.id] {
                guard !TeamPlan.isChat(current) else { return }
            } else {
                guard let fallback, !TeamPlan.isChat(fallback) else { return }
                _ = host.threadStore(for: thread.id, fallback: fallback)
            }
            window.go(.thread(thread.id))
        } label: {
            HStack(spacing: 8) {
                Group {
                    if let taskMember {
                        MemberAvatarView(taskMember.author, size: 15, animate: false)
                    } else {
                        AgentLogo(thread.driver, size: 14)
                    }
                }
                .frame(width: 18)
                .foregroundStyle(VeilTheme.secondaryText)
                if showProjectSubtitle {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: title)
                            .font(.system(size: 13, weight: selected ? .medium : .regular))
                            .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.primaryText.opacity(0.92))
                            .lineLimit(1)
                        if let projectName {
                            Text(verbatim: projectName)
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("new.project.scratch")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: selected ? .medium : .regular))
                        .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.primaryText.opacity(0.92))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if thread.pinned || !thread.taskID.isEmpty {
                    HStack(spacing: 5) {
                        if thread.pinned {
                            InspectorGlyph(.pin, size: 12, filled: true)
                                .help(Text(verbatim: VeilLabels.group(.pinned)))
                        }
                        if !thread.taskID.isEmpty {
                            InspectorGlyph(.checklist, size: 14)
                                .help(Text("launch.intent.task"))
                        }
                        if let task {
                            Circle()
                                .fill(TaskStageStyle.tint(for: task.stage))
                                .frame(width: 6, height: 6)
                                .help(Text(TaskStageStyle.title(for: task.stage)))
                        }
                    }
                    .foregroundStyle(VeilTheme.secondaryText)
                }
                ThreadIndicator(thread: thread).fixedSize()
            }
            .padding(.leading, 10 + indent)
            .padding(.trailing, 10)
            .padding(.vertical, showProjectSubtitle ? 5 : 0)
            .frame(minHeight: showProjectSubtitle ? 38 : 30, maxHeight: showProjectSubtitle ? nil : 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: VeilTheme.Metrics.rowRadius, selected: selected))
        .anchorPreference(key: SidebarThreadBounds.self, value: .bounds) { [thread.id: $0] }
        .help(Text(verbatim: tooltip(for: thread, title: title, projectName: projectName, status: status)))
        .accessibilityLabel(Text(verbatim: accessibilityLabel(title: title, projectName: projectName)))
        .accessibilityValue(Text(verbatim: details))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("sidebar.thread.\(thread.id)")
        .contextMenu { SidebarThreadMenu(id: thread.id, fallback: fallback) }
    }

    private func projectLabel(projectName: String?) -> String {
        projectName ?? String(localized: "new.project.scratch")
    }

    private func accessibilityLabel(title: String, projectName: String?) -> String {
        showProjectSubtitle ? "\(title), \(projectLabel(projectName: projectName))" : title
    }

    private func tooltip(for thread: VPThreadSummary, title: String, projectName: String?, status: String) -> String {
        var parts: [String] = [title]
        if showProjectSubtitle {
            parts.append(projectLabel(projectName: projectName))
        }
        if !thread.initialPrompt.isEmpty, thread.initialPrompt != thread.title {
            parts.append(thread.initialPrompt)
        }
        if !thread.completionSummary.isEmpty {
            parts.append(thread.completionSummary)
        } else {
            parts.append(status)
        }
        return parts.joined(separator: "\n")
    }
}

private struct SidebarThreadMenu: View {
    @Environment(HostStore.self) private var host
    let id: String
    let fallback: VPThreadSummary?

    var body: some View {
        if let thread = host.shell[thread: id] ?? fallback, !TeamPlan.isChat(thread) {
            ThreadActions(thread: thread)
        }
    }
}

// Only thread buttons contribute bounds. Headers, gaps and closed threads are not destinations.
struct SidebarThreadBounds: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct SidebarThreadDrops: ViewModifier {
    let onFiles: @MainActor ([URL], String) -> Void
    @State private var targets = Targets()

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(SidebarThreadBounds.self) { bounds in
                GeometryReader { proxy in
                    let frames = bounds.mapValues { proxy[$0] }
                    Color.clear
                        .onChange(of: frames, initial: true) { targets.frames = frames }
                    if let point = targets.location, let frame = frames.values.first(where: { $0.contains(point) }) {
                        RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous)
                            .strokeBorder(VeilTheme.accent, lineWidth: 1.5)
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)
                    }
                }
                .clipped()
                .allowsHitTesting(false)
            }
            .onDrop(of: [.fileURL], delegate: Delegate(targets: targets, onFiles: onFiles))
    }

    // The overlay and DropInfo both use the scroll viewport's coordinates.
    // Updating the hit map while scrolling must not invalidate the list.
    @MainActor @Observable fileprivate final class Targets {
        @ObservationIgnored var frames: [String: CGRect] = [:]
        var location: CGPoint?

        func thread(at point: CGPoint) -> String? {
            frames.first { $0.value.contains(point) }?.key
        }
    }

    private struct Delegate: DropDelegate {
        let targets: Targets
        let onFiles: @MainActor ([URL], String) -> Void

        func dropEntered(info: DropInfo) { targets.location = info.location }
        func dropExited(info: DropInfo) { targets.location = nil }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            targets.location = info.location
            return DropProposal(operation: targets.thread(at: info.location) == nil ? .forbidden : .copy)
        }

        func performDrop(info: DropInfo) -> Bool {
            targets.location = nil
            guard let threadID = targets.thread(at: info.location) else { return false }
            return ComposerDropHelper.handleDrop(
                providers: info.itemProviders(for: [.fileURL]),
                onFiles: { onFiles($0, threadID) },
                onImageData: { _ in }
            )
        }
    }
}
