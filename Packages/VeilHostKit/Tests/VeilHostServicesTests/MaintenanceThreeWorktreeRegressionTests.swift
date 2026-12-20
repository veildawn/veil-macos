import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilTransport
import VeilWorkspace
@testable import VeilHostServices

@Suite(.serialized) struct MaintenanceThreeWorktreeRegressionTests {
    enum Failure: CaseIterable, Sendable { case conflict, verify }

    @Test(arguments: Failure.allCases)
    func integrationStopsAtBThenResumesWithFreshPins(_ failureMode: Failure) async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var config = fixture.configuration()
        config.socketPath = nil
        let host = try await VeilHost.start(config)
        do {
            try await host.probeProviders()
            try await exercise(failureMode, fixture: fixture, host: host)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    private func exercise(_ failureMode: Failure, fixture: Fixture, host: VeilHost) async throws {
        // Exercise the real integration route against an isolated, in-process host.
        let (server, app) = InMemoryTransport.pair()
        host.serve(server)
        let client = VPClient(transport: app)
        defer { client.close() }
        _ = try await client.handshake(kind: .macApp, appVersion: "test")
        let repo = try await fixture.repository()
        let git = GitClient(environment: ProcessInfo.processInfo.environment)
        try await git.run(["config", "user.email", "test@example.com"], in: repo)
        try await git.run(["config", "user.name", "Test"], in: repo)
        try FileManager.default.createDirectory(atPath: repo + "/.veil", withIntermediateDirectories: true)
        let verify = failureMode == .verify ? "test ! -f fail.txt" : "test -f a.txt"
        try "{\"verify\":\"\(verify)\"}".write(toFile: repo + "/.veil/project.json", atomically: true, encoding: .utf8)
        try await git.run(["add", "."], in: repo)
        try await git.run(["commit", "-m", "base"], in: repo)

        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let provider = try #require(providers.providers.first)
        var rows: [ThreadRecord] = []
        for name in ["a", "b", "c"] {
            let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
                $0.projectID = project.projectID
                $0.title = name
                $0.workspaceMode = .worktree
                $0.selection.instanceID = provider.id
            })
            let id = try #require(ThreadID(validating: created.threadID))
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(10))
            while clock.now < deadline {
                if try host.context.store.thread(id)?.workspace.path != nil { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            let row = try #require(try host.context.store.thread(id))
            let path = try #require(row.workspace.path)
            let file: String
            if name == "b", failureMode == .conflict {
                file = "a.txt"
            } else if name == "b", failureMode == .verify {
                file = "fail.txt"
            } else {
                file = "\(name).txt"
            }
            try name.write(toFile: path + "/\(file)", atomically: true, encoding: .utf8)
            try await git.run(["add", "."], in: path)
            try await git.run(["commit", "-m", name], in: path)
            rows.append(row)
        }

        let initial = try await client.call(.workspaceWorktrees, VPWorkspaceWorktreesRequest.with {
            $0.projectID = project.projectID
            $0.includeMaintenance = true
        }) as VPWorkspaceWorktreesResponse
        let action = try await client.call(.projectAutomation, VPProjectAutomationRequest.with { $0.projectID = project.projectID }) as VPProjectAutomation
        let verifyDigest = try #require(action.actions.first(where: { $0.id == "verify" })?.digest)
        let originalRequest = integrationRequest(projectID: project.projectID, baseline: initial.baseline,
                                                 baselineHead: initial.baselineHead, rows: rows, list: initial,
                                                 verifyDigest: verifyDigest)

        // A stale command is rejected before any checkout is touched.
        var staleCommand = originalRequest
        staleCommand.verifyDigest = "stale"
        await #expect(throws: VPRemoteError.self) {
            let _: VPWorkspaceIntegrateResponse = try await client.call(.workspaceIntegrate, staleCommand)
        }

        let first: VPWorkspaceIntegrateResponse = try await client.call(.workspaceIntegrate, originalRequest)
        #expect(first.results.map(\.threadID) == [rows[0].id.rawValue, rows[1].id.rawValue])
        #expect(first.results.map(\.step) == ["done", failureMode == .conflict ? "rebase" : "verify"])
        #expect(first.results.last?.threadID != rows[2].id.rawValue)
        #expect((first.results.last?.terminalID ?? "").isEmpty == (failureMode == .conflict))
        if failureMode == .conflict {
            #expect(first.results.last?.conflicts == ["a.txt"])
        } else {
            #expect(first.results.last?.exitCode == 1)
            #expect((first.results.last?.terminalID ?? "").isEmpty == false)
        }

