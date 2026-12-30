import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ThreadWorkModeButton: View {
    @Environment(\.isThreadPageActive) private var active
    @Environment(\.isSecondarySplitPane) private var secondary
    @AppStorage(MacShortcut.key) private var shortcuts = ""
    let thread: VPThreadSummary
    let selected: Bool
    let toggle: () -> Void

    var body: some View {
        Group {
            if thread.supportsProgressPanel {
                Button(action: toggle) {
                    HStack(spacing: 5) {
                        Image(systemName: "person.3.fill")
                        ViewThatFits(in: .horizontal) {
                            Text("orchestration.mode").fixedSize()
                            Color.clear.frame(width: 0, height: 0)
                        }
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.link)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(VeilTheme.link.opacity(selected ? 0.13 : 0.055),
                                in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .keyboardShortcut(active && !secondary ? MacShortcut.value("toggle_orchestration", encoded: shortcuts) : nil)
                .help(Text("run.toggleInspector"))
                .accessibilityLabel(Text("run.inspector"))
                .accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                let orchestrated = thread.workMode == .orchestrated
                Image(systemName: orchestrated ? "person.3.fill" : "person")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(orchestrated ? VeilTheme.link : VeilTheme.secondaryText)
                    .frame(width: 20, height: 26)
                    .help(Text(orchestrated ? "orchestration.mode" : "orchestration.direct"))
                    .accessibilityLabel(Text("orchestration.work_mode"))
                    .accessibilityValue(Text(orchestrated ? "orchestration.mode" : "orchestration.direct"))
            }
        }.accessibilityIdentifier("thread.workMode")
    }
}

/// Preserve the user's view when an HSplitView remounts either conversation.
/// Only search and navigation state lives here. Network readers belong to the
/// visible pane, and neither the search text nor results are written to disk.
@MainActor @Observable
final class ThreadProgressSelection {
    enum Tab: String { case overview, tasks, history }
    var tab = Tab.overview
    var taskFilter: DelegatedWorkStatus?
    var taskSearch = ""
    var historySearch = ""
    var issuesOnly = false
    var includeEarlierTasks = false

    init() {
        #if DEBUG
        if let value = UserDefaults.standard.string(forKey: "VeilProgressTab") {
            if value == "earlierTasks" {
                tab = .tasks
                includeEarlierTasks = true
            } else {
                tab = Tab(rawValue: value) ?? .overview
            }
        }
        #endif
    }
}

struct ThreadProgressView: View {
    private typealias Tab = ThreadProgressSelection.Tab
    private enum Editor: String, Identifiable {
        case policy, decisions, roles
        var id: String { rawValue }
    }

    @Environment(HostStore.self) private var host
    @Environment(\.isThreadPageActive) private var active
    let thread: VPThreadSummary
    let draft: ThreadDraftModel
    let canDraft: Bool
    @Bindable var selection: ThreadProgressSelection
    @Binding var showsPlan: Bool
    @Binding var target: String?
    @Binding var missingCommand: Bool
    let command: (String) -> String?
    let close: () -> Void
    @State private var monitor = ThreadProgressMonitor()
    @State private var editor: Editor?
    @State private var copied = false

    private func reveal(_ id: String) {
        missingCommand = false
        target = id
    }

    private var observing: Bool { active && host.isConnected }
    private var pendingUpdates: [String: Int64] {
        guard observing else { return [:] }
        return monitor.tasks.newerPendingUpdates { host.shell.threads[$0]?.updatedAtMs }
    }
    private var periodicRefresh: Bool {
        guard observing, let value = monitor.snapshot else { return false }
        return value.active || ["running", "waiting", "queued", "retryStart"].contains(value.phase)
    }

    var body: some View {
        // Count the same scope that the list is showing. The overview always
        // uses just the current goal, independent of the user's task filters.
        let listedTasks = monitor.allTasks ?? monitor.tasks
        VStack(alignment: .leading, spacing: 0) {
            toolbar
            HStack(spacing: 0) {
                tabButton(.overview, "run.tab.progress")
                tabButton(.tasks, "run.tab.tasks", count: listedTasks.nodes.count)
                tabButton(.history, "run.tab.history")
            }
            .padding(.horizontal, 12)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("run.tabs")
            .background(alignment: .bottom) { Divider() }
            if !host.isConnected {
                Label("run.offline", systemImage: "wifi.slash")
                    .font(.callout).padding(12)
            } else if let failure = monitor.failure {
                HStack {
                    Text(verbatim: AgentLibraryModel.message(failure)).lineLimit(3)
                    Spacer()
                    Button("host.retry") { monitor.refresh() }
                }.font(.callout).padding(12)
            }
            if target != nil || missingCommand {
                HStack(spacing: 7) {
                    if target != nil { ProgressView().controlSize(.small) }
                    Text(target != nil ? "run.findingCommand" : "run.commandMissing")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(target != nil ? "orchestration.cancel" : "action.close") {
                        target = nil
                        missingCommand = false
                    }
                }.font(.callout).padding(12)
            }
            if let snapshot = monitor.snapshot {
                switch selection.tab {
                case .overview:
                    ThreadRunOverview(snapshot: snapshot, tasks: monitor.tasks, receivedAt: monitor.receivedAt,
                                      connected: host.isConnected && monitor.failure == nil,
                                      canDraft: canDraft, draft: draft, command: command, reveal: reveal,
                                      edit: { editor = .policy }, showTasks: { filter in
                        selection.taskFilter = filter
                        selection.includeEarlierTasks = false
                        selection.taskSearch = ""
                        selection.tab = .tasks
                    })
                case .tasks:
                    ThreadRunTasks(tasks: listedTasks, search: $selection.taskSearch, filter: $selection.taskFilter,
                                   earlierTasks: snapshot.earlierTasks, includeEarlier: $selection.includeEarlierTasks,
                                   loading: selection.includeEarlierTasks && monitor.allTasks == nil && monitor.failure == nil
                                        && host.isConnected)
                case .history:
                    ThreadRunHistory(monitor: monitor, connected: host.isConnected, search: $selection.historySearch,
                                     issuesOnly: $selection.issuesOnly, reveal: reveal)
                }
            } else if host.isConnected && monitor.failure == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { Spacer() }
        }
        .foregroundStyle(VeilTheme.primaryText)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VeilTheme.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread.progress")
        .sheet(item: $editor) { item in
            switch item {
            case .policy:
                if let snapshot = monitor.snapshot {
                    ThreadPolicyEditor(initial: .init(snapshot.policy), creating: false) { policy, original in
                        defer { monitor.refresh() }
                        _ = try await host.request(.threadPolicyPut, .with {
                            $0.threadID = thread.id
                            $0.policy = policy.policy
                            $0.expected = original.policy
                        })
                    }
                }
            case .decisions: ThreadDecisionSettings(threadID: thread.id)
            case .roles: OrchestrationEditor(threadID: thread.id)
            }
        }
        .task(id: observing) {
            guard observing else { return }
            await monitor.observe(threadID: thread.id) { try await host.request(.threadProgressGet, $0) }
        }
        .onChange(of: thread.updatedAtMs) { if observing { monitor.refresh() } }
        .onChange(of: pendingUpdates) { old, new in
            if new.contains(where: { old[$0.key] != $0.value }) { monitor.refresh() }
        }
        .onChange(of: selection.tab, initial: true) { monitor.showHistory(selection.tab == .history) }
        .onChange(of: selection.tab == .tasks && selection.includeEarlierTasks, initial: true) {
            monitor.showEarlierTasks(selection.tab == .tasks && selection.includeEarlierTasks)
        }
        .onChange(of: monitor.snapshot?.earlierTasks) {
            if monitor.snapshot?.earlierTasks == false { selection.includeEarlierTasks = false }
        }
        .onChange(of: selection.tab == .overview && monitor.snapshot?.steps.isEmpty == false, initial: true) {
            showsPlan = selection.tab == .overview && monitor.snapshot?.steps.isEmpty == false
        }
        .onDisappear {
            showsPlan = false
            target = nil
            missingCommand = false
        }
        .task(id: periodicRefresh) {
            guard periodicRefresh else { return }
            // A quiet command or a child outside the shell's hot set still settles.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                monitor.refresh()
            }
        }
        .task(id: copied) {
            if copied {
                try? await Task.sleep(for: .seconds(1.6))
                if !Task.isCancelled { copied = false }
            }
        }
        #if DEBUG
        .onChange(of: monitor.snapshot != nil) {
            if UserDefaults.standard.string(forKey: "VeilProgressTab") == "policy" { editor = .policy }
        }
        #endif
    }

    private func tabButton(_ target: Tab, _ title: LocalizedStringKey, count: Int = 0) -> some View {
        Button { selection.tab = target } label: {
            HStack(spacing: 5) {
                Text(title)
                if count > 0 { Text(verbatim: count.formatted()).monospacedDigit() }
            }
            .font(.system(size: 13, weight: selection.tab == target ? .semibold : .regular))
            .foregroundStyle(selection.tab == target ? VeilTheme.primaryText : VeilTheme.secondaryText)
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 32)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                if selection.tab == target {
                    Capsule().fill(VeilTheme.link).frame(height: 2).padding(.horizontal, 10)
                }
            }
        }
        .buttonStyle(HoverHighlightStyle())
        .accessibilityAddTraits(selection.tab == target ? .isSelected : [])
        .accessibilityIdentifier("run.tab." + target.rawValue)
    }

    private var toolbar: some View {
        HStack(spacing: 3) {
            Text("run.inspector").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if copied {
                Image(systemName: "checkmark").foregroundStyle(VeilTheme.added)
                    .accessibilityLabel(Text("run.copied"))
            }
            RoundToolbarButton(icon: "slider.horizontal.3", help: "run.policy") { editor = .policy }
                .disabled(monitor.snapshot == nil || !host.isConnected)
                .accessibilityIdentifier("run.edit")
            Menu {
                Button { monitor.refresh() } label: { Label("run.refresh", systemImage: "arrow.clockwise") }
                    .disabled(!host.isConnected)
                if let snapshot = monitor.snapshot {
                    Button {
                        let board = NSPasteboard.general
                        board.clearContents()
                        copied = board.setString(RunLabels.summary(snapshot), forType: .string)
                    } label: { Label("run.copy", systemImage: "doc.on.doc") }
                }
                Divider()
                Button("decision.title") { editor = .decisions }.disabled(!host.isConnected)
                Button("orchestration.override") { editor = .roles }.disabled(!host.isConnected)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(HoverHighlightStyle())
            .accessibilityLabel(Text("action.more")).help(Text("action.more"))
            RoundToolbarButton(icon: "xmark", help: "action.close", action: close)
                .accessibilityIdentifier("run.close")
        }
        .padding(.leading, 16).padding(.trailing, 9).padding(.top, 8).padding(.bottom, 3)
    }
}
