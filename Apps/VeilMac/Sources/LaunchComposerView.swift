import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Result of submitting `LaunchComposerView`.
enum LaunchOutcome: Equatable {
    case thread(threadID: String, background: Bool, assigneeName: String)
    case task(taskID: String, threadID: String, assigneeName: String, started: Bool)
}

/// Shared creation composer used by the launch page, Board and Members (MAC-15 ~ MAC-20).
struct LaunchComposerView: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let source: VPTaskSource
    var initialProject: String? = nil
    var initialMemberID: String? = nil
    var forceTaskIntent: Bool = false
    /// When true (e.g. Board Todo "+" sheet), primary action saves as Todo and secondary button starts immediately (MA-84).
    var defaultSaveAsTodo: Bool = false
    var onDispatched: ((LaunchOutcome) -> Void)? = nil

    @AppStorage("new.last.project") private var lastProject = ""
    @AppStorage("new.last.instance") private var lastInstance = ""
    @AppStorage("new.last.worktree") private var lastWorktree = false
    @AppStorage("new.last.mode") private var lastMode = VPRuntimeMode.autoAcceptEdits.rawValue
    @AppStorage("new.last.selection") private var lastSelection = ""

    @State private var projectBranches: [String] = []
    @State private var orchestration: VPOrchestratorState?
    @State private var editingPolicy = false
    @State private var loadingWorkMode = false
    @State private var showCriteria = false
    @State private var editorFocused = false
    @FocusState private var criteriaFocused: Bool
    private var isLaunchPage: Bool { !forceTaskIntent }
    @State private var working = false
    @State private var pendingModeChange: ModeChangeConfirmation?
    @State private var threadAttempt = FormAttempt<VPThreadCreateRequest>()
    @State private var taskAttempt = FormAttempt<VPTaskCreateRequest>()
    @State private var confirmation: LaunchOutcome?
    @State private var hasInitializedDefaults = false
    @State private var blockedSendNotice = false

    private static let unresolvedPromptProjectID = "__veil_unresolved_prompt_project__"

    private typealias SelectionIssue = LaunchIssueBanner.Issue

    private var projects: [VPProject] {
        host.shell.projects.values.sorted {
            let lhs = $0.displayName(in: host.shell.projects)
            let rhs = $1.displayName(in: host.shell.projects)
            let cmp = lhs.localizedStandardCompare(rhs)
            return cmp == .orderedSame
                ? $0.rootPath.localizedStandardCompare($1.rootPath) == .orderedAscending
                : cmp == .orderedAscending
        }
    }
    private var providers: [VPProviderInstance] {
        ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady))
    }
    private var membersByID: [String: VPTeamMember] {
        Dictionary(uniqueKeysWithValues: host.team.members.map { ($0.id, $0) })
    }
    private var draft: LaunchDraft { window.launchDraft }
    private var resolved: LaunchPlan.Resolved {
        LaunchPlan.resolve(
            draft: draft,
            projects: host.shell.projects,
            providers: host.shell.providers,
            members: membersByID,
            forceTaskIntent: forceTaskIntent,
            requireRunnable: !defaultSaveAsTodo
        )
    }
    private var project: VPProject? { host.shell.projects[draft.projectID] }
    private var currentSelection: VPModelSelection {
        if let sel = draft.assignee?.selection, !sel.instanceID.isEmpty { return sel }
        if let member = resolved.member { return member.selection }
        if let provider = resolved.provider { return AgentsDirectory.defaultSelection(for: provider) }
        return VPModelSelection()
    }
    private var isTaskIntent: Bool { resolved.effectiveIntent == .task }
    private var readyProviderIDs: [String] { providers.map(\.id) }
    private var hasInvalidProject: Bool {
        host.shell.hasSnapshot && !draft.projectID.isEmpty && host.shell.projects[draft.projectID] == nil
    }
    private var selectionIssues: [SelectionIssue] {
        var issues: [SelectionIssue] = []
        if hasInvalidProject {
            issues.append(.missingProject)
        }
        switch draft.assignee {
        case let .agent(instanceID, _, _):
            if host.shell.hasSnapshot {
                if instanceID.isEmpty || host.shell.providers[instanceID] == nil {
                    issues.append(.missingAgent)
                } else if let inst = host.shell.providers[instanceID], !inst.isReady {
                    issues.append(.agentNotReady(VeilLabels.instance(inst)))
                }
            }
        case let .member(memberID):
            if host.team.hasSnapshot {
                if let member = membersByID[memberID] {
                    if host.shell.hasSnapshot {
                        let candidates = [member.selection.instanceID] + member.fallbacks.map(\.instanceID)
                        let hasRunnable = candidates.contains { host.shell.providers[$0]?.isReady == true }
                        if !hasRunnable {
                            issues.append(.memberAgentNotReady(member.name))
                        }
                    }
                } else {
                    issues.append(.missingMember)
                }
            }
        case nil:
            break
        }
        return issues
    }
    private var displayedSelectionIssues: [SelectionIssue] {
        let primaryReady = orchestration.flatMap { host.shell.providers[$0.effective.primary.instanceID] }?.isReady == true
            && !unsupportedPrimary
        var visible = selectionIssues.filter { issue in
            switch issue {
            case .missingProject, .missingMember:
                return true
            case .missingAgent, .agentNotReady, .memberAgentNotReady:
                if primaryMismatch && primaryReady { return false }
                return !providers.isEmpty || draft.hasContent
            default: return true
            }
        }
        if unsupportedPrimary && !hasInvalidProject { visible.append(.unsupportedPrimary) }
        else if primaryMismatch && !hasInvalidProject { visible.append(.primaryMismatch(canApply: primaryReady)) }
        if routeConflict { visible.append(.routeConflict) }
        else if policyConflict { visible.append(.policyConflict) }
        return visible
    }
    private var routeConflict: Bool { resolved.validationError == .incompatibleRoute }
    private var policyConflict: Bool { resolved.validationError == .invalidPolicy }
    private var allowsRouting: Bool { !isTaskIntent && draft.initialPolicy.isEmpty }
    private var unsupportedPrimary: Bool {
        guard draft.orchestrated, !isTaskIntent, let selection = orchestration?.effective.primary,
              let provider = host.shell.providers[selection.instanceID], provider.isReady else { return false }
        return !provider.supportsOrchestrationPrimary(selection)
    }
    private var primaryMismatch: Bool {
        guard draft.orchestrated, !isTaskIntent, !loadingWorkMode else { return false }
        guard let profile = orchestration?.effective, profile.hasPrimary else { return true }
        return currentSelection != profile.primary
    }

    private func isTargetReady(startNow: Bool) -> Bool {
        guard host.shell.hasSnapshot, !routeConflict, !policyConflict, !primaryMismatch, !unsupportedPrimary,
              !draft.orchestrated || !loadingWorkMode else { return false }
        if !draft.projectID.isEmpty, host.shell.projects[draft.projectID] == nil {
            return false
        }
        switch draft.assignee {
        case let .member(memberID):
            guard host.team.hasSnapshot, let member = membersByID[memberID] else { return false }
            if startNow {
                let candidates = [member.selection.instanceID] + member.fallbacks.map(\.instanceID)
                return candidates.contains { host.shell.providers[$0]?.isReady == true }
            }
            return true
        case let .agent(instanceID, _, _):
            guard !instanceID.isEmpty, let provider = host.shell.providers[instanceID] else { return false }
            return startNow ? provider.isReady : true
        case nil:
            return !startNow
        }
    }
    private var canSubmitPrimary: Bool {
        isTargetReady(startNow: !(defaultSaveAsTodo && isTaskIntent))
    }
    private var canStartNow: Bool {
        guard !working, host.connection == .connected, host.shell.hasSnapshot else { return false }
        if case .member = draft.assignee, !host.team.hasSnapshot { return false }
        let plan = LaunchPlan.resolve(
            draft: draft,
            projects: host.shell.projects,
            providers: host.shell.providers,
            members: membersByID,
            forceTaskIntent: forceTaskIntent,
            requireRunnable: true
        )
        return plan.canSubmit
    }
    private var canEditComposer: Bool {
        guard !working, host.connection == .connected else { return false }
        return canSubmitPrimary || draft.hasContent || !displayedSelectionIssues.isEmpty
    }

    var body: some View {
        @Bindable var window = window
        let textBinding = Binding(
            get: { window.launchDraft.text },
            set: { window.launchDraft.text = $0 }
        )
        let attachmentsBinding = Binding(
            get: { window.launchDraft.attachments },
            set: { window.launchDraft.attachments = $0 }
        )
        let refsBinding = Binding(
            get: { window.launchDraft.threadRefs },
            set: { window.launchDraft.threadRefs = $0 }
        )
        let roleBinding = Binding(
            get: { window.launchDraft.roleID },
            set: { window.launchDraft.roleID = $0 }
        )
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: isLaunchPage ? 0 : 8) {
                ComposerCard(
                    draft: textBinding,
                    attachments: attachmentsBinding,
                    threadRefs: refsBinding,
                    roleID: roleBinding,
                    roles: allowsRouting ? OrchestrationRecommendations.selectable(orchestration) : [],
                    allowsFirstTurnModel: allowsRouting,
                    route: $window.launchDraft.initialRoute,
                    reviewComments: .constant([]),
                    browserPageRefs: .constant([]),
                    browserAnnotations: .constant([]),
                    workspace: project?.rootPath,
                    fileThreadID: nil,
                    projectID: draft.projectID.isEmpty ? nil : draft.projectID,
                    placeholder: placeholder,
                    provider: resolved.provider,
                    mode: resolved.effectiveRuntimeMode,
                    selection: currentSelection,
                    inThread: false,
                    running: false,
                    enabled: canEditComposer,
                    submissionEnabled: canSubmitPrimary,
                    changeMode: { window.launchDraft.runtimeMode = $0 },
                    changeSelection: chooseAgentSelection,
                    send: { submit(background: false, startNow: !defaultSaveAsTodo) },
                    sendBackground: (isTaskIntent || !canSubmitPrimary) ? nil : { submit(background: true, startNow: true) },
                    stop: {},
                    selectedMember: resolved.member,
                    assignMember: assignMember,
                    sendLabel: isTaskIntent ? String(localized: defaultSaveAsTodo ? "launch.save_todo" : "launch.dispatch") : nil,
                    embeddedFocus: isLaunchPage ? $editorFocused : nil
                ) {
                    if defaultSaveAsTodo && isTaskIntent {
                        Button("launch.start_now") {
                            submit(background: false, startNow: true)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(!canStartNow)
                    }
                }

                if isTaskIntent && (showCriteria || !draft.acceptanceCriteria.isEmpty) {
                    ComposerCriteriaField(text: $window.launchDraft.acceptanceCriteria, expanded: $showCriteria,
                                          focus: $criteriaFocused, embedded: isLaunchPage)
                }

                if isLaunchPage { Divider().padding(.horizontal, 2) }
                parameterRow
                    .padding(.vertical, isLaunchPage ? 9 : 0)
                    .padding(.horizontal, isLaunchPage ? 6 : 0)
            }
            .background {
                if isLaunchPage { LaunchComposerSurface(focused: editorFocused || criteriaFocused) }
            }

            if isLaunchPage {
                taskTracking
            }

            if let member = resolved.member {
                memberRuntimeHint(member)
            }

            if let confirmation {
                LaunchConfirmationBar(outcome: confirmation) { self.confirmation = nil }
            }

            ForEach(displayedSelectionIssues, id: \.self) { issue in
                LaunchIssueBanner(issue: issue, emphasized: blockedSendNotice, hasProviders: !providers.isEmpty,
                                  canSaveAsTodo: defaultSaveAsTodo && isTaskIntent,
                                  useDefault: applyDefaultAgentIfAvailable, select: changeWorkMode)
            }

            if providers.isEmpty, host.shell.hasSnapshot {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(VeilTheme.warning)
                    Text("new.no_agent").font(.system(size: 12.5)).foregroundStyle(VeilTheme.secondaryText)
                    Button("banner.open_agents") { window.go(.agents) }.buttonStyle(SecondaryCapsuleStyle())
                }
                .padding(.horizontal, 6)
            }
        }
        .sheet(isPresented: $editingPolicy) {
            ThreadPolicyEditor(initial: draft.initialPolicy, creating: true) { policy, _ in
                window.launchDraft.initialPolicy = policy
            }
        }
        .confirmModeChange($pendingModeChange)
        .task(id: "\(draft.projectID)|\(host.shell.hasSnapshot)|\(project != nil)|\(host.isConnected)|\(host.orchestrationRevision)") {
            orchestration = nil
            loadingWorkMode = false
            guard host.isConnected, host.shell.hasSnapshot, draft.projectID.isEmpty || project != nil else { return }
            loadingWorkMode = true
            let config = await host.orchestration(project: draft.projectID)
            guard !Task.isCancelled else { return }
            loadingWorkMode = false
            orchestration = config
            applyDefaultWorkMode()
        }
        .task(id: "\(draft.projectID)|\(resolved.workspaceMode == .worktree)|\(project?.isGitRepo == true)|\(host.connection == .connected)") {
            guard !draft.projectID.isEmpty, resolved.workspaceMode == .worktree, project?.isGitRepo == true, host.connection == .connected else {
                projectBranches = []
                return
            }
            projectBranches = []
            if let response: VPGitBranchesResponse = try? await host.request(.gitBranches, VPGitBranchesRequest.with {
                $0.projectID = draft.projectID
            }), !Task.isCancelled {
                projectBranches = response.branches
                if !draft.baseBranch.isEmpty, !response.branches.contains(draft.baseBranch) {
                    window.launchDraft.baseBranch = ""
                }
            }
        }
        .onAppear {
            reconcileDraftWithSnapshot()
            applyPendingPromptLink()
        }
        .onChange(of: host.shell.hasSnapshot) { _, hasSnapshot in
            guard hasSnapshot else { return }
            reconcileDraftWithSnapshot()
            applyPendingPromptLink()
        }
        .onChange(of: host.team.hasSnapshot) { _, hasSnapshot in
            guard hasSnapshot else { return }
            reconcileDraftWithSnapshot()
        }
        .onChange(of: host.shell.providers.keys.sorted()) {
            reconcileDraftWithSnapshot()
        }
        .onChange(of: readyProviderIDs) {
            reconcileDraftWithSnapshot()
            applyDefaultWorkMode()
        }
        .onChange(of: isTaskIntent) { applyDefaultWorkMode() }
        .onChange(of: draft.assignee == nil) { _, needsAgent in
            if needsAgent { applyDefaultAgentIfAvailable() }
        }
        .onChange(of: host.shell.projects.keys.sorted()) {
            reconcileDraftWithSnapshot()
        }
        .onChange(of: host.team.members.map(\.id)) {
            reconcileDraftWithSnapshot()
        }
        .onChange(of: selectionIssues) {
            blockedSendNotice = false
        }
        .onChange(of: window.pendingPromptLink) {
            applyPendingPromptLink()
        }
    }

    // MARK: Parameter Row

    private var parameterRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                projectControl.fixedSize()
                if project?.isGitRepo == true {
                    Divider().frame(height: 14)
                    // Leave room for a branch even while using the main checkout.
                    HStack(spacing: 6) { workspaceControls }
                        .frame(minWidth: 270, alignment: .leading)
                }
                Spacer(minLength: 0)
                launchOptions
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    projectControl
                    Spacer(minLength: 0)
                    launchOptions
                }
                if project?.isGitRepo == true {
                    HStack(spacing: 6) { workspaceControls }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
    }

    @ViewBuilder
    private var projectControl: some View {
        if isLaunchPage && host.shell.projects.isEmpty && !hasInvalidProject {
            LaunchAddProjectButton()
        } else {
            projectMenu.frame(maxWidth: 180, alignment: .leading)
        }
    }

    private var showsOrchestration: Bool { resolved.member == nil && host.isConnected }

    private var showsAddCriteriaButton: Bool {
        isTaskIntent && !showCriteria && draft.acceptanceCriteria.isEmpty
    }

    @ViewBuilder
    private var workspaceControls: some View {
        workspacePicker
        if resolved.workspaceMode == .worktree {
            baseBranchMenu
                .frame(maxWidth: 150, alignment: .leading)
                .disabled(working)
        }
    }

    @ViewBuilder
    private var launchOptions: some View {
        if showsAddCriteriaButton {
            Button { showCriteria = true } label: {
                Label("launch.criteria.add", systemImage: "plus")
                    .font(.system(size: 12.5))
                    .foregroundStyle(isLaunchPage ? VeilTheme.link : VeilTheme.secondaryText)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .fixedSize()
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())
        }
        if showsOrchestration, !isTaskIntent, draft.orchestrated {
            let configured = !draft.initialPolicy.isEmpty
            Button { editingPolicy = true } label: {
                Label("run.policy", systemImage: configured ? "checkmark.circle.fill" : "checklist")
                    .font(.system(size: 12.5, weight: configured ? .medium : .regular))
                    .foregroundStyle(configured ? VeilTheme.link : VeilTheme.composerSecondaryText)
                    .padding(.horizontal, 7)
                    .frame(height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())
            .fixedSize()
            .disabled(working || draft.hasFirstTurnRoute)
            .help(Text(draft.hasFirstTurnRoute ? "run.policyConflict" : "run.firstTurn"))
            .accessibilityIdentifier("launch.policy")
        }
        if showsOrchestration { workModePicker }
    }

    private var taskTracking: some View {
        let locked = resolved.intentLockedToTask
        let groupReview = locked && host.team.chat(id: source.chatID)?.kind == .group
        let hint: LocalizedStringKey = groupReview ? "launch.member.group_review" : (locked ? "launch.member.intent_help" : "launch.intent.help")
        let tracking = Binding(
            get: { isTaskIntent },
            set: { enabled in
                guard !locked else { return }
                window.launchDraft.prepareForLaunch(enabled ? .task : .thread)
            }
        )
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Toggle("thread.action.convert_to_task", isOn: tracking)
                .toggleStyle(.checkbox)
                .fixedSize()
                .disabled(locked || working)
                .accessibilityHint(Text(hint))
                .accessibilityIdentifier("launch.intent")
            Text(hint)
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.composerSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 8)
        .padding(.top, 3)
    }

    private var projectMenu: some View {
        let projectBinding = Binding<String>(
            get: { window.launchDraft.projectID },
            set: { next in
                window.launchDraft.selectProject(next)
                if !next.isEmpty { lastProject = next }
            }
        )
        let projectIcon = hasInvalidProject ? "exclamationmark.triangle" : (draft.projectID.isEmpty ? "tray" : "folder")
        let projectLabel: String
        if let project {
            projectLabel = project.displayName(in: host.shell.projects)
        } else if hasInvalidProject {
            projectLabel = String(localized: "launch.project.unavailable", defaultValue: "Unavailable Project")
        } else {
            projectLabel = String(localized: "new.project.scratch")
        }
        let projectAccessibility = project.map {
            $0.rootPath.isEmpty ? projectLabel : "\(projectLabel), \($0.rootPath)"
        } ?? projectLabel
        return Menu {
            Picker(selection: projectBinding) {
                Text("new.project.scratch").tag("")
                ForEach(projects, id: \.id) { item in
                    let itemLabel = item.displayName(in: host.shell.projects)
                    Text(verbatim: itemLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(Text(verbatim: item.rootPath.isEmpty ? itemLabel : "\(itemLabel), \(item.rootPath)"))
                        .tag(item.id)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
            Divider()
            Button("sidebar.add_project") {
                Task { if let id = await ProjectPicker.choose(host: host) { projectBinding.wrappedValue = id } }
            }
        } label: {
            Chip(icon: projectIcon, text: projectLabel)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .help(project.map { Text(verbatim: $0.rootPath.isEmpty ? projectLabel : $0.rootPath) } ?? Text("new.project"))
        .accessibilityLabel(Text(verbatim: projectAccessibility))
    }

    private var workModePicker: some View {
        WorkModePicker(mode: draft.orchestrated ? .orchestrated : .direct,
                       selection: currentSelection, config: orchestration,
                       select: changeWorkMode)
            .disabled(working)
    }

    private var workspacePicker: some View {
        let inWorktree = resolved.workspaceMode == .worktree
        let title: LocalizedStringKey = inWorktree ? "launch.workspace.worktree" : "launch.workspace.main"
        let hint: LocalizedStringKey = inWorktree ? "launch.workspace.to_main" : "launch.workspace.to_worktree"
        return Button {
            window.launchDraft.explicitWorkspaceMode = inWorktree ? .main : .worktree
            lastWorktree = !inWorktree
        } label: {
            HStack(spacing: 5) {
                Image(systemName: inWorktree ? "arrow.triangle.branch" : "laptopcomputer")
                    .font(.system(size: 11))
                Text(title).font(.system(size: 12.5))
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .fixedSize()
        .disabled(working)
        .help(Text(hint))
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text(hint))
        .accessibilityIdentifier("launch.workspace")
    }

    private var baseBranchMenu: some View {
        let branchBinding = Binding<String>(
            get: { window.launchDraft.baseBranch },
            set: { window.launchDraft.baseBranch = $0 }
        )
        let label = draft.baseBranch.isEmpty ? "HEAD" : draft.baseBranch
        return Menu {
            Picker(selection: branchBinding) {
                Text("new.base_branch.head").tag("")
                ForEach(projectBranches, id: \.self) { branch in
                    Text(verbatim: branch).tag(branch)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: label).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.horizontal, 6)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityHint(Text("new.base_branch.help"))
        .help(draft.baseBranch.isEmpty ? Text("new.base_branch.help") : Text(verbatim: label))
    }

    private func memberRuntimeHint(_ member: VPTeamMember) -> some View {
        let inst = resolved.provider
        let agentName = inst.map(VeilLabels.instance) ?? member.selection.instanceID
        let modelName = ([member.selection] + member.fallbacks).first { $0.instanceID == inst?.id }?.model
        let ceiling = VeilLabels.mode(resolved.effectiveRuntimeMode)
        let parts = [agentName, modelName, ceiling].compactMap { $0 }.filter { !$0.isEmpty }
        return HStack(spacing: 6) {
            Image(systemName: "person.crop.circle.badge.checkmark")
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.secondaryText)
            Text(verbatim: parts.joined(separator: " · "))
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Text(verbatim: "·")
                .foregroundStyle(VeilTheme.tertiaryText)
            if isLaunchPage {
                if inst?.isSynthetic == true {
                    Text("guide.replay")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                } else {
                    Button("team.action.open_chat") {
                        Task { await window.openChat(with: member, host: host) }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                    .disabled(!host.isConnected)
                }
            } else {
                Text("launch.member.chat_hint")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
    }

    private var placeholder: String {
        if let member = resolved.member {
            return String(localized: "launch.placeholder.member \(member.name)")
        }
        if isLaunchPage {
            if !isTaskIntent { return String(localized: "home.placeholder.thread") }
            return host.team.members.isEmpty ? String(localized: "home.placeholder.result")
                : String(localized: "home.placeholder.task")
        }
        if !host.team.members.isEmpty {
            return String(localized: "launch.placeholder.at_member")
        }
        return resolved.provider.map { String(localized: "composer.placeholder.agent \(VeilLabels.instance($0))") }
            ?? String(localized: "composer.placeholder")
    }

    // MARK: Actions

    private func assignMember(_ member: VPTeamMember) {
        window.launchDraft.assignMember(member.id)
    }

    private func chooseAgentSelection(_ next: VPModelSelection) {
        chooseAgentSelection(next, asPrimary: false)
    }

    private func chooseAgentSelection(_ next: VPModelSelection, asPrimary: Bool) {
        guard let target = host.shell.providers[next.instanceID], target.isReady else { return }
        let proposed = AgentsDirectory.supportedRuntimeMode(draft.runtimeMode, for: target)
        let apply = {
            window.launchDraft.assignee = .agent(next)
            window.launchDraft.explicitWorkMode = true
            window.launchDraft.runtimeMode = proposed
            if asPrimary {
                window.launchDraft.orchestrated = true
                return
            }
            lastInstance = next.instanceID
            if let encoded = try? next.jsonString() { lastSelection = encoded }
        }
        if proposed != draft.runtimeMode {
            pendingModeChange = ModeChangeConfirmation(from: draft.runtimeMode, to: proposed, target: target, selection: next, apply: apply)
        } else {
            apply()
        }
    }

    private func changeWorkMode(_ mode: VPWorkMode) {
        if mode == .orchestrated {
            guard let profile = orchestration?.effective, profile.hasPrimary else { return }
            chooseAgentSelection(profile.primary, asPrimary: true)
            return
        }
        window.launchDraft.orchestrated = false
        window.launchDraft.explicitWorkMode = true
    }

    private func applyDefaultWorkMode() {
        guard !forceTaskIntent, let orchestration else { return }
        window.launchDraft.applyDefaultWorkMode(orchestration, providers: host.shell.providers)
    }

    private func applyDefaultAgentIfAvailable() {
        guard !providers.isEmpty else { return }
        let savedSel = try? VPModelSelection(jsonString: lastSelection)
        let savedMode = VPRuntimeMode(rawValue: lastMode) ?? .autoAcceptEdits
        let currentProject = host.shell.projects[window.launchDraft.projectID]
        let defaults = NewThreadDefaultsResolver.resolve(
            project: currentProject,
            providers: providers,
            lastInstanceID: lastInstance,
            lastSelection: savedSel,
            lastWorktree: lastWorktree,
            lastMode: savedMode
        )
        if !defaults.instanceID.isEmpty {
            let nextAssignee = LaunchAssignee.agent(defaults.selection)
            if window.launchDraft.assignee != nextAssignee {
                window.launchDraft.assignee = nextAssignee
            }
            if window.launchDraft.runtimeMode != defaults.runtimeMode {
                window.launchDraft.runtimeMode = defaults.runtimeMode
            }
        }
    }

    private func reconcileDraftWithSnapshot() {
        if let initialMemberID, !initialMemberID.isEmpty, membersByID[initialMemberID] != nil {
            if window.launchDraft.assignee != .member(id: initialMemberID) {
                window.launchDraft.assignee = .member(id: initialMemberID)
                window.launchDraft.intent = .task
            }
        }

        if host.shell.hasSnapshot {
            let currentProjectID = window.launchDraft.projectID
            let projectMissing = !currentProjectID.isEmpty && host.shell.projects[currentProjectID] == nil
            let preserveProject = currentProjectID == Self.unresolvedPromptProjectID || draft.hasContent
            if !preserveProject, let initialProject, !initialProject.isEmpty, host.shell.projects[initialProject] != nil, !hasInitializedDefaults {
                if currentProjectID != initialProject {
                    window.launchDraft.projectID = initialProject
                    window.launchDraft.baseBranch = ""
                    window.launchDraft.explicitWorkspaceMode = nil
                }
            } else if projectMissing {
                if !draft.hasContent, currentProjectID != Self.unresolvedPromptProjectID {
                    let fallback: String
                    if let initialProject, !initialProject.isEmpty, host.shell.projects[initialProject] != nil {
                        fallback = initialProject
                    } else if !lastProject.isEmpty, host.shell.projects[lastProject] != nil {
                        fallback = lastProject
                    } else {
                        fallback = projects.first?.id ?? ""
                    }
                    window.launchDraft.projectID = fallback
                    window.launchDraft.baseBranch = ""
                    window.launchDraft.explicitWorkspaceMode = nil
                }
            } else if currentProjectID.isEmpty, !hasInitializedDefaults, !draft.hasContent,
                      !(source.kind == .home && draft.assignee?.isMember == true) {
                // A guided blank task can explicitly target Scratch even with saved projects.
                if !lastProject.isEmpty, host.shell.projects[lastProject] != nil {
                    window.launchDraft.projectID = lastProject
                } else if let first = projects.first?.id {
                    window.launchDraft.projectID = first
                }
            }
        }

        switch window.launchDraft.assignee {
        case nil:
            if host.shell.hasSnapshot {
                applyDefaultAgentIfAvailable()
            }
        case let .agent(instanceID, _, _):
            if host.shell.hasSnapshot {
                let provider = instanceID.isEmpty ? nil : host.shell.providers[instanceID]
                let invalid = provider == nil || provider?.isReady != true
                if invalid, !draft.hasContent {
                    if !providers.isEmpty {
                        if provider == nil { window.launchDraft.orchestrated = false }
                        applyDefaultAgentIfAvailable()
                    } else if provider == nil {
                        window.launchDraft.assignee = nil
                        window.launchDraft.orchestrated = false
                    }
                }
            }
        case let .member(memberID):
            if host.team.hasSnapshot, membersByID[memberID] == nil, initialMemberID != memberID {
                if !draft.hasContent, host.shell.hasSnapshot {
                    if !providers.isEmpty {
                        applyDefaultAgentIfAvailable()
                    } else {
                        window.launchDraft.assignee = nil
                    }
                }
            }
        }

        if host.shell.hasSnapshot && (!providers.isEmpty || !host.team.members.isEmpty) {
            hasInitializedDefaults = true
        }
    }

    private func applyPendingPromptLink() {
        guard host.shell.hasSnapshot, pendingModeChange == nil,
              case let .newThread(projectQuery, prompt, driver, model, requestedMode, requestedWorktree) = window.pendingPromptLink else {
            return
        }
        window.pendingPromptLink = nil
        if let query = projectQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            let nextProjectID = VPProject.resolvePromptProject(query, in: host.shell.projects)?.id
                ?? Self.unresolvedPromptProjectID
            if window.launchDraft.projectID != nextProjectID {
                window.launchDraft.projectID = nextProjectID
                window.launchDraft.baseBranch = ""
                window.launchDraft.explicitWorkspaceMode = nil
            }
        }
        if let driver, let match = providers.first(where: {
            $0.driver.caseInsensitiveCompare(driver) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(driver) == .orderedSame
                || $0.id == driver
        }) {
            var sel = AgentsDirectory.defaultSelection(for: match)
            if let model, let found = match.models.first(where: {
                $0.id.caseInsensitiveCompare(model) == .orderedSame || $0.displayName.caseInsensitiveCompare(model) == .orderedSame
            }) {
                sel.model = found.id
            }
            window.launchDraft.assignee = .agent(sel)
            window.launchDraft.explicitWorkMode = true
            window.launchDraft.orchestrated = false
        }
        if let requestedMode { window.launchDraft.runtimeMode = requestedMode }
        if let requestedWorktree { window.launchDraft.explicitWorkspaceMode = requestedWorktree ? .worktree : .main }
        if let prompt, !prompt.isEmpty { window.launchDraft.text = prompt }
    }

    private func submit(background: Bool, startNow: Bool) {
        guard !working else { return }
        guard isTargetReady(startNow: startNow) else {
            blockedSendNotice = true
            return
        }
        let built = LaunchPlan.build(
            draft: draft,
            source: source,
            projects: host.shell.projects,
            providers: host.shell.providers,
            members: membersByID,
            forceTaskIntent: forceTaskIntent,
            startNow: startNow
        )
        guard case let .success(output) = built else {
            if case let .failure(error) = built, error != .emptyPrompt, error != .attachmentsPending {
                blockedSendNotice = true
            }
            return
        }
        blockedSendNotice = false

        working = true
        Task {
            defer { working = false }
            switch output {
            case var .thread(req):
                // Reuse the same command and message identity after a lost response.
                let cmdID = threadAttempt.command(for: req)
                req.initialMessage.clientMessageID = cmdID
                guard let id = await host.createThread(req, commandID: cmdID) else { return }
                threadAttempt.clear()
                if !draft.projectID.isEmpty { lastProject = draft.projectID }
                if let sel = draft.assignee?.selection {
                    lastInstance = sel.instanceID
                    if let encoded = try? sel.jsonString() { lastSelection = encoded }
                }
                lastMode = resolved.effectiveRuntimeMode.rawValue
                window.launchDraft.clearBodyAfterSend()
                let outcome = LaunchOutcome.thread(threadID: id, background: background,
                                                   assigneeName: resolved.provider.map(VeilLabels.instance) ?? "")
                onDispatched?(outcome)
                if background {
                    confirmation = outcome
                } else {
                    if req.workMode == .orchestrated, req.roleID.isEmpty, !req.hasInitialRoute {
                        window.setRightPane(.orchestration, for: id)
                    }
                    window.go(.thread(id))
                }

            case let .task(req):
                let cmdID = taskAttempt.command(for: req)
                guard let detail = await host.createTask(req, commandID: cmdID) else { return }
                taskAttempt.clear()
                if !draft.projectID.isEmpty { lastProject = draft.projectID }
                lastMode = resolved.effectiveRuntimeMode.rawValue
                let name = resolved.member?.name ?? resolved.provider.map(VeilLabels.instance) ?? ""
                window.launchDraft.clearBodyAfterSend()
                showCriteria = false
                let outcome = LaunchOutcome.task(taskID: detail.summary.id, threadID: detail.summary.threadID,
                                                 assigneeName: name, started: startNow)
                confirmation = outcome
                onDispatched?(outcome)
            }
        }
    }
}

struct LaunchConfirmationBar: View {
    @Environment(WindowModel.self) private var window
    let outcome: LaunchOutcome
    let dismiss: () -> Void

    var body: some View {
        switch outcome {
        case let .thread(threadID, _, name):
            banner(taskID: nil, threadID: threadID, assigneeName: name, started: true)
        case let .task(taskID, threadID, name, started):
            banner(taskID: taskID, threadID: threadID, assigneeName: name, started: started)
        }
    }

    private func banner(taskID: String?, threadID: String, assigneeName: String, started: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(VeilTheme.added)
            if started {
                Text("launch.dispatched \(assigneeName)")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
            } else {
                Text("launch.saved_todo")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
            }
            Spacer(minLength: 4)
            if !threadID.isEmpty {
                Button("launch.open_thread") {
                    dismiss()
                    window.go(.thread(threadID))
                }
                .buttonStyle(SecondaryCapsuleStyle())
            } else if let taskID {
                Button("task.action.details") {
                    dismiss()
                    window.presentedTaskID = taskID
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("action.close"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }
}
