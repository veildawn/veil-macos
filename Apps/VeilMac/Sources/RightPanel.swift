import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Context for the conversation. The right sidebar owns the changes view.
struct RightPanel: View {
    @Environment(HostStore.self) private var host
    let thread: VPThreadSummary
    let items: [VPItem]
    let project: VPProject?
    let missingPath: String?
    @State private var allSources = false
    @State private var customizing = false
    @AppStorage(ThreadOverviewLayout.storageKey) private var layout = ThreadOverviewLayout()

    var body: some View {
        ViewThatFits(in: .vertical) {
            sections
            ScrollView { sections }
                .scrollIndicators(.never)
        }
        .popover(isPresented: $customizing, arrowEdge: .leading) { OverviewCustomization(layout: $layout) }
    }

    private var sections: some View {
        let visible = layout.visible(
            hasTools: host.isConnected && !thread.workspacePath.isEmpty,
            hasOverlap: !thread.workspaceOverlaps.isEmpty || thread.overlapScanPartial
        )
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("overview.title").font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 4)
                RoundToolbarButton(
                    icon: "slider.horizontal.3",
                    help: "overview.customize",
                    diameter: 26,
                    selected: customizing
                ) {
                    customizing = true
                }
            }
            if visible.isEmpty {
                Text("overview.empty").font(.callout).foregroundStyle(VeilTheme.secondaryText)
            }
            ForEach(visible, id: \.self) { section in
                if section != visible.first { Divider() }
                switch section {
                case .quota: OverviewQuotaSection(thread: thread)
                case .workspace: workspace
                case .tools: WorkspaceAutomationCard(thread: thread).id(thread.id)
                case .overlap: WorkspaceOverlapCard(thread: thread)
                case .sources: sources
                }
            }
        }
        .padding(16)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .padding(.leading, 12)
        .padding(.trailing, 16)
        .padding(.vertical, 12)
    }

    private var location: String {
        let name = project?.name ?? (thread.workspacePath as NSString).lastPathComponent
        return thread.branch.isEmpty ? name : "\(name) · \(thread.branch)"
    }

    // MARK: Sources

    private var sourceEntries: [(icon: String, text: String)] {
        var seen: Set<String> = []
        var entries: [(String, String)] = []
        for item in items {
            switch item.kind {
            case .webSearch:
                if let detail = item.webSearchDetail, seen.insert("web:\(detail)").inserted { entries.append(("globe", detail)) }
            case .toolCall where !item.toolCall.hasSubagent:
                let source = ToolCallPresentation.sourceEntry(for: item.toolCall)
                if seen.insert(source.key).inserted { entries.append((source.icon, source.label)) }
            default:
                break
            }
        }
        return entries
    }

    private var sources: some View {
        PanelSection(title: "panel.sources") {
            let entries = sourceEntries
            if entries.isEmpty {
                Text("panel.sources.none").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
            }
            ForEach(Array(entries.prefix(allSources ? entries.count : 4).enumerated()), id: \.offset) { _, entry in
                HStack(spacing: 8) {
                    Image(systemName: entry.icon).font(.system(size: 11)).foregroundStyle(VeilTheme.secondaryText).frame(width: 16)
                    Text(verbatim: entry.text).font(.system(size: 12.5)).foregroundStyle(VeilTheme.primaryText).lineLimit(1).truncationMode(.middle)
                }
            }
            if entries.count > 4 {
                MoreButton(expanded: $allSources, count: entries.count)
            }
        }
    }

    // MARK: Workspace

    private var workspace: some View {
        PanelSection(title: "panel.workspace") {
            if !location.isEmpty {
                Row(icon: thread.branch.isEmpty ? "folder" : "arrow.triangle.branch", text: location)
            }
            let selectedProvider = host.shell.providers[thread.selection.instanceID]
            let agentName = selectedProvider.map(VeilLabels.instance) ?? VeilLabels.driver(thread.driver)
            let modelName = VeilLabels.selectionModel(thread.selection, in: selectedProvider)
            Row(agent: selectedProvider?.driver ?? thread.driver, text: [agentName, modelName].filter { !$0.isEmpty }.joined(separator: " · "))
            Row(icon: ModeMenu.icon(thread.runtimeMode), text: VeilLabels.mode(thread.runtimeMode))
            let plan = ThreadWorkspacePlan(thread: thread, project: project, parent: host.shell.threads[thread.parentThreadID],
                                           directoryMissing: missingPath == thread.workspacePath)
            Row(icon: plan.symbol, text: plan.notice ?? plan.title)
            if !thread.workspacePath.isEmpty {
                Text(verbatim: (thread.workspacePath as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// A symbol and a line of text; `agent` shows that agent's mark instead.
    private struct Row: View {
        var icon = ""
        var agent: String?
        let text: String

        var body: some View {
            HStack(spacing: 8) {
                Group {
                    if let agent { AgentLogo(agent, size: 13) } else { Image(systemName: icon).font(.system(size: 11)) }
                }
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(width: 16)
                Text(verbatim: text).font(.system(size: 12.5)).foregroundStyle(VeilTheme.primaryText).lineLimit(1)
            }
        }
    }
}

#Preview("Overview customize button") {
    HStack(spacing: 8) {
        Text("overview.title")
            .font(.system(size: 14, weight: .semibold))
        Spacer(minLength: 4)
        RoundToolbarButton(
            icon: "slider.horizontal.3",
            help: "overview.customize",
            diameter: 26
        ) { }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 11)
    .frame(width: 280)
    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .padding(12)
    .background(VeilTheme.background)
}

/// Non-Git workspaces have agent-reported edits but no checkpoint diff.
/// Preserve first-seen order and count each reported path once.
struct ReportedFileChange {
    let path: String
    var additions = 0
    var deletions = 0

    static func collect(_ items: [VPItem]) -> [Self] {
        var files: [Self] = []
        var indices: [String: Int] = [:]
        for item in items where item.isAppliedFileChange {
            for change in item.fileChanges where !change.path.isEmpty {
                let index = indices[change.path] ?? files.count
                if index == files.count {
                    indices[change.path] = index
                    files.append(Self(path: change.path))
                }
                files[index].additions += Int(change.additions)
                files[index].deletions += Int(change.deletions)
            }
        }
        return files
    }
}

struct ReportedChanges: View {
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    let files: [ReportedFileChange]

    var body: some View {
        ScrollView {
            PanelSection(title: "panel.reported_changes") {
                ForEach(files, id: \.path) { file in
                    Button { window.openTool(.files, for: thread.id, filePath: file.path) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.text").font(.system(size: 11)).foregroundStyle(VeilTheme.tertiaryText)
                            Text(verbatim: relative(file.path)).font(.system(size: 12)).foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1).truncationMode(.head)
                            Spacer(minLength: 6)
                            ChangeCounts(additions: file.additions, deletions: file.deletions)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: absolute(file.path)))
                }
            }
            .padding(12)
        }
    }

    private func absolute(_ path: String) -> String {
        path.hasPrefix("/") || thread.workspacePath.isEmpty ? path : (thread.workspacePath as NSString).appendingPathComponent(path)
    }

    private func relative(_ path: String) -> String {
        let root = thread.workspacePath.hasSuffix("/") ? thread.workspacePath : thread.workspacePath + "/"
        return !thread.workspacePath.isEmpty && path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path
    }
}

struct PanelSection<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(VeilTheme.primaryText)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MoreButton: View {
    @Binding var expanded: Bool
    let count: Int

    var body: some View {
        Button { expanded.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.up" : "ellipsis").font(.system(size: 10)).frame(width: 16)
                Text(expanded ? "panel.show_less" : "panel.show_all \(count)").font(.system(size: 12))
            }
            .foregroundStyle(VeilTheme.secondaryText)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
