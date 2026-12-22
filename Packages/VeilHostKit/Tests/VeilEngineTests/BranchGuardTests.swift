import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct BranchGuardDetectionTests {
    @Test func branchSwitchesAreDetected() {
        for command in [
            "git switch main",
            "git switch -c feature",
            "git checkout main",
            "git checkout -b feature",
            "git checkout -B feature",
            "git checkout --detach abc123",
            "git checkout -qb feature",
            "git checkout abc123",
            "git -C /tmp/repo checkout main",
            "git -c core.editor=true switch main",
            "git checkout main && echo done",
            "echo hi; git switch main",
            "zsh -lc 'git checkout main'",
            "bash -l -c 'git checkout main'",
            "env GIT_EDITOR=true git checkout main",
            "FOO=1 git switch other",
            "echo 1&&git switch other",
            "git checkout -",
        ] {
            #expect(BranchGuard.switchesBranch(command: command), Comment(rawValue: command))
        }
    }

    @Test func fileRestorationAndOtherGitWorkIsNotASwitch() {
        for command in [
            "git branch feature",
            "git checkout -- -backup",
            "git checkout -- file.txt",
            "git checkout -- .",
            "git checkout main -- file.txt",
            "git checkout -q -- file.txt",
            "git restore file.txt",
            "git restore --source=main file.txt",
            "git checkout",
            "git status",
            "git commit -m message",
            "git reset --hard HEAD",
            "git rebase main",
            "git branch -d feature",
            "git clone https://example.com/repo",
            "pnpm install",
            "echo git checkout main",
        ] {
            #expect(!BranchGuard.switchesBranch(command: command), Comment(rawValue: command))
        }
    }

    @Test func unparseableCommandsAreNotProofOfASwitch() {
        #expect(!BranchGuard.switchesBranch(command: "git checkout `whoami`"))
        #expect(!BranchGuard.switchesBranch(command: "git checkout $(x)"))
    }
}