        // The parent contains A only. C is untouched and the old baseline/heads cannot be retried.
        let cPath = try #require(rows[2].workspace.path)
        let stoppedBase = await git.value(["rev-parse", "main"], in: repo)
        let stoppedC = await git.value(["rev-parse", "HEAD"], in: cPath)
        #expect(stoppedBase == originalRequest.targets[0].head)
        #expect(stoppedC == originalRequest.targets[2].head)
        #expect(first.results.last?.recoveryRef.isEmpty == false)
        #expect(FileManager.default.fileExists(atPath: repo + "/a.txt"))
        #expect(!FileManager.default.fileExists(atPath: repo + "/b.txt"))
        #expect(!FileManager.default.fileExists(atPath: repo + "/fail.txt"))
        #expect(!FileManager.default.fileExists(atPath: repo + "/c.txt"))
        await #expect(throws: VPRemoteError.self) {
            let _: VPWorkspaceIntegrateResponse = try await client.call(.workspaceIntegrate, originalRequest)
        }

        // Repair B in its own checkout, then pin B and C again from a fresh maintenance snapshot.
        let bPath = try #require(rows[1].workspace.path)
        if failureMode == .conflict {
            try await git.run(["rebase", "--abort"], in: bPath)
        }
        // Both failing commits wrote "b" to the wrong file. Rename it so B
        // no longer conflicts with A or triggers the verification failure.
        let misplaced = failureMode == .conflict ? "a.txt" : "fail.txt"
        try await git.run(["mv", misplaced, "b.txt"], in: bPath)
        try await git.run(["commit", "--amend", "--no-edit"], in: bPath)
        let refreshed = try await client.call(.workspaceWorktrees, VPWorkspaceWorktreesRequest.with {
            $0.projectID = project.projectID
            $0.includeMaintenance = true
        }) as VPWorkspaceWorktreesResponse
        #expect(refreshed.baselineHead != initial.baselineHead)
        #expect(refreshed.worktrees.first(where: { $0.threadID == rows[1].id.rawValue })?.head != initial.worktrees.first(where: { $0.threadID == rows[1].id.rawValue })?.head)
        let resumedRequest = integrationRequest(projectID: project.projectID, baseline: refreshed.baseline,
                                                baselineHead: refreshed.baselineHead, rows: Array(rows.dropFirst()),
                                                list: refreshed, verifyDigest: verifyDigest)
        // Vary just one pin at a time while every worktree is clean.
        var staleHead = resumedRequest
        staleHead.targets[0].head = originalRequest.targets[1].head
        await #expect(throws: VPRemoteError.self) {
            let _: VPWorkspaceIntegrateResponse = try await client.call(.workspaceIntegrate, staleHead)
        }
        var staleBase = resumedRequest
        staleBase.baselineHead = initial.baselineHead
        await #expect(throws: VPRemoteError.self) {
            let _: VPWorkspaceIntegrateResponse = try await client.call(.workspaceIntegrate, staleBase)
        }
        let resumed: VPWorkspaceIntegrateResponse = try await client.call(.workspaceIntegrate, resumedRequest)
        #expect(resumed.results.map(\.threadID) == [rows[1].id.rawValue, rows[2].id.rawValue])
        #expect(resumed.results.map(\.step) == ["done", "done"])
        // Rebasing C onto the repaired B changes C's commit ID.
        let finalC = await git.value(["rev-parse", "HEAD"], in: cPath)
        let finalBase = await git.value(["rev-parse", "main"], in: repo)
        #expect(finalC != nil)
        #expect(finalBase == finalC)
        #expect(!FileManager.default.fileExists(atPath: repo + "/fail.txt"))
        #expect(try String(contentsOfFile: repo + "/a.txt", encoding: .utf8) == "a")
        #expect(try String(contentsOfFile: repo + "/b.txt", encoding: .utf8) == "b")
        #expect(try String(contentsOfFile: repo + "/c.txt", encoding: .utf8) == "c")
        let subjects = try await git.run(["log", "--format=%s", "main"], in: repo)
            .split(whereSeparator: \.isNewline).map(String.init)
        #expect(Array(subjects.prefix(3)) == ["c", "b", "a"])
        #expect(subjects.filter { $0 == "a" }.count == 1)
    }

    private func integrationRequest(projectID: String, baseline: String, baselineHead: String,
                                    rows: [ThreadRecord], list: VPWorkspaceWorktreesResponse,
                                    verifyDigest: String) -> VPWorkspaceIntegrateRequest {
        VPWorkspaceIntegrateRequest.with {
            $0.projectID = projectID
            $0.baseline = baseline
            $0.baselineHead = baselineHead
            $0.targets = rows.map { row in
                .with {
                    $0.threadID = row.id.rawValue
                    $0.head = list.worktrees.first(where: { $0.threadID == row.id.rawValue })?.head ?? ""
                }
            }
            $0.verifyDigest = verifyDigest
        }
    }
}
