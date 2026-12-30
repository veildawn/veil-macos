import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ThreadRunTasks: View {
    @Environment(WindowModel.self) private var window
    @Environment(\.isSecondarySplitPane) private var secondary
    let tasks: OrchestrationTasks
    @Binding var search: String
    @Binding var filter: DelegatedWorkStatus?
    let earlierTasks: Bool
    @Binding var includeEarlier: Bool
    let loading: Bool

    var body: some View {
        let rows = tasks.matching(search, status: filter, roleName: RunLabels.roleName)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    if loading {
                        ProgressView().controlSize(.small).padding(16).frame(maxWidth: .infinity)
                    } else if rows.isEmpty {
                        Text(tasks.nodes.isEmpty ? "run.noChildren" : "run.noMatches")
                            .foregroundStyle(VeilTheme.secondaryText).padding(16)
                    }
                    ForEach(rows, id: \.thread.id) { node in
                        row(node)
                        Divider().padding(.horizontal, 16)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 8) {
                        filters
                        if earlierTasks {
                            Toggle("run.includeEarlier", isOn: $includeEarlier)
                                .toggleStyle(.checkbox).font(.callout)
                                .accessibilityIdentifier("run.earlierTasks")
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(VeilTheme.background)
                }
            }
        }
        .accessibilityIdentifier("run.tasks")
    }

    private var filters: some View {
        HStack(spacing: 8) {
            LibrarySearchField(text: $search, placeholder: "run.searchTasks")
            Menu {
                Picker("run.filter", selection: $filter) {
                    Text("run.all").tag(DelegatedWorkStatus?.none)
                    ForEach(DelegatedWorkStatus.allCases, id: \.self) { status in
                        Text(verbatim: status.label + " · " + (tasks.counts[status] ?? 0).formatted())
                            .tag(Optional(status))
                    }
                }.pickerStyle(.inline)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                    Text(verbatim: filter?.label ?? String(localized: "run.all"))
                }.lineLimit(1).font(.callout)
            }.fixedSize().menuStyle(.borderlessButton).accessibilityLabel(Text("run.filter"))
        }
    }

    private func open(_ id: String) {
        if secondary, id != window.selectedThread { window.splitThreadID = id }
        else { window.go(.thread(id)) }
    }

    /// Keep the main thread and task filters in place when comparing workers.
    private func toggleSplit(_ id: String) {
        guard !secondary, id != window.selectedThread else { return }
        if window.splitThreadID == nil || window.splitThreadID == id {
            window.toggleSplit(fallbackThreadID: id)
        } else {
            window.splitThreadID = id
        }
    }

    private func row(_ node: VPOrchestrationNode) -> some View {
        let child = node.thread
        let status = DelegatedWorkStatus(node)
        let state: String = switch node.outcome {
        case "failed": VeilLabels.status(.failed)
        case "unavailable": RunLabels.action("unavailable")
        case "limited": VeilLabels.status(.limited)
        default: status == .attention && node.outcome.isEmpty ? VeilLabels.status(child.status) : status.label
        }
        let role = RunLabels.roleName(child.roleID)
        let metadata = [node.earlierGoal ? String(localized: "run.earlierGoal") : "", state, role, child.selection.model,
                        child.usedFallback ? String(localized: "orchestration.fallback") : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Button { open(child.id) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: status.symbol).foregroundStyle(status.color).frame(width: 16)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: HiddenControlVisuals.visualize(VeilLabels.title(child)))
                                .font(.system(size: 13, weight: .medium)).lineLimit(3)
                                .multilineTextAlignment(.leading)
                            Text(verbatim: HiddenControlVisuals.visualize(metadata))
                                .font(.callout).foregroundStyle(VeilTheme.secondaryText)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        if secondary {
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(5).contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .help(Text("run.openTask"))
                if !secondary {
                    let selected = window.splitThreadID == child.id
                    let help: LocalizedStringKey = selected ? "split.close" : "run.openSplit"
                    Button { toggleSplit(child.id) } label: {
                        Image(systemName: selected ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                            .font(.system(size: 13))
                            .foregroundStyle(selected ? VeilTheme.link : VeilTheme.secondaryText)
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle())
                    .accessibilityIdentifier("run.task.split")
                    .accessibilityLabel(Text(help) + Text(verbatim: " " + HiddenControlVisuals.visualize(VeilLabels.title(child))))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(Text(help))
                }
            }
            .contextMenu {
                Button("run.openTask") { open(child.id) }
                if !secondary {
                    Button(window.splitThreadID == child.id ? "split.close" : "run.openSplit") { toggleSplit(child.id) }
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                if !node.waitingReason.isEmpty {
                    Text(verbatim: RunLabels.action(node.waitingReason)).font(.callout)
                        .foregroundStyle(node.waitingReason == "dependencyFailed" ? VeilTheme.danger : VeilTheme.primaryText)
                }
                if node.reopened {
                    Text("run.reopened").font(.caption).foregroundStyle(VeilTheme.secondaryText)
                }
                ForEach(node.dependsOn, id: \.self) { id in
                    if let dep = tasks[id] {
                        Button { open(id) } label: {
                            Label {
                                Text(verbatim: HiddenControlVisuals.visualize(VeilLabels.title(dep.thread))).lineLimit(2)
                            } icon: {
                                Image(systemName: "link")
                            }.font(.callout)
                        }.buttonStyle(.link).help(Text("run.dependency"))
                    } else {
                        Text(verbatim: id).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                DisclosureGroup("run.path") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: node.sourceTurnID + " → " + node.turnID)
                        if !node.checkpoint.isEmpty { Text(verbatim: node.checkpoint) }
                    }.font(.caption.monospaced()).textSelection(.enabled)
                }.font(.caption).foregroundStyle(VeilTheme.secondaryText)
            }.padding(.leading, 29)
        }
        .padding(.leading, min(45, CGFloat(max(0, Int(node.depth) - 1)) * 14))
        .padding(.horizontal, 11).padding(.vertical, 9)
    }
}
