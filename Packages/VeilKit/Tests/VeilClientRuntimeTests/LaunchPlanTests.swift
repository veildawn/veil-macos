import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct LaunchPlanTests {
    @Test func onlyEmptyConversationsInheritACompatibleOrchestrationPreset() throws {
        var provider = makeProvider()
        provider.capabilities.mcp = .http
        let available = [provider.id: provider]
        var preset = VPOrchestratorState.with {
            $0.settings.defaultMode = .orchestrated
            $0.effective.primary = .with { $0.instanceID = provider.id; $0.model = "gpt-5" }
        }
        var blank = LaunchDraft(assignee: .agent(instanceID: "old"), runtimeMode: .supervised)
        blank.applyDefaultWorkMode(preset, providers: available)
        #expect(blank.orchestrated && blank.assignee?.selection == preset.effective.primary)
        #expect(blank.runtimeMode == .supervised && !blank.explicitWorkMode)
        var direct = LaunchDraft(assignee: .agent(instanceID: "old"))
        direct.explicitWorkMode = true
        let saved = try JSONEncoder().encode(direct.snapshot)
        var restored = LaunchDraft(snapshot: try JSONDecoder().decode(LaunchDraftSnapshot.self, from: saved))
        restored.applyDefaultWorkMode(preset, providers: available)
        #expect(restored == direct)
        var routed = LaunchDraft()
        routed.initialRoute = preset.effective.primary
        for original in [LaunchDraft(text: "keep this prompt"), LaunchDraft(intent: .task),
                         LaunchDraft(assignee: .member(id: "member")), LaunchDraft(roleID: "review"), routed] {
            var draft = original
            draft.applyDefaultWorkMode(preset, providers: available)
            #expect(draft == original)
        }
        preset.settings.defaultMode = .direct
        blank.applyDefaultWorkMode(preset, providers: available)
        #expect(!blank.orchestrated && blank.runtimeMode == .supervised)
    }

    @Test func defaultOrchestrationNeverRaisesPermissionsOrSelectsAnUnavailablePrimary() {
        var provider = makeProvider()
        let preset = VPOrchestratorState.with {
            $0.settings.defaultMode = .orchestrated
            $0.effective.primary.instanceID = provider.id
        }
        let original = LaunchDraft(assignee: .agent(instanceID: "kept"), runtimeMode: .supervised)
        var draft = original
        draft.applyDefaultWorkMode(preset, providers: [:])
        #expect(draft == original)
        draft.applyDefaultWorkMode(preset, providers: [provider.id: provider])
        #expect(draft == original)
        provider.capabilities.mcp = .stdio
        provider.capabilities.permissionModes = [.fullAccess]
        draft.applyDefaultWorkMode(preset, providers: [provider.id: provider])
        #expect(draft == original)
        provider.state = .notLoggedIn
        provider.capabilities.permissionModes = [.supervised]
        draft.applyDefaultWorkMode(preset, providers: [provider.id: provider])
        #expect(draft == original)
    }

    @Test func theSelectedPrimaryMustBeAbleToCallOrchestrationTools() {
        var provider = makeProvider()
        var selection = VPModelSelection.with { $0.instanceID = provider.id }
        #expect(!provider.supportsOrchestrationPrimary(selection))
        provider.capabilities.mcp = .stdio
        provider.models = [
            .with { $0.id = "basic"; $0.isDefault = true; $0.excludesExternalMcp = true },
            .with { $0.id = "tools" }
        ]
        #expect(!provider.supportsOrchestrationPrimary(selection))
        var state = VPOrchestratorState.with {
            $0.settings.defaultMode = .orchestrated
            $0.effective.primary = selection
        }
        var blank = LaunchDraft()
        blank.applyDefaultWorkMode(state, providers: [provider.id: provider])
        #expect(!blank.orchestrated && blank.assignee == nil)
        selection.model = "tools"
        #expect(provider.supportsOrchestrationPrimary(selection))
        state.effective.primary = selection
        blank.applyDefaultWorkMode(state, providers: [provider.id: provider])
        #expect(blank.orchestrated && blank.assignee?.selection == selection)
        selection.instanceID = "wrong"
        #expect(!provider.supportsOrchestrationPrimary(selection))
    }

    @Test func orchestrationPolicyIsDraftScopedAndSurvivesRestoration() throws {
        let provider = makeProvider()
        var draft = LaunchDraft(text: "Check retries", assignee: .agent(instanceID: provider.id), orchestrated: true)
        draft.initialPolicy.requiredCheck = "  swift test  "
        draft.initialPolicy.constraints = "No dependencies"
        draft.initialPolicy.parallelism = 2
        draft.initialPolicy.continuations = 1
        let encoded = try JSONEncoder().encode(draft.snapshot)
        let restored = LaunchDraft(snapshot: try JSONDecoder().decode(LaunchDraftSnapshot.self, from: encoded))
        #expect(restored == draft)
        let request = try LaunchPlan.build(draft: restored, source: .with { $0.kind = .home }, projects: [:],
                                           providers: [provider.id: provider], members: [:]).get()
        guard case let .thread(value) = request else { Issue.record("Expected thread"); return }
        #expect(value.hasInitialPolicy)
        #expect(value.initialPolicy.requiredCheck == "swift test")
        #expect(value.initialPolicy.parallelism == 2 && value.initialPolicy.continuations == 1)
        #expect(value.initialPolicy.constraints == "No dependencies")
        draft.clearBodyAfterSend()
        #expect(draft.orchestrated && !draft.hasContent)
        #expect(draft.initialPolicy.isEmpty && draft.snapshot.initialPolicy == nil)
    }

    @Test func firstTurnRoutesAreSentOnceAndRulesAreNeverSilentlyIgnored() throws {
        let provider = makeProvider()
        var draft = LaunchDraft(text: "Inspect", assignee: .agent(instanceID: provider.id), orchestrated: true, roleID: "review")
        func build(_ input: LaunchDraft) -> Result<LaunchPlan.Output, LaunchPlan.ValidationError> {
            LaunchPlan.build(draft: input, source: .with { $0.kind = .home }, projects: [:], providers: [provider.id: provider], members: [:])
        }
        guard case let .success(.thread(role)) = build(draft) else { Issue.record("Expected routed thread"); return }
        #expect(role.roleID == "review" && !role.hasInitialPolicy)
        draft.initialPolicy.requiredCheck = "make test"
        #expect(build(draft) == .failure(.invalidPolicy))
        draft.roleID = ""
        draft.orchestrated = false
        #expect(build(draft) == .failure(.invalidPolicy))
        draft.initialPolicy = .init()
        draft.initialRoute = .with { $0.instanceID = provider.id; $0.model = "alternate" }
        #expect(LaunchDraft(snapshot: draft.snapshot) == draft)
        guard case let .success(.thread(request)) = build(draft) else { Issue.record("Expected routed thread"); return }
        #expect(request.initialRoute == draft.initialRoute && request.roleID.isEmpty)
        draft.intent = .task
        #expect(build(draft) == .failure(.incompatibleRoute))
        draft.clearBodyAfterSend()
        #expect(!draft.hasFirstTurnRoute)
    }

    @Test func policyValidatesUTF8LengthAndSingleLineChecks() {
        var draft = ThreadPolicyDraft()
        draft.constraints = String(repeating: "界", count: 1365) + "x"
        #expect(draft.isValid)
        draft.constraints += "z"
        #expect(!draft.isValid)
        draft.constraints = ""
        draft.requiredCheck = "swift test\u{2028}echo unexpected"
        #expect(!draft.isValid)
        draft.requiredCheck = "make test"
        draft.continuations = 17
        #expect(!draft.isValid)
        draft.continuations = 16
        draft.parallelism = 17
        #expect(!draft.isValid)
        draft.parallelism = 0
        #expect(draft.isValid)
    }

    private func makeProject(id: String = "prj_1", git: Bool = true) -> VPProject {
        VPProject.with {
            $0.id = id
            $0.name = "demo"
            $0.rootPath = "/tmp/demo"
            $0.isGitRepo = git
        }
    }

    private func makeProvider(id: String = "pin_1", ready: Bool = true) -> VPProviderInstance {
        VPProviderInstance.with {
            $0.id = id
            $0.driver = "codex"
            $0.displayName = "Codex"
            $0.state = ready ? .ready : .notLoggedIn
            $0.capabilities = .with {
                $0.permissionModes = [.supervised, .autoAcceptEdits, .fullAccess]
            }
            $0.models = [.with { $0.id = "gpt-5"; $0.isDefault = true }]
        }
    }

    private func makeMember(id: String = "mem_1", name: String = "Alex", instanceID: String = "pin_1",
                            fallbackID: String? = nil, ceiling: VPRuntimeMode = .supervised) -> VPTeamMember {
        VPTeamMember.with {
            $0.id = id
            $0.name = name
            $0.selection = .with { $0.instanceID = instanceID; $0.model = "gpt-5" }
            if let fallbackID {
                $0.fallbacks = [.with { $0.instanceID = fallbackID }]
            }
            $0.ceiling = ceiling
        }
    }

    @Test func memberAssigneeLocksIntentToTaskAndDefaultsGitToWorktree() {
        let project = makeProject(git: true)
        let provider = makeProvider()
        let member = makeMember(ceiling: .supervised)
        let draft = LaunchDraft(
            text: "Fix login race",
            acceptanceCriteria: "Tests pass",
            projectID: project.id,
            assignee: .member(id: member.id),
            intent: .thread, // Even if draft says thread, member locks it to task!
            runtimeMode: .fullAccess
        )
        let resolved = LaunchPlan.resolve(
            draft: draft,
            projects: [project.id: project],
            providers: [provider.id: provider],
            members: [member.id: member]
        )
        #expect(resolved.effectiveIntent == .task)
        #expect(resolved.intentLockedToTask)
        #expect(resolved.workspaceMode == .worktree)
        #expect(resolved.effectiveRuntimeMode == .supervised) // Clamped to member ceiling!
        #expect(resolved.canSubmit)

        let built = LaunchPlan.build(
            draft: draft,
            source: .with { $0.kind = .home },
            projects: [project.id: project],
            providers: [provider.id: provider],
            members: [member.id: member]
        )
        guard case let .success(.task(req)) = built else { Issue.record("expected task request"); return }
        #expect(req.assigneeMemberID == member.id)
        #expect(req.launch.workspaceMode == .worktree)
        #expect(req.launch.runtimeMode == .supervised)
        #expect(req.acceptanceCriteria == "Tests pass")
        #expect(req.startNow)
    }

    @Test func agentAssigneeDefaultsToThreadAndCanSwitchToTask() {
        let project = makeProject(git: true)
        let provider = makeProvider()
        let baseDraft = LaunchDraft(
            text: "Investigate crash",
            projectID: project.id,
            assignee: .agent(instanceID: provider.id, model: "gpt-5"),
            intent: .thread
        )
        // Thread intent -> Git defaults to main.
        let rThread = LaunchPlan.resolve(
            draft: baseDraft,
            projects: [project.id: project],
            providers: [provider.id: provider],
            members: [:]
        )
        #expect(rThread.effectiveIntent == .thread)
        #expect(!rThread.intentLockedToTask)
        #expect(rThread.workspaceMode == .main)

        // Task intent -> Git defaults to worktree, overridable to main.
        var taskDraft = baseDraft
        taskDraft.intent = .task
        let rTask = LaunchPlan.resolve(
            draft: taskDraft,
            projects: [project.id: project],
            providers: [provider.id: provider],
            members: [:]
        )
        #expect(rTask.effectiveIntent == .task)
        #expect(rTask.workspaceMode == .worktree)

        taskDraft.explicitWorkspaceMode = .main
        let rTaskMain = LaunchPlan.resolve(
            draft: taskDraft,
            projects: [project.id: project],
            providers: [provider.id: provider],
            members: [:]
        )
        #expect(rTaskMain.workspaceMode == .main)
    }

    @Test func homeResumesTheCurrentDraftWithoutChangingItsSettings() {
        var draft = LaunchDraft(
            text: "Verify search", acceptanceCriteria: "No duplicates",
            projectID: "prj_1", assignee: .member(id: "mem_1"), intent: .task,
            explicitWorkspaceMode: .main, baseBranch: "release",
            attachments: [DraftAttachment(name: "example.png", isImage: true)]
        )
        let before = draft
        draft.prepareForLaunch(.task)
        #expect(draft == before)
        #expect(draft.effectiveIntent == .task)

        draft.clearBodyAfterSend()
        draft.prepareForLaunch(.thread)
        #expect(draft.effectiveIntent == .thread)
        #expect(draft.assignee == nil)
        #expect(draft.projectID == before.projectID)
        #expect(draft.explicitWorkspaceMode == nil && draft.baseBranch.isEmpty)
    }

    @Test func switchingWorkspaceOnlySendsTheSelectedBaseForWorktrees() throws {
        let project = makeProject()
        let provider = makeProvider()
        var draft = LaunchDraft(text: "Review changes", projectID: project.id,
                                assignee: .agent(instanceID: provider.id), baseBranch: "release")
        for mode in [VPWorkspaceMode.worktree, .main, .worktree] {
            draft.explicitWorkspaceMode = mode
            let output = try LaunchPlan.build(
                draft: draft, source: .with { $0.kind = .home },
                projects: [project.id: project], providers: [provider.id: provider], members: [:]
            ).get()
            guard case let .thread(request) = output else { Issue.record("Expected thread"); return }
            #expect(request.workspaceMode == mode)
            #expect(request.baseBranch == (mode == .worktree ? "release" : ""))
        }
    }

    @Test func choosingTaskOnHomeKeepsTheDraftAndUsesTaskWorkspaceDefaults() {
        let project = makeProject()
        let provider = makeProvider()
        var draft = LaunchDraft(
            text: "Review changes", projectID: project.id, assignee: .agent(instanceID: provider.id),
            explicitWorkspaceMode: .main, baseBranch: "old-branch"
        )
        draft.prepareForLaunch(.task)
        let request = LaunchPlan.build(
            draft: draft, source: .with { $0.kind = .home },
            projects: [project.id: project], providers: [provider.id: provider], members: [:]
        )
        guard case let .success(.task(task)) = request else { Issue.record("Expected task"); return }
        #expect(task.requirements == "Review changes")
        #expect(task.source.kind == .home)
        #expect(task.launch.workspaceMode == .worktree && task.launch.baseBranch.isEmpty)
        #expect(task.assigneeSelection.instanceID == provider.id)
    }

    @Test func togglingTaskTrackingKeepsTheDraftAndOnlySubmitsCriteriaForTasks() throws {
        let project = makeProject()
        let provider = makeProvider()
        var draft = LaunchDraft(text: "Check login", projectID: project.id,
                                assignee: .agent(instanceID: provider.id),
                                threadRefs: [DraftThreadRef(id: "thr_prev", title: "Login notes")])
        func request() throws -> LaunchPlan.Output {
            try LaunchPlan.build(draft: draft, source: .with { $0.kind = .thread },
                                 projects: [project.id: project], providers: [provider.id: provider],
                                 members: [:]).get()
        }

        let original = try request()
        guard case .thread = original else { Issue.record("Expected a plain thread by default"); return }
        draft.prepareForLaunch(.task)
        draft.acceptanceCriteria = "Cover invalid passwords"
        let tracked = try request()
        guard case let .task(task) = tracked else { Issue.record("Expected a tracked task"); return }
        #expect(task.acceptanceCriteria == draft.acceptanceCriteria)
        #expect(task.threadRefs == ["thr_prev"])
        #expect(task.launch.workspaceMode == .worktree)

        draft.prepareForLaunch(.thread)
        #expect(try request() == original)
        draft.prepareForLaunch(.task)
        #expect(try request() == tracked)
    }

    @Test func memberFallbackCountsAsRunnableAndTodoAllowsUnavailableAgent() {
        let project = makeProject(git: false)
        let broken = makeProvider(id: "pin_broken", ready: false)
        let backup = makeProvider(id: "pin_backup", ready: true)
        let member = makeMember(instanceID: broken.id, fallbackID: backup.id)

        let draft = LaunchDraft(text: "Ship feature", projectID: project.id, assignee: .member(id: member.id))
        let withFallback = LaunchPlan.resolve(
            draft: draft,
            projects: [project.id: project],
            providers: [broken.id: broken, backup.id: backup],
            members: [member.id: member]
        )
        #expect(withFallback.canSubmit)
        #expect(withFallback.workspaceMode == .main) // non-Git project

        let withoutFallback = LaunchPlan.resolve(
            draft: draft,
            projects: [project.id: project],
            providers: [broken.id: broken],
            members: [member.id: member],
            requireRunnable: true
        )
        #expect(withoutFallback.validationError == .agentNotReady)

        // Saving as Todo (`requireRunnable: false`) succeeds even when agent is temporarily offline.
        let todo = LaunchPlan.resolve(
            draft: draft,
            projects: [project.id: project],
            providers: [broken.id: broken],
            members: [member.id: member],
            requireRunnable: false
        )
        #expect(todo.canSubmit)
    }

    @Test func draftStoragePersistsTextAndParamsButNeverAttachments() {
        let suiteName = "veil.test.launchdraft.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var draft = LaunchDraft(
            text: "Build search",
            acceptanceCriteria: "p95 < 10ms",
            projectID: "prj_1",
            assignee: .member(id: "mem_1"),
            intent: .task,
            explicitWorkspaceMode: .worktree,
            baseBranch: "main",
            runtimeMode: .supervised
        )
        draft.attachments = [DraftAttachment(name: "spec.png", isImage: true)]

        LaunchDraftStorage.save(draft, to: defaults)
        let restored = LaunchDraftStorage.load(from: defaults)
        #expect(restored.text == "Build search")
        #expect(restored.acceptanceCriteria == "p95 < 10ms")
        #expect(restored.projectID == "prj_1")
        #expect(restored.assignee == .member(id: "mem_1"))
        #expect(restored.baseBranch == "main")
        #expect(restored.attachments.isEmpty)
    }

    @Test func taskThreadAcceptanceDoesNotDismissDisplayedThread() {
        var prev = ShellModel()
        let taskThread = VPThreadSummary.with {
            $0.id = "thr_task"
            $0.taskID = "tsk_1"
            $0.lifecycle = .active
        }
        let plainThread = VPThreadSummary.with {
            $0.id = "thr_plain"
            $0.lifecycle = .active
        }
        prev.apply(.with { $0.snapshot = .with { $0.threads = [taskThread, plainThread] } }, seq: 1)

        var next = prev
        let delta = VPShellUpdate.with {
            $0.delta = .with { $0.inactiveThreadIds = ["thr_task", "thr_plain"] }
        }
        next.apply(delta, seq: 2)
        let closed = ThreadDismissal.deactivatedThreads(from: prev, applying: delta, to: next)
        #expect(!closed.contains("thr_task"))
        #expect(closed.contains("thr_plain"))

        // Live thread update: task thread -> .done stays open; task thread -> .archived closes!
        let doneUpdate = VPThreadUpdate.with {
            $0.delta = .with {
                $0.thread = .with { $0.id = "thr_task"; $0.taskID = "tsk_1"; $0.lifecycle = .done }
            }
        }
        #expect(!ThreadDismissal.didDeactivate(previousLifecycle: .active, update: doneUpdate, currentLifecycle: .done))

        let archiveUpdate = VPThreadUpdate.with {
            $0.delta = .with {
                $0.thread = .with { $0.id = "thr_task"; $0.taskID = "tsk_1"; $0.lifecycle = .archived }
            }
        }
        #expect(ThreadDismissal.didDeactivate(previousLifecycle: .done, update: archiveUpdate, currentLifecycle: .archived))
    }

    @Test @MainActor func olderTaskFetchCannotOverwriteAcceptedDelivery() async {
        let store = TaskDetailStore(taskID: "tsk_1")
        defer { store.detach() }
        await withCheckedContinuation { finished in
            store.attach { id in
                store.apply(.with { $0.summary = .with { $0.id = id; $0.stage = .done; $0.substate = .accepted } })
                finished.resume()
                return .with { $0.summary = .with { $0.id = id; $0.stage = .awaitingReview } }
            }
        }
        #expect(store.detail?.summary.substate == .accepted)
        #expect(!store.loading)
    }

    @Test @MainActor func taskDetailStoreRefreshesOnSummaryChange() async throws {
        var calls = 0
        let store = TaskDetailStore(taskID: "tsk_1")
        store.attach { id in
            calls += 1
            return VPTaskDetail.with {
                $0.summary = .with { $0.id = id; $0.roundCount = UInt32(calls) }
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.detail?.summary.roundCount == 1)

        let nextSummary = VPTaskSummary.with { $0.id = "tsk_1"; $0.roundCount = 2; $0.stage = .awaitingReview }
        store.observeShellSummary(nextSummary)
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.detail?.summary.roundCount == 2)
        store.detach()
    }

    @Test func exampleRequiresAnEmptyDraftIncludingFilesAndReferences() {
        for prior in [
            LaunchDraft(text: "My task"),
            LaunchDraft(acceptanceCriteria: "My criteria"),
            LaunchDraft(attachments: [DraftAttachment(name: "notes.md", isImage: false)]),
            LaunchDraft(threadRefs: [DraftThreadRef(id: "t", title: "Notes")])
        ] {
            var draft = prior
            draft.assignMember("tester")
            draft.fillExample(requirements: "Example", criteria: "Sample")
            #expect(draft.text == prior.text)
            #expect(draft.acceptanceCriteria == prior.acceptanceCriteria)
            #expect(draft.attachments == prior.attachments)
            #expect(draft.threadRefs == prior.threadRefs)
        }
    }

    @Test func guidedDraftKeepsUserContentAndBuildsAReviewableMemberTask() {
        let project = makeProject()
        let provider = makeProvider()
        let member = makeMember()
        var draft = LaunchDraft(explicitWorkspaceMode: .main, baseBranch: "previous", orchestrated: true)
        draft.fillExample(requirements: "ignored", criteria: "ignored")
        #expect(!draft.hasContent)
        draft.assignMember(member.id)
        draft.selectProject(project.id)
        #expect(draft.baseBranch.isEmpty && draft.explicitWorkspaceMode == nil)
        #expect(!draft.orchestrated && draft.intent == .task)
        draft.fillExample(requirements: "Read the project", criteria: "List build commands")
        let snapshot = draft
        draft.fillExample(requirements: "replace", criteria: "replace")
        #expect(draft == snapshot)
        let request = LaunchPlan.build(
            draft: draft, source: .with { $0.kind = .home },
            projects: [project.id: project], providers: [provider.id: provider], members: [member.id: member]
        )
        guard case let .success(.task(task)) = request else { Issue.record("Expected a task"); return }
        #expect(task.assigneeMemberID == member.id)
        #expect(task.source.kind == .home && task.launch.workspaceMode == .worktree)
        #expect(task.requirements == snapshot.text && task.acceptanceCriteria == snapshot.acceptanceCriteria)
        draft.text = ""
        draft.fillExample(requirements: "replace", criteria: "replace")
        #expect(draft.text.isEmpty && draft.acceptanceCriteria == snapshot.acceptanceCriteria)
    }
}
