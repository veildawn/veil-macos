import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct TaskExecutionButton: View {
    @Environment(HostStore.self) private var host
    let task: VPTaskSummary

    var body: some View {
        if task.stage == .inProgress, !task.threadID.isEmpty,
           task.substate == .running || task.substate == .paused {
            let paused = task.substate == .paused
            Button {
                Task { await host.toggleTaskExecution(task) }
            } label: {
                Label(paused ? LocalizedStringKey("task.action.continue") : LocalizedStringKey("task.action.pause"),
                      systemImage: paused ? "play.fill" : "pause.fill")
            }
            .disabled(!host.isConnected || host.pendingTaskControls.contains(task.id))
        }
    }
}

/// Reusable live task card rendered on the Board Tasks view (MA-82) and in Team Chat timelines (MA-90).
/// Shows title, assignee (+ fallback), project/branch, substate/block reason, timing,
/// plus optional change stats, evidence badge, subtask progress, and one primary stage action.
struct TaskCardView: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let task: VPTaskSummary
    var selected: Bool = false
    var compact: Bool = false
    var onSelect: (() -> Void)? = nil

    @State private var hovering = false
    @State private var busy = false
    @State private var showWorktreeManager = false

    private var project: VPProject? { host.shell.projects[task.projectID] }
    private var member: VPTeamMember? { TaskStageStyle.assigneeMember(for: task, host: host) }

    private var unassigned: Bool { !task.hasAssignee || task.substate == .unassigned }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header + body clickable to open task detail.
            Button {
                if let onSelect { onSelect() }
                else { window.presentedTaskID = task.id }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        if compact {
                            Circle()
                                .fill(TaskStageStyle.tint(for: task.stage))
                                .frame(width: 7, height: 7)
                                .padding(.top, 5)
                        }
                        Text(verbatim: task.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(compact ? 2 : 5)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(Text(verbatim: task.title))
                        Spacer(minLength: 4)
                        if task.roundCount > 1 {
                            Text("task.round.short \(Int(task.roundCount))")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(VeilTheme.tertiaryText)
                        }
                    }

                    metadata

                    // Substate + timing row.
                    HStack(spacing: 6) {
                        Text(verbatim: task.substate == .unassigned ? TaskStageStyle.localizedTitle(for: task.stage) : TaskStageStyle.statusLabel(for: task))
                            .font(.system(size: 11))
                            .foregroundStyle(task.stage == .needsYou ? VeilTheme.warning : VeilTheme.secondaryText)
                            .lineLimit(1)
                        if task.subtaskTotal > 0 {
                            Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                            Text("home.subtask_progress \(Int(task.subtaskDone)) \(Int(task.subtaskTotal))")
                                .font(.system(size: 11))
                                .foregroundStyle(task.subtaskNeedsYou > 0 ? VeilTheme.warning : VeilTheme.secondaryText)
                        }
                        Spacer(minLength: 4)
                        TimelineView(.periodic(from: .now, by: task.stage == .inProgress ? 1 : 60)) { context in
                            Text(verbatim: timingLabel(now: context.date))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                        }
                    }

                    // Conditional metrics: change stats + evidence badge.
                    if task.hasCurrentDelivery && (task.currentDelivery.changeStats.files > 0 || task.stage == .awaitingReview || task.stage == .done) {
                        let del = task.currentDelivery
                        HStack(spacing: 6) {
                            if del.changeStats.files > 0 {
                                Text("task.changes.files \(Int(del.changeStats.files))")
                                    .font(.system(size: 11))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                Text(verbatim: "+\(del.changeStats.additions)")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(VeilTheme.added)
                                Text(verbatim: "−\(del.changeStats.deletions)")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(VeilTheme.removed)
                            }
                            Spacer(minLength: 4)
                            if task.stage == .awaitingReview || del.evidenceLevel != .unspecified {
                                Text(TaskStageStyle.evidenceLabel(del))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(TaskStageStyle.evidenceTint(del))
                            }
                        }
                    }

                    // MA-79: File overlap hint from existing workspace conflict radar.
                    let overlaps = task.workspaceOverlaps.isEmpty
                        ? (host.shell.threads[task.threadID]?.workspaceOverlaps ?? [])
                        : task.workspaceOverlaps
                    if let first = overlaps.first {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                            Text("workspace.overlap.card \(Int(first.paths))")
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(VeilTheme.warning)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Single primary action per stage (§4.5, MA-82).
            primaryActionRow
        }
        .padding(compact ? 8 : 12)
        .background {
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            if selected {
                shape.fill(VeilTheme.rowSelected)
                    .overlay(shape.strokeBorder(VeilTheme.accent))
            } else if hovering {
                shape.fill(VeilTheme.surface)
            } else if !compact {
                shape.fill(VeilTheme.background)
            }
        }
        .onHover { hovering = $0 }
        .contextMenu { cardContextMenu }
        .sheet(isPresented: $showWorktreeManager) {
            if !task.projectID.isEmpty {
                WorktreeManager(
                    projectID: task.projectID,
                    focus: WorktreeMergeQueueFocus(threadID: task.threadID, taskID: task.id, title: task.title)
                )
                .environment(host)
                .environment(window)
            }
        }
    }

    private var metadata: some View {
        let owner = HStack(spacing: 6) {
            if let member {
                MemberAvatarView(member.author, size: 15, animate: false)
            } else if task.hasAssignee, !task.assignee.driver.isEmpty {
                AgentLogo(task.assignee.driver, size: 12).foregroundStyle(VeilTheme.secondaryText)
            }
            Text(verbatim: unassigned ? String(localized: "task.substate.unassigned") : TaskStageStyle.assigneeName(for: task, host: host))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(unassigned ? VeilTheme.warning : VeilTheme.secondaryText)
                .lineLimit(1)
            if task.hasAssignee, task.assignee.usedFallback, !task.assignee.fallbackFrom.isEmpty {
                Text("task.fallback_from \(task.assignee.fallbackFrom)")
                    .font(.system(size: 10))
                    .foregroundStyle(VeilTheme.warning)
                    .lineLimit(1)
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                owner
                if project != nil || !task.branch.isEmpty {
                    Text(verbatim: "·")
                    workspaceLabel
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                owner
                workspaceLabel
            }
        }
        .foregroundStyle(VeilTheme.secondaryText)
    }

    @ViewBuilder private var workspaceLabel: some View {
        if let project {
            Text(verbatim: project.displayName(in: host.shell.projects))
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(Text(verbatim: project.rootPath))
        }
        if !task.branch.isEmpty {
            Label { Text(verbatim: task.branch) } icon: { Image(systemName: "arrow.triangle.branch") }
                .font(.system(size: 10.5).monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .help(Text(verbatim: task.branch))
        }
    }

    @ViewBuilder
    private var primaryActionRow: some View {
        switch task.stage {
        case .todo:
            HStack {
                Spacer()
                Button(unassigned ? "task.action.details" : "task.action.start") {
                    if unassigned {
                        if let onSelect { onSelect() } else { window.presentedTaskID = task.id }
                    } else {
                        busy = true
                        Task {
                            defer { busy = false }
                            _ = await host.startTask(id: task.id)
                        }
                    }
                }
                .buttonStyle(.link)
                .controlSize(.regular)
                .disabled(!unassigned && (busy || !host.isConnected))
            }

        case .needsYou:
            needsYouAction

        case _ where task.canReviewDelivery:
            HStack {
                Spacer()
                Button("task.action.review_delivery") {
                    if let onSelect { onSelect() }
                    else { window.presentedTaskID = task.id }
                }
                .buttonStyle(.link)
                .controlSize(.regular)
            }

        case .inProgress:
            TaskExecutionButton(task: task)
                .buttonStyle(.link)
                .frame(maxWidth: .infinity, alignment: .trailing)

        case .done:
            if task.substate != .returned {
                HStack(spacing: 6) {
                    Text(TaskStageStyle.integrationLabel(task.integration))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(task.integration == .merged || task.integration == .applied ? VeilTheme.added : VeilTheme.secondaryText)
                    Spacer()
                    if task.integration == .unmerged {
                        if task.isDelegatedSubtask, !task.threadID.isEmpty {
                            Button("task.integration.apply_parent") {
                                Task {
                                    _ = await host.applySubtaskToParent(
                                        childThreadID: task.threadID,
                                        parentThreadID: task.source.threadID,
                                        checkpoint: task.currentDelivery.checkpoint
                                    )
                                }
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        } else if task.workspaceMode == .worktree, task.isGit {
                            Button("task.integration.merge_queue") { showWorktreeManager = true }
                                .buttonStyle(SecondaryCapsuleStyle())
                        } else if task.workspaceMode == .scratch, !task.threadID.isEmpty {
                            Button("thread.action.promote") {
                                Task { _ = await host.promote(thread: task.threadID) }
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }
                }
            }

        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var needsYouAction: some View {
        let store = task.threadID.isEmpty ? nil : host.cachedThreadStore(for: task.threadID)
        let req = AttentionRules.blocker(for: task, among: store?.openRequests ?? [])
        if let req, !AttentionRules.summary(req).isEmpty {
            let summary = HiddenControlVisuals.visualize(AttentionRules.summary(req))
            Text(verbatim: summary)
                .font(req.command.isEmpty ? .system(size: 12) : .system(size: 11.5, design: .monospaced))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(3)
                .help(Text(verbatim: summary))
        }
        if let req, AttentionRules.quickAction(for: req) == .approve {
            let decisions = AttentionRules.decisions(for: req)
            HStack(spacing: 6) {
                Spacer()
                Button("request.decline") {
                    busy = true
                    Task {
                        defer { busy = false }
                        _ = await host.respond(request: req.id, decision: decisions.decline)
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(busy || !host.isConnected)
                Button("request.approve") {
                    busy = true
                    Task {
                        defer { busy = false }
                        _ = await host.respond(request: req.id, decision: decisions.accept)
                    }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(busy || !host.isConnected)
            }
        } else if let thread = host.shell.threads[task.threadID],
                  let parent = BoardColumn.requestAncestor(thread, threads: host.shell.threads) {
            ParentRequestButton(thread: thread, parent: parent)
        } else if !task.threadID.isEmpty {
            HStack {
                Spacer()
                Button("launch.open_thread") { window.go(.thread(task.threadID)) }
                    .buttonStyle(SecondaryCapsuleStyle())
            }
        }
    }

    @ViewBuilder
    private var cardContextMenu: some View {
        Button("task.action.details") {
            if let onSelect { onSelect() }
            else { window.presentedTaskID = task.id }
        }
        if !task.threadID.isEmpty {
            Button("launch.open_thread") { window.go(.thread(task.threadID)) }
        }
        Button("task.action.copy") { copyTaskToDraft() }
        Divider()
        if task.stage == .inProgress {
            if task.substate == .paused {
                Button("task.action.deliver_current") { Task { _ = await host.deliverTask(id: task.id) } }
            }
            TaskExecutionButton(task: task)
            if task.substate == .queued, !task.threadID.isEmpty {
                Button("composer.stop") { Task { await host.interrupt(thread: task.threadID) } }
            }
        }
        if task.stage == .done || task.stage == .cancelled {
            Button("task.action.reopen") { Task { _ = await host.reopenTask(id: task.id) } }
            if !task.archived {
                Button("task.action.archive") { Task { _ = await host.archiveTask(id: task.id) } }
            }
        } else {
            Button("task.action.cancel") { Task { _ = await host.cancelTask(id: task.id) } }
            if !task.threadID.isEmpty {
                Button("task.action.untrack") { Task { _ = await host.untrackTask(id: task.id) } }
            }
        }
    }

    /// MA-67: Copy Task prefills the shared LaunchDraft with the task's requirements, criteria, assignee, and project.
    private func copyTaskToDraft() {
        Task {
            let detail = try? await host.getTask(id: task.id)
            var next = window.launchDraft
            next.text = detail?.requirements ?? task.title
            next.acceptanceCriteria = detail?.acceptanceCriteria ?? ""
            next.projectID = task.projectID
            next.intent = .task
            if task.hasAssignee {
                switch task.assignee.kind {
                case .member:
                    next.assignee = .member(id: task.assignee.memberID)
                case .agent:
                    next.assignee = .agent(task.assignee.selection)
                default:
                    break
                }
            }
            window.launchDraft = next
            window.openLaunchDraft()
        }
    }

    private func timingLabel(now: Date) -> String {
        switch task.stage {
        case .todo:
            return TaskStageStyle.relativeTime(fromMs: task.createdAtMs, now: now)
        case .inProgress:
            return TaskStageStyle.elapsedText(fromMs: task.startedAtMs > 0 ? task.startedAtMs : task.createdAtMs, now: now)
        case .needsYou:
            return TaskStageStyle.relativeTime(fromMs: task.blockedSinceMs > 0 ? task.blockedSinceMs : task.updatedAtMs, now: now)
        case .awaitingReview:
            return TaskStageStyle.relativeTime(fromMs: task.deliveredAtMs > 0 ? task.deliveredAtMs : task.updatedAtMs, now: now)
        case .done, .cancelled:
            return TaskStageStyle.relativeTime(fromMs: task.completedAtMs > 0 ? task.completedAtMs : task.updatedAtMs, now: now)
        default:
            return ""
        }
    }
}
