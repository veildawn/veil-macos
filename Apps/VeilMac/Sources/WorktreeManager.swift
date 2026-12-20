import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct CleanupPolicyCard: View {
    let settings: VPHostSettings
    let save: (VPHostSettings) -> Void

    var body: some View {
        SettingsCard(title: "trees.cleanup", subtitle: "trees.cleanup_policy", scope: .host) {
            Toggle("trees.auto", isOn: Binding(get: { settings.cleanupMergedWorktrees }, set: { next in
                var update = settings
                update.cleanupMergedWorktrees = next
                save(update)
            }))
        }
    }
}

struct WorktreeManagerButton: View {
    let projectID: String
    var focus: WorktreeMergeQueueFocus? = nil
    @State private var showing = false
    var body: some View {
        Button("trees.manage") { showing = true }
            .buttonStyle(SecondaryCapsuleStyle())
            .sheet(isPresented: $showing) { WorktreeManager(projectID: projectID, focus: focus) }
    }
}

struct WorktreeManager: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    let projectID: String
    var focus: WorktreeMergeQueueFocus? = nil

    @State private var listing: VPWorkspaceWorktreesResponse?
    @State private var verify: VPProjectAction?
    @State private var configChecked = false
    @State private var state: WorktreeMergeQueueState
    @State private var blockers: [String: WorktreeEnqueueBlocker] = [:]
    @State private var notices: [WorktreeMergeQueuePlan.Notice] = []
    @State private var didApplyFocus = false
    @State private var publish = false
    @State private var running = false
    @State private var confirming = false
    @State private var cleaning = ""
    @State private var copiedExample = false

    init(projectID: String, focus: WorktreeMergeQueueFocus? = nil) {
        self.projectID = projectID
        self.focus = focus
        let saved = WorktreeMergeQueueStorage.load(projectID: projectID)
        _state = State(initialValue: saved)
        _publish = State(initialValue: saved.publish)
    }

    private struct QueueRow: Identifiable {
        struct ID: Hashable { let threadID: String }
        let index: Int
        let entry: WorktreeMergeQueueEntry
        let tree: VPWorktreeInfo?
        var id: ID { ID(threadID: entry.threadID) }
    }

    private var members: [VPWorktreeInfo] {
        listing?.worktrees.filter { !$0.isMain && !$0.threadID.isEmpty } ?? []
    }

    private var queueRows: [QueueRow] {
        state.entries.enumerated().map { index, entry in
            QueueRow(index: index, entry: entry, tree: members.first { $0.threadID == entry.threadID })
        }
    }

    private var projectRoot: String {
        host.shell.projects[projectID]?.rootPath ?? ""
    }

    private var verifyExample: String {
        """
        {
          "verify": "swift test"
        }
        """
    }

    private var focusedBlocker: WorktreeEnqueueBlocker? {
        guard let focus else { return nil }
        if state.entries.contains(where: { $0.threadID == focus.threadID }) { return nil }
        return blockers[focus.threadID] ?? (listing != nil ? WorktreeMergeQueuePlan.blocker(for: members.first { $0.threadID == focus.threadID }, context: makeContext()) : nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("trees.manage").font(.headline)
                Spacer()
                Button("trees.refresh") { Task { await load() } }.disabled(running)
                Button("orchestration.done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(running)
            }.padding()
            if running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("trees.running").font(.caption).foregroundStyle(.secondary)
                }.padding(.bottom, 6)
            }
            List {
                if let focus {
                    sourceSection(focus)
                }
                if configChecked, verify == nil {
                    verifySetupSection
                }
                if !notices.isEmpty || !state.lastErrorCode.isEmpty {
                    noticesSection
                }
                if let listing {
                    Section {
                        HStack {
                            LabeledContent("trees.base", value: listing.baseline)
                            if !listing.baselineHead.isEmpty {
                                Text(verbatim: String(listing.baselineHead.prefix(8)))
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                        if members.isEmpty { Text("trees.empty").foregroundStyle(.secondary) }
                        ForEach(members, id: \.threadID) { tree in member(tree) }
                    }
                    if !members.isEmpty && listing.baselineHead.isEmpty {
                        Text("trees.clean_base").foregroundStyle(.orange)
                    }
                }
                if !state.entries.isEmpty {
                    queueSection
                }
                if !state.completed.isEmpty {
                    completedSection
                }
            }.disabled(running)
        }
        .frame(width: 640, height: 620)
        .task { await load() }
        .onChange(of: host.taskRevision) { _, _ in
            if !running { reconcile(advanceOwnBaseline: false) }
        }
        .interactiveDismissDisabled(running)
        .confirmationDialog("trees.confirm", isPresented: $confirming, titleVisibility: .visible) {
            Button(publish ? "trees.push" : "trees.merge") { Task { await integrate() } }
        } message: {
            confirmationMessage
        }
        .confirmationDialog("trees.clean_confirm", isPresented: Binding(get: { !cleaning.isEmpty }, set: { if !$0 { cleaning = "" } }),
                            titleVisibility: .visible, presenting: cleaning) { id in
            Button("trees.remove", role: .destructive) { Task { await remove(id) } }
        } message: { id in
            Text(verbatim: members.first(where: { $0.threadID == id })?.branch ?? "")
        }
    }

    // MARK: Sections

    @ViewBuilder
    private func sourceSection(_ focus: WorktreeMergeQueueFocus) -> some View {
        let tree = members.first { $0.threadID == focus.threadID }
        let title = focus.title.isEmpty ? (tree.map { displayTitle(for: $0.threadID, fallback: $0.branch) } ?? focus.threadID) : focus.title
        Section("trees.source_task") {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).fontWeight(.medium).lineLimit(1)
                    if let tree {
                        Text(verbatim: tree.branch).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if !focus.threadID.isEmpty {
                    Button("launch.open_thread") { openThread(focus.threadID, terminalID: "") }
                        .buttonStyle(.borderless)
                }
            }
            if let queuedIndex = state.entries.firstIndex(where: { $0.threadID == focus.threadID }) {
                Label("trees.source_queued \(Int(queuedIndex + 1))", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(VeilTheme.added)
            } else if let blocker = focusedBlocker {
                Label(blocker.messageKey, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(VeilTheme.warning)
                Text(blocker.recoveryKey)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var verifySetupSection: some View {
        Section("trees.verify_setup") {
            Text("trees.no_verify").foregroundStyle(.secondary)
            if !projectRoot.isEmpty {
                LabeledContent("trees.verify_config_file", value: ".veil/project.json")
                    .font(.caption.monospaced())
            }
            Text(verbatim: verifyExample)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6))
            Text("trees.verify_setup_hint").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(copiedExample ? "settings.copied" : "trees.copy_example") {
                    NSPasteboard.general.clearContents()
                    copiedExample = NSPasteboard.general.setString(verifyExample, forType: .string)
                }
                .buttonStyle(.borderless)
                if !projectRoot.isEmpty, FileManager.default.fileExists(atPath: "\(projectRoot)/.veil/project.json") {
                    Button("settings.projects.open_config") {
                        let url = URL(fileURLWithPath: projectRoot).appendingPathComponent(".veil/project.json")
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private var noticesSection: some View {
        Section("trees.state_changes") {
            if !state.lastErrorCode.isEmpty {
                Label {
                    Text("trees.run_unconfirmed \(state.lastErrorCode)")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VeilTheme.warning)
                }
            }
            ForEach(Array(notices.enumerated()), id: \.offset) { _, notice in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath").font(.caption).foregroundStyle(VeilTheme.warning)
                    Text(verbatim: noticeText(notice)).font(.caption).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var queueSection: some View {
        Section {
            Text("trees.instructions").foregroundStyle(.secondary)
            ForEach(queueRows) { row in
                queueRow(row)
            }
            if let verify {
                LabeledContent("trees.verify_command") {
                    Text(verbatim: HiddenControlVisuals.visualize(verify.command))
                        .font(.callout.monospaced()).textSelection(.enabled)
                        .lineLimit(3).truncationMode(.middle)
                }
            }
            Toggle("trees.publish", isOn: $publish)
            Text(publish ? "trees.publish_warning" : "trees.merge_warning").foregroundStyle(.orange)
            HStack {
                Button("trees.run") { confirming = true }
                    .disabled(!canRun)
                if !state.completed.isEmpty {
                    Text("trees.completed_skipped \(Int(state.completed.count))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("trees.queue")
        }
    }

    private func queueRow(_ row: QueueRow) -> some View {
        let entry = row.entry
        let failure = entry.status.failure
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: (row.index + 1).formatted()).monospacedDigit().foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: displayTitle(for: entry.threadID, fallback: entry.title))
                        .fontWeight(.medium).lineLimit(1)
                    Text(verbatim: entry.branch).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text(entry.status.isUnknown ? LocalizedStringKey("trees.unknown_step") : (failure == nil ? LocalizedStringKey("trees.queued_step") : label(failure!.step)))
                    .font(.caption)
                    .foregroundStyle(entry.status.isUnknown ? Color.orange : (failure == nil ? Color.secondary : Color.red))
                Button { move(row.index, by: -1) } label: { Image(systemName: "arrow.up") }
                    .disabled(row.index == 0).help(Text("trees.earlier"))
                Button { move(row.index, by: 1) } label: { Image(systemName: "arrow.down") }
                    .disabled(row.index >= state.entries.count - 1).help(Text("trees.later"))
                Button { removeFromQueue(entry.threadID) } label: { Image(systemName: "minus.circle") }
                    .help(Text("trees.remove_from_queue"))
            }.buttonStyle(.borderless)
            if let blocker = blockers[entry.threadID] {
                Label(blocker.messageKey, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(VeilTheme.warning)
            }
            if let failure {
                if let exitCode = failure.exitCode {
                    Text("pipeline.exit \(Int(exitCode))").font(.caption)
                }
                ForEach(failure.conflicts, id: \.self) {
                    Text(verbatim: HiddenControlVisuals.visualize($0)).font(.caption.monospaced()).foregroundStyle(VeilTheme.warning)
                }
                if !failure.recoveryRef.isEmpty {
                    Text(verbatim: failure.recoveryRef).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    if !entry.threadID.isEmpty {
                        Button("launch.open_thread") { openThread(entry.threadID, terminalID: "") }
                            .buttonStyle(.borderless)
                    }
                    if !failure.terminalID.isEmpty {
                        Button("trees.view_verify_output") { openThread(entry.threadID, terminalID: failure.terminalID) }
                            .buttonStyle(.borderless)
                    }
                    if !failure.pullRequestURL.isEmpty {
                        Link("trees.open_pr", destination: URL(string: failure.pullRequestURL) ?? URL(fileURLWithPath: "/"))
                    }
                }.font(.caption)
            }
        }.textSelection(.enabled)
    }

    private var completedSection: some View {
        Section {
            ForEach(state.completed) { item in
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(VeilTheme.added)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: displayTitle(for: item.threadID, fallback: item.title)).lineLimit(1)
                        Text(verbatim: item.branch).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if !item.pullRequestURL.isEmpty {
                        Link("trees.open_pr", destination: URL(string: item.pullRequestURL) ?? URL(fileURLWithPath: "/"))
                            .font(.caption)
                    } else {
                        Text("trees.completed").font(.caption).foregroundStyle(VeilTheme.added)
                    }
                }
            }
            Button("trees.clear_completed") {
                state.completed = []
                WorktreeMergeQueueStorage.save(state)
            }.buttonStyle(.borderless).font(.caption)
        } header: {
            Text("trees.completed_history")
        }
    }

    private func member(_ tree: VPWorktreeInfo) -> some View {
        let blocker = blockers[tree.threadID]
        let inQueue = state.entries.contains { $0.threadID == tree.threadID }
        let wasCompleted = state.completed.contains { $0.threadID == tree.threadID }
        return HStack {
            if verify != nil {
                Toggle(isOn: Binding(get: { inQueue }, set: { add in
                    toggle(tree, add: add)
                })) { Text("trees.queue") }.labelsHidden().toggleStyle(.checkbox)
                    .disabled(!inQueue && (blocker != nil || wasCompleted))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: displayTitle(for: tree.threadID, fallback: tree.branch)).fontWeight(.medium).lineLimit(1)
                Text(verbatim: tree.branch).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                if let blocker {
                    Text(blocker.messageKey).font(.caption).foregroundStyle(VeilTheme.warning)
                } else if wasCompleted {
                    Text("trees.already_completed").font(.caption).foregroundStyle(VeilTheme.added)
                }
            }
            Spacer()
            if tree.dirty { Text("trees.dirty").font(.caption).foregroundStyle(.orange) }
            if tree.hasAllocatedBytes {
                Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(clamping: tree.allocatedBytes), countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if tree.mergedAndClean {
                Button("trees.remove") { cleaning = tree.threadID }.buttonStyle(.borderless)
            }
        }
    }

    // MARK: Confirmation & Actions

    private var canRun: Bool {
        guard !running, listing != nil, verify != nil, !state.entries.isEmpty else { return false }
        return blockers.isEmpty
    }

    @ViewBuilder
    private var confirmationMessage: some View {
        let branches = state.entries.map(\.branch).joined(separator: " → ")
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: branches)
            if !notices.isEmpty {
                ForEach(Array(notices.enumerated()), id: \.offset) { _, notice in
                    Text(verbatim: noticeText(notice))
                }
            }
            if !state.completed.isEmpty {
                Text("trees.confirm_skipped \(Int(state.completed.count))")
            }
            Text(publish ? "trees.publish_warning" : "trees.merge_warning")
        }
    }

    private func makeContext() -> WorktreeMergeQueuePlan.Context {
        WorktreeMergeQueuePlan.Context(
            hasVerify: verify != nil,
            verifyDigest: verify?.digest ?? "",
            listingLoaded: listing != nil,
            baseline: listing?.baseline ?? "",
            baselineHead: listing?.baselineHead ?? "",
            projectUnavailable: host.shell.projects[projectID]?.status == .unavailable,
            threads: host.shell.threads,
            tasks: host.shell.tasks
        )
    }

    private func reconcile(advanceOwnBaseline: Bool) {
        let result = WorktreeMergeQueuePlan.reconcile(
            state,
            members: members,
            context: makeContext(),
            advanceOwnBaseline: advanceOwnBaseline
        )
        state = result.state
        blockers = result.blockers
        notices = result.notices
        WorktreeMergeQueueStorage.save(state)
        applyFocusIfNeeded()
    }

    private func applyFocusIfNeeded() {
        guard !didApplyFocus, let focus, !focus.threadID.isEmpty else { return }
        didApplyFocus = true
        guard let tree = members.first(where: { $0.threadID == focus.threadID }) else { return }
        let context = makeContext()
        guard WorktreeMergeQueuePlan.blocker(for: tree, context: context) == nil,
              !state.entries.contains(where: { $0.threadID == focus.threadID }),
              !state.completed.contains(where: { $0.threadID == focus.threadID }) else { return }
        var entry = WorktreeMergeQueuePlan.entry(for: tree, context: context)
        if !focus.taskID.isEmpty { entry.taskID = focus.taskID }
        if !focus.title.isEmpty { entry.title = focus.title }
        state.entries.append(entry)
        WorktreeMergeQueueStorage.save(state)
    }

    private func displayTitle(for threadID: String, fallback: String) -> String {
        if let task = host.shell.tasks.values.first(where: { $0.threadID == threadID && !$0.title.isEmpty }) {
            return task.title
        }
        if let title = host.shell.threads[threadID]?.title, !title.isEmpty { return title }
        return fallback
    }

    private func toggle(_ tree: VPWorktreeInfo, add: Bool) {
        state.entries.removeAll { $0.threadID == tree.threadID }
        if add {
            state.entries.append(WorktreeMergeQueuePlan.entry(for: tree, context: makeContext()))
        }
        WorktreeMergeQueueStorage.save(state)
    }

    private func move(_ index: Int, by offset: Int) {
        let target = index + offset
        guard state.entries.indices.contains(index), state.entries.indices.contains(target) else { return }
        state.entries.swapAt(index, target)
        WorktreeMergeQueueStorage.save(state)
    }

    private func removeFromQueue(_ threadID: String) {
        state.entries.removeAll { $0.threadID == threadID }
        blockers.removeValue(forKey: threadID)
        WorktreeMergeQueueStorage.save(state)
    }

    private func openThread(_ threadID: String, terminalID: String) {
        dismiss()
        window.go(.thread(threadID))
        if !terminalID.isEmpty {
            window.presentTerminal(terminalID, for: threadID)
        }
    }

    private func label(_ step: String) -> LocalizedStringKey {
        switch step {
        case "done": "trees.completed"
        case "rebase": "trees.rebase_failed"
        case "verify": "trees.verify_failed"
        case "push": "trees.push_failed"
        case "pr": "trees.pr_failed"
        case "merge": "trees.merge_failed"
        case "changed": "trees.changed"
        default: "trees.changed"
        }
    }

    private func noticeText(_ notice: WorktreeMergeQueuePlan.Notice) -> String {
        switch notice {
        case .verifyMissing:
            String(localized: "trees.notice.verify_missing")
        case .verifyChanged:
            String(localized: "trees.notice.verify_changed")
        case .baselineChanged:
            String(localized: "trees.notice.baseline_changed")
        case let .headUpdated(id):
            String(localized: "trees.notice.head_updated \(displayTitle(for: id, fallback: id))")
        case let .unknownOutcome(id):
            String(localized: "trees.notice.unknown \(displayTitle(for: id, fallback: id))")
        }
    }

    private func load(advanceOwnBaseline: Bool = false) async {
        running = true
        defer { running = false }
        let query = VPWorkspaceWorktreesRequest.with { $0.projectID = projectID; $0.includeMaintenance = true }
        async let listingCall: VPWorkspaceWorktreesResponse? = host.call(.workspaceWorktrees, query)
        async let configCall: VPProjectAutomation? = host.call(.projectAutomation, VPProjectAutomationRequest.with { $0.projectID = projectID })
        let (nextListing, config) = await (listingCall, configCall)
        if let nextListing { listing = nextListing }
        if let config {
            verify = config.actions.first { $0.id == "verify" }
            configChecked = true
        }
        reconcile(advanceOwnBaseline: advanceOwnBaseline)
    }

    private func remove(_ id: String) async {
        guard !running && !id.isEmpty else { return }
        running = true
        let input = VPWorkspaceCleanupRequest.with { $0.threadID = id; $0.onlyMerged = true; $0.deleteBranch = true }
        let _: VPWorkspaceCleanupResponse? = await host.call(.workspaceCleanup, input)
        await load()
    }

    private func integrate() async {
        guard !running, listing != nil, let verify, !state.entries.isEmpty else { return }
        running = true
        defer { running = false }
        let prepared = WorktreeMergeQueuePlan.prepareRun(
            state,
            members: members,
            context: makeContext(),
            publish: publish
        )
        state = prepared
        WorktreeMergeQueueStorage.save(state)
        let input = VPWorkspaceIntegrateRequest.with {
            $0.projectID = projectID
            $0.baseline = prepared.baseline
            $0.baselineHead = prepared.baselineHead
            $0.draftPullRequests = publish
            $0.verifyDigest = verify.digest
            $0.targets = prepared.entries.map { entry in
                .with { $0.threadID = entry.threadID; $0.head = entry.head }
            }
        }
        do {
            let response: VPWorkspaceIntegrateResponse = try await host.request(.workspaceIntegrate, input)
            state = WorktreeMergeQueuePlan.apply(response: response, to: prepared)
            WorktreeMergeQueueStorage.save(state)
            if !response.results.isEmpty { host.taskRevision &+= 1 }
            await load(advanceOwnBaseline: true)
        } catch let remote as VPRemoteError {
            state = WorktreeMergeQueuePlan.failRun(prepared, errorCode: remote.error.code)
            WorktreeMergeQueueStorage.save(state)
            host.presentedError = remote.error
            await load()
        } catch {
            state = WorktreeMergeQueuePlan.failRun(prepared, errorCode: VPErrorCode.connectionClosed)
            WorktreeMergeQueueStorage.save(state)
            await load()
        }
    }
}

private extension WorktreeEnqueueBlocker {
    var messageKey: LocalizedStringKey {
        switch self {
        case .noVerify: "trees.blocker.no_verify"
        case .baselineNotReady: "trees.blocker.baseline_not_ready"
        case .missingWorktree: "trees.blocker.missing_worktree"
        case .unavailable: "trees.blocker.unavailable"
        case .delegatedSubtask: "trees.blocker.delegated"
        case .alreadyIntegrated: "trees.already_completed"
        case .busy: "trees.blocker.busy"
        case .dirty: "trees.blocker.dirty"
        case .noCommits: "trees.blocker.no_commits"
        }
    }

    var recoveryKey: LocalizedStringKey {
        switch self {
        case .noVerify: "trees.blocker.no_verify_help"
        case .baselineNotReady: "trees.clean_base"
        case .missingWorktree: "trees.blocker.missing_worktree_help"
        case .unavailable: "trees.blocker.unavailable_help"
        case .delegatedSubtask: "trees.blocker.delegated_help"
        case .alreadyIntegrated: "trees.blocker.already_help"
        case .busy: "trees.blocker.busy_help"
        case .dirty: "trees.blocker.dirty_help"
        case .noCommits: "trees.blocker.no_commits_help"
        }
    }
}