@Suite struct BranchGuardEnforcementTests {
    @Test(arguments: ["git branch feature", "git checkout -b feature", "git switch -c feature", "git switch main"])
    func branchCommandsUseNormalApproval(command: String) throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = try h.createThread(project: project, message: nil)
        let other = try h.addProject(path: "/Users/me/src/other")
        _ = try h.createThread(project: other)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"),
                    .requestOpened(AgentRequest(nativeID: "r1", kind: .commandApproval, command: command)))
        let request = try #require(h.state.requests.values.first)
        #expect(request.status == .open)
        #expect(h.turn(turnID).status == .waitingRequest)
        #expect(h.state.items.values.allSatisfy { $0.notice?.code != "workspace.branch_switch_shared" })
        try h.run(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .accept)))
        #expect(h.state.requests[request.id]?.resolution?.decision.kind == .accept)
    }

    @Test(arguments: [RuntimeMode.supervised, .fullAccess])
    func concurrentSwitchWarnsWithoutChangingPermissions(mode: RuntimeMode) throws {
        var h = Harness()
        let project = try h.addProject()
        let spec = NewThread(projectID: project, workspaceMode: .main, selection: ModelSelection(instance: h.codex),
                             runtimeMode: mode, initialMessage: MessageInput(text: "Switch branches"))
        guard case let .thread(thread, turn) = try h.run(.createThread(spec)).result else {
            Issue.record("expected thread")
            return
        }
        let turnID = try #require(turn)
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))
        // The other thread starts after the session opens.
        _ = try h.createThread(project: project)
        let ordinal = h.thread(thread).nextItemOrdinal
        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "switch", kind: .commandApproval,
                                                                command: "git switch -c feature", autoApproveAfterGuardrails: true)))
        let request = try #require(h.state.requests.values.first)
        if mode == .fullAccess {
            #expect(request.resolution?.decision.kind == .accept)
            #expect(h.thread(thread).pendingRequestCount == 0)
        } else {
            #expect(request.status == .open)
        }
        let notices = h.state.items.values.filter { $0.notice?.code == "workspace.branch_switch_shared" }
        #expect(notices.count == 1)
        #expect(notices.first?.turnID == turnID)
        #expect(h.thread(thread).nextItemOrdinal == ordinal + 1)
    }

    @Test func hostToolsOnlyWarnForSwitchesAndCheckpointsCatchUnobservedChanges() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = try h.createThread(project: project)
        for command in ["git branch feature", "git checkout -- README.md", "git switch feature"] {
            try h.run(.openHostRequest(threadID: thread, nativeID: command, kind: .commandApproval,
                                       command: command, cwd: nil, reason: nil, paths: []), origin: .agent(thread))
            let notices = h.state.items.values.filter { $0.notice?.code == "workspace.branch_switch_shared" }
            #expect(notices.count == (command == "git switch feature" ? 1 : 0))
        }
        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .before, ref: "r1", stats: nil, branch: "other"),
                  origin: .system)
        let change = try #require(h.state.items.values.first { $0.notice?.code == "workspace.branch_changed" })
        #expect(change.notice?.args["concurrent"] == "1")
    }

    @Test func fileRestorationOnTheMainCheckoutStillReachesTheUser() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))

        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "r2", kind: .commandApproval, command: "git checkout -- README.md")))
        let request = try #require(h.state.requests.values.first)
        #expect(request.status == .open)
        #expect(h.turn(turnID).status == .waitingRequest)
    }

    @Test func worktreeThreadsMaySwitchBranches() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project, mode: .worktree)
        let turnID = try #require(turn)
        guard case let .prepareWorkspace(prep) = h.takeOutbox().first else { Issue.record("expected prepare"); return }
        try h.run(.workspacePrepared(threadID: thread, result: .success(PreparedWorkspace(path: prep.path!, branch: prep.branch, isGit: true,
                                                                                        baseCheckpoint: nil))), origin: .system)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))
        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "r3", kind: .commandApproval, command: "git checkout -b feature")))
        #expect(h.state.requests.values.first?.status == .open)
    }

    @Test func sessionsOnTheMainCheckoutHearTheBranchRule() throws {
        var h = Harness()
        let project = try h.addProject()
        let (_, turn) = try h.createThread(project: project)
        _ = try #require(turn)
        guard case let .startTurn(start) = h.takeOutbox().last else { Issue.record("expected startTurn"); return }
        #expect(start.systemInstructions?.contains("may create and switch local branches") == true)
    }

    @Test func worktreeSessionsCarryNoBranchRule() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, _) = try h.createThread(project: project, mode: .worktree)
        guard case let .prepareWorkspace(prep) = h.takeOutbox().first else { Issue.record("expected prepare"); return }
        try h.run(.workspacePrepared(threadID: thread, result: .success(PreparedWorkspace(path: prep.path!, branch: prep.branch, isGit: true,
                                                                                        baseCheckpoint: nil))), origin: .system)
        guard case let .startTurn(start) = h.takeOutbox().last else { Issue.record("expected startTurn"); return }
        #expect(start.systemInstructions == MediaPresentation.instructions)
    }

    @Test func branchDriftIsReportedAndTracked() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))
        try h.agent(thread, turnID, .turnCompleted(.completed))
        _ = h.takeOutbox()

        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .after, ref: "r1", stats: nil, branch: "feature"),
                  origin: .system)
        #expect(h.thread(thread).workspace == .ready(path: "/Users/me/src/app", branch: "feature", isGit: true))
        let notice = try #require(h.state.items.values.first { $0.notice?.code == "workspace.branch_changed" })
        #expect(notice.notice?.args == ["from": "main", "to": "feature"])

        // Once recorded, the same branch is the new normal: no repeated notice.
        let count = h.state.items.values.count
        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .before, ref: "r2", stats: nil, branch: "feature"),
                  origin: .system)
        #expect(h.state.items.values.count == count)
        let (next, _) = try h.createThread(project: project, message: nil)
        #expect(h.thread(next).workspace == h.thread(thread).workspace)
    }

    @Test func theSameBranchIsNotDrift() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = h.takeOutbox()
        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .before, ref: "r1", stats: nil, branch: "main"),
                  origin: .system)
        #expect(h.state.items.values.allSatisfy { $0.notice?.code != "workspace.branch_changed" })
    }
}
