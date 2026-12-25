import Foundation
import Testing
import os
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTestSupport
import VeilTransport
@testable import VeilHostServices

/// A non-"replay" driver wrapping ReplayDriver in-memory while reporting a real
/// isolated driver kind (`codex`) and recording probe/open/close per instance.
private final class MultiAccountMockDriver: ProviderDriver, @unchecked Sendable {
    let kind: String
    let version: String
    let executablePath: String
    private let replay: ReplayDriver
    let usage = OSAllocatedUnfairLock(initialState: [String: Double]())
    let usageReads = OSAllocatedUnfairLock(initialState: [InstanceID]())
    let skipFirstUsage: Bool

    func accountUsage(_ context: ProbeContext) async throws -> AccountInfo? {
        let first = usageReads.withLock { reads in
            reads.append(context.instanceID)
            return reads.count == 1
        }
        if skipFirstUsage && first { return nil }
        return usage.withLock { amounts in
            amounts[context.instanceID.rawValue].map { AccountInfo(kind: "chatgpt", usage: [.init(usedPercent: $0)]) }
        }
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var descriptor: DriverDescriptor {
        DriverDescriptor(receivesBuiltinMCP: true, isolation: CodexDriver.isolation)
    }

    private struct State {
        var probedHomes: [InstanceID: String] = [:]
        var openedInstances: [InstanceID] = []
        var closedInstances: [InstanceID] = []
    }

    init(kind: String = "codex", version: String, executablePath: String, script: ReplayScript? = nil, skipFirstUsage: Bool = false) {
        self.skipFirstUsage = skipFirstUsage
        self.kind = kind
        self.version = version
        self.executablePath = executablePath
        self.replay = ReplayDriver(script: script, pace: .milliseconds(1), kind: kind)
    }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        if let home = context.environment["HOME"] {
            state.withLock { $0.probedHomes[context.instanceID] = home }
        }
        var capabilities = ReplayDriver.capabilities
        capabilities.accountUsage = true
        return ProbeResult(
            state: .ready,
            version: version,
            executablePath: executablePath,
            capabilities: capabilities,
            models: [ModelInfo(id: "gpt-5", displayName: "GPT-5", isDefault: true)]
        )
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        state.withLock { $0.openedInstances.append(request.instanceID) }
        if let used = usage.withLock({ $0[request.instanceID.rawValue] }), used < 100 {
            let success = ReplayDriver(script: ReplayScript(turns: [[.message(id: "done", text: "Continued")]]), kind: kind)
            return try await success.openSession(request)
        }
        return try await replay.openSession(request)
    }

    func closeInstance(_ instanceID: InstanceID) async {
        state.withLock { $0.closedInstances.append(instanceID) }
    }

    func probedHome(for id: InstanceID) -> String? { state.withLock { $0.probedHomes[id] } }
    func openedIDs() -> [InstanceID] { state.withLock { $0.openedInstances } }
    func closedIDs() -> [InstanceID] { state.withLock { $0.closedInstances } }
}

private struct MultiAccountFixture {
    let directory: String
    let socket: String
    let cliPath: String
    let version: String

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-multi-\(UUID().uuidString.prefix(8))").path
        socket = "/tmp/veil-multi-\(UUID().uuidString.prefix(8)).sock"
        version = try #require(AgentIsolation.profiles["codex"]?.version)
        let bin = "\(directory)/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        cliPath = "\(bin)/codex"
        try "#!/bin/sh\necho 'codex-cli \(version)'\n".write(toFile: cliPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cliPath)
    }

    func start(driver: MultiAccountMockDriver) async throws -> VeilHost {
        let config = VeilHost.Configuration(
            dataDirectory: "\(directory)/data",
            socketPath: socket,
            worktreesRoot: "\(directory)/worktrees",
            scratchRoot: "\(directory)/scratch",
            drivers: [driver],
            resolveLoginShell: false,
            appVersion: "test",
            probeOnStart: false
        )
        let host = try await VeilHost.start(config)
        try await host.probeProviders()
        return host
    }

    func client() async throws -> VPClient {
        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        return client
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: directory)
        try? FileManager.default.removeItem(atPath: socket)
    }
}

@Suite(.serialized) struct MultiAccountTests {
    enum FirstMessage: CaseIterable { case inline, separate, unknownUntilLimited }

    @Test(arguments: FirstMessage.allCases)
    func liveQuotaSelectsAnotherAccount(start: FirstMessage) async throws {
        let fixture = try MultiAccountFixture()
        defer { fixture.cleanup() }
        let driver = MultiAccountMockDriver(version: fixture.version, executablePath: fixture.cliPath,
                                            script: ReplayScript(turns: [[.limit]]), skipFirstUsage: start == .unknownUntilLimited)
        let host = try await fixture.start(driver: driver)
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let first = try #require(providers.providers.first { $0.driver == "codex" })
        let second: VPProviderCreateResponse = try await client.call(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = "codex"
            $0.displayName = "Second"
        })
        let third: VPProviderCreateResponse = try await client.call(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = "codex"
            $0.displayName = "Third"
        })
        driver.usage.withLock { $0 = [first.id: 100, second.provider.id: 95, third.provider.id: 10] }
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = first.id
            $0.selection.model = "gpt-5"
            $0.runtimeMode = .fullAccess
            if start != .separate { $0.initialMessage.text = "Review the changes" }
        })
        let turnID: String
        if start == .separate {
            #expect(driver.usageReads.withLock { $0.isEmpty })
            let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = created.threadID
                $0.message.text = "Review the changes"
            })
            turnID = sent.turnID
        } else {
            turnID = created.turnID
        }
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let snapshot = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns.values.contains { $0.status == .completed } })
        #expect(snapshot.timeline.contains { $0.kind == .assistantMessage && $0.text == "Continued" })
        #expect(snapshot.thread?.selection.instanceID == third.provider.id)
        #expect(snapshot.thread?.selection.model == "gpt-5")
        if start == .unknownUntilLimited {
            #expect(snapshot.turns[turnID]?.status == .limited)
            #expect(snapshot.timeline.filter { $0.notice.code == "quota.continue" }.count == 1)
            #expect(snapshot.timeline.contains { $0.notice.code == "quota.switched" && $0.notice.args["to"] == "Third" })
            #expect(driver.openedIDs().map(\.rawValue) == [first.id, third.provider.id])
        } else {
            #expect(snapshot.turns.count == 1)
            #expect(snapshot.turns[turnID]?.status == .completed)
            #expect(snapshot.timeline.filter { $0.kind == .userMessage }.map(\.text) == ["Review the changes"])
            #expect(!snapshot.timeline.contains { $0.kind == .agentSwitch || $0.notice.code.hasPrefix("quota.") })
            #expect(driver.openedIDs().map(\.rawValue) == [third.provider.id])
        }
        // Another conversation should reuse recent usage, including a refusal observed mid-turn.
        let reads = driver.usageReads.withLock { $0 }
        let again: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = first.id
            $0.runtimeMode = .fullAccess
            $0.initialMessage.text = "New question"
        })
        let updates = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = again.threadID })
        let next = try await follow(updates.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns.values.contains { $0.status == .completed } })
        #expect(next.turns.count == 1)
        #expect(next.thread?.selection.instanceID == third.provider.id)
        #expect(driver.usageReads.withLock { $0 } == reads)
        let latest: VPProviderListResponse = try await client.call(.providerList)
        #expect(latest.providers.first { $0.id == first.id }?.isDefault == true)
        client.close()
        await host.shutdown()
    }

    @Test(arguments: [true, false])
    func healthySelectionAvoidsOtherUsageReads(autoSwitch: Bool) async throws {
        let fixture = try MultiAccountFixture()
        defer { fixture.cleanup() }
        let driver = MultiAccountMockDriver(version: fixture.version, executablePath: fixture.cliPath)
        let host = try await fixture.start(driver: driver)
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let first = try #require(providers.providers.first { $0.driver == "codex" })
        let second: VPProviderCreateResponse = try await client.call(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = "codex"
            $0.displayName = "Second"
        })
        driver.usage.withLock { $0 = [first.id: 99, second.provider.id: 1] }
        let _: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with {
            $0.settings.autoSwitchAccount = autoSwitch
        })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = first.id
            $0.runtimeMode = .fullAccess
            $0.initialMessage.text = "Review"
        })
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        _ = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns[created.turnID]?.status == .completed })
        #expect(driver.openedIDs().map(\.rawValue) == [first.id])
        #expect(driver.usageReads.withLock { $0.map(\.rawValue) } == (autoSwitch ? [first.id] : []))
        client.close()
        await host.shutdown()
    }

    @Test func globalSwitchSurvivesPartialUpdatesAndRestart() async throws {
        let fixture = try MultiAccountFixture()
        defer { fixture.cleanup() }
        let driver = MultiAccountMockDriver(version: fixture.version, executablePath: fixture.cliPath)
        let host = try await fixture.start(driver: driver)
        let client = try await fixture.client()
        let initial: VPHostSettings = try await client.call(.settingsGet)
        #expect(initial.hasAutoSwitchAccount && initial.autoSwitchAccount)
        let disabled: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with {
            $0.settings.autoSwitchAccount = false
        })
        #expect(disabled.hasAutoSwitchAccount && !disabled.autoSwitchAccount)
        let partial: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with {
            $0.settings.replyLanguage = .en
        })
        #expect(!partial.autoSwitchAccount)
        client.close()
        await host.shutdown()
        let restarted = try await fixture.start(driver: driver)
        let second = try await fixture.client()
        let restored: VPHostSettings = try await second.call(.settingsGet)
        #expect(restored.hasAutoSwitchAccount && !restored.autoSwitchAccount)
        let enabled: VPHostSettings = try await second.call(.settingsPut, VPSettingsPutRequest.with {
            $0.settings.autoSwitchAccount = true
        })
        #expect(enabled.autoSwitchAccount)
        second.close()
        await restarted.shutdown()
    }

    @Test func createUpdateSwitchDeleteAndPersistAcrossRestart() async throws {
        let fixture = try MultiAccountFixture()
        defer { fixture.cleanup() }
        let driver = MultiAccountMockDriver(version: fixture.version, executablePath: fixture.cliPath)

        let host1 = try await fixture.start(driver: driver)
        let client1 = try await fixture.client()

        let shellStream = client1.subscribe(.shellSubscribe, VPShellSubscribeRequest())
        let applyShell: @Sendable (inout ShellModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPShellUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        var shell = try await follow(shellStream.items, into: ShellModel(), apply: applyShell, until: { $0.hasSnapshot })

        // Seeded default instance exists and is probed in its own isolated home.
        let initialProviders: VPProviderListResponse = try await client1.call(.providerList)
        let personal = try #require(initialProviders.providers.first { $0.driver == "codex" })
        #expect(personal.isDefault)
        let personalID = try #require(InstanceID(validating: personal.id))
        let personalHome = try #require(driver.probedHome(for: personalID))
        #expect(personalHome == "\(fixture.directory)/data/agents/\(personal.id)/home")

        // Create a second Codex account ("Work") -> probed in distinct home and streamed to ShellModel.
        let createdResp: VPProviderCreateResponse = try await client1.call(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = "codex"
            $0.displayName = "Work"
        })
        let work = createdResp.provider
        #expect(!work.isDefault)
        #expect(work.displayName == "Work")
        #expect(work.state == .ready)
        let workID = try #require(InstanceID(validating: work.id))
        let workHome = try #require(driver.probedHome(for: workID))
        #expect(workHome == "\(fixture.directory)/data/agents/\(work.id)/home")
        #expect(workHome != personalHome)

        shell = try await follow(shellStream.items, into: shell, apply: applyShell, until: { $0.providers[work.id] != nil })

        // Rename Personal and promote Work to default.
        let renamed: VPProviderUpdateResponse = try await client1.call(.providerUpdate, VPProviderUpdateRequest.with {
            $0.instanceID = personal.id
            $0.displayName = "Personal"
        })
        #expect(renamed.provider.displayName == "Personal")

        let promoted: VPProviderUpdateResponse = try await client1.call(.providerUpdate, VPProviderUpdateRequest.with {
            $0.instanceID = work.id
            $0.isDefault = true
        })
        #expect(promoted.provider.isDefault)

        // Independent AgentLibrary environment grants and skill/MCP exclusions per account.
        let skillDir = "\(fixture.directory)/demo-skill"
        try FileManager.default.createDirectory(atPath: skillDir, withIntermediateDirectories: true)
        try "---\nname: multi-demo\ndescription: >\n  Demo\n---\nBody".write(
            toFile: "\(skillDir)/SKILL.md", atomically: true, encoding: .utf8
        )
        let workEnvLib: VPAgentLibrary = try await client1.call(.environmentPut, VPLibraryRequest.with {
            $0.revision = 0
            $0.environment = .with { $0.instanceID = work.id; $0.gitConfig = true }
        })
        let personalEnvLib: VPAgentLibrary = try await client1.call(.environmentPut, VPLibraryRequest.with {
            $0.revision = workEnvLib.revision
            $0.environment = .with { $0.instanceID = personal.id; $0.gitConfig = true }
        })
        let skillLib: VPAgentLibrary = try await client1.call(.skillPut, VPLibraryRequest.with {
            $0.revision = personalEnvLib.revision
            $0.importPath = skillDir
        })
        let skill = try #require(skillLib.skills.first)
        let excludedSkillLib: VPAgentLibrary = try await client1.call(.skillPut, VPLibraryRequest.with {
            $0.id = skill.id
            $0.revision = skillLib.revision
            $0.skill = .with {
                $0.id = skill.id
                $0.name = skill.name
                $0.enabled = true
                $0.excludedInstances = [personal.id]
            }
        })
        let excludedMCPLib: VPAgentLibrary = try await client1.call(.mcpPut, VPLibraryRequest.with {
            $0.revision = excludedSkillLib.revision
            $0.server = .with {
                $0.name = "demo-mcp"
                $0.enabled = true
                $0.url = "https://example.test/mcp"
                $0.excludedInstances = [personal.id]
            }
        })
        #expect(excludedMCPLib.environments.contains { $0.instanceID == work.id && $0.gitConfig })
        #expect(excludedMCPLib.environments.contains { $0.instanceID == personal.id && $0.gitConfig })
        #expect(excludedMCPLib.skills.first?.excludedInstances == [personal.id])
        #expect(excludedMCPLib.servers.first?.excludedInstances == [personal.id])

        // Doctor reports unique check IDs with driver + instance + name details.
        let report: VPDoctorRunResponse = try await client1.call(.doctorRun)
        let workCheck = try #require(report.checks.first { $0.id == "provider.codex" })
        let personalCheck = try #require(report.checks.first { $0.id == "provider.codex.\(personal.id)" })
        #expect(workCheck.details["instance"] == work.id)
        #expect(workCheck.details["driver"] == "codex")
        #expect(workCheck.details["name"] == "Work")
        #expect(personalCheck.details["instance"] == personal.id)
        #expect(personalCheck.details["driver"] == "codex")
        #expect(personalCheck.details["name"] == "Personal")

        // Create a thread on Work, complete Turn 1, switch to Personal, complete Turn 2 with handoff.
        let threadResp: VPThreadCreateResponse = try await client1.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.runtimeMode = .fullAccess
            $0.selection = .with { $0.instanceID = work.id; $0.model = "gpt-5" }
            $0.initialMessage = .with { $0.text = "Hello on work"; $0.clientMessageID = "m1" }
        })
        let threadStream = client1.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadResp.threadID })
        let applyThread: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        var threadModel = try await follow(threadStream.items, into: ThreadModel(), apply: applyThread, until: {
            $0.turns[threadResp.turnID]?.status == .completed
        })

        let _: VPEmpty = try await client1.call(.threadSetSelection, VPThreadSetSelectionRequest.with {
            $0.threadID = threadResp.threadID
            $0.selection = .with { $0.instanceID = personal.id; $0.model = "gpt-5" }
        })
        let turn2Resp: VPTurnSendResponse = try await client1.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = threadResp.threadID
            $0.message = .with { $0.text = "Continue on personal"; $0.clientMessageID = "m2" }
        })
        threadModel = try await follow(threadStream.items, into: threadModel, apply: applyThread, until: {
            $0.turns[turn2Resp.turnID]?.status == .completed
        })
        let switchItem = try #require(threadModel.timeline.first { $0.kind == .agentSwitch })
        #expect(switchItem.notice.code == "agent.switched")
        #expect(switchItem.notice.args["from_name"] == "Work")
        #expect(switchItem.notice.args["to_name"] == "Personal")
        #expect(threadModel.turns[turn2Resp.turnID]?.driver == "codex")

        // Restart the host and verify both accounts, names, and default choice persist.
        client1.close()
        await host1.shutdown()

        let host2 = try await fixture.start(driver: driver)
        let client2 = try await fixture.client()

        let persistedProviders: VPProviderListResponse = try await client2.call(.providerList)
        let codexAccounts = persistedProviders.providers.filter { $0.driver == "codex" }
        #expect(codexAccounts.count == 2)
        #expect(codexAccounts.first { $0.id == work.id }?.isDefault == true)
        #expect(codexAccounts.first { $0.id == personal.id }?.isDefault == false)
        #expect(codexAccounts.first { $0.id == personal.id }?.displayName == "Personal")

        // Re-subscribe to shell, delete Personal, verify removal delta, driver close, disk removal, and library pruning.
        let postRestartShellStream = client2.subscribe(.shellSubscribe, VPShellSubscribeRequest())
        var postShell = try await follow(postRestartShellStream.items, into: ShellModel(), apply: applyShell, until: { $0.hasSnapshot })

        let _: VPEmpty = try await client2.call(.providerDelete, VPProviderDeleteRequest.with { $0.instanceID = personal.id })
        postShell = try await follow(postRestartShellStream.items, into: postShell, apply: applyShell, until: {
            $0.providers[personal.id] == nil
        })
        #expect(driver.closedIDs().contains(personalID))
        #expect(!FileManager.default.fileExists(atPath: "\(fixture.directory)/data/agents/\(personal.id)"))

        let prunedLib: VPAgentLibrary = try await client2.call(.environmentList, VPLibraryRequest())
        #expect(prunedLib.environments.allSatisfy { $0.instanceID != personal.id })
        #expect(prunedLib.skills.first?.excludedInstances.contains(personal.id) == false)
        #expect(prunedLib.servers.first?.excludedInstances.contains(personal.id) == false)

        // Restart once more and verify deleted account never resurrects.
        client2.close()
        await host2.shutdown()

        let finalHost = try await fixture.start(driver: driver)
        let finalClient = try await fixture.client()
        let finalList: VPProviderListResponse = try await finalClient.call(.providerList)
        #expect(finalList.providers.filter { $0.driver == "codex" }.map(\.id) == [work.id])
        // Deleting the last account replaces its identity and isolated environment.
        let _: VPEmpty = try await finalClient.call(.providerDelete, VPProviderDeleteRequest.with { $0.instanceID = work.id })
        let refreshed: VPProviderListResponse = try await finalClient.call(.providerList)
        let accounts = refreshed.providers.filter { $0.driver == "codex" }
        #expect(accounts.count == 1)
        let fresh = try #require(accounts.first)
        #expect(fresh.id != work.id && fresh.id != personal.id)
        #expect(fresh.isDefault && fresh.displayName.isEmpty)
        #expect(fresh.state != .checking)
        #expect(!FileManager.default.fileExists(atPath: "\(fixture.directory)/data/agents/\(work.id)"))
        finalClient.close()
        await finalHost.shutdown()
    }
}

extension MultiAccountTests {
    @Test func reviewRemovedInstance() async throws {
        let fixture = try MultiAccountFixture()
        defer { fixture.cleanup() }
        let driver = MultiAccountMockDriver(version: fixture.version, executablePath: fixture.cliPath)
        let now = OSAllocatedUnfairLock(initialState: Date())
        var config = VeilHost.Configuration(
            dataDirectory: "\(fixture.directory)/data", socketPath: fixture.socket,
            worktreesRoot: "\(fixture.directory)/worktrees", scratchRoot: "\(fixture.directory)/scratch",
            drivers: [driver], resolveLoginShell: false, appVersion: "test", probeOnStart: false
        )
        config.scheduleClock = { now.withLock { $0 } }
        let host = try await VeilHost.start(config)
        try await host.probeProviders()
        defer { Task { await host.shutdown() } }
        let c = try await fixture.client()
        defer { c.close() }
        let personal = try #require(try await c.call(.providerList).providers.first { $0.driver == "codex" })
        let work = try await c.call(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = "codex"; $0.displayName = "Work"
        }).provider
        let job = try await c.call(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.name = "Daily"; $0.instructions = "Work report"; $0.selection.instanceID = work.id
            $0.rule = .with { $0.frequency = .daily; $0.hour = 9; $0.timezone = "UTC" }
        }).task
        _ = try await c.call(.providerDelete, VPProviderDeleteRequest.with { $0.instanceID = work.id })
        let schedules = host.context.scheduledTasks
        now.withLock { $0 = Date(timeIntervalSince1970: Double(job.nextRunAtMs) / 1000 + 1) }
        await schedules.evaluateDueTasks()
        let task = try #require(try await schedules.get(id: job.id))
        if let tid = ThreadID(validating: task.threadID) {
            let actual = try #require(try host.context.store.thread(tid))
            #expect(actual.selection.instance.rawValue != personal.id, "work task dispatched under personal")
            #expect(task.selection.instanceID == actual.selection.instance.rawValue)
        }
        #expect(task.status == .paused)
        #expect(task.pauseReason == .agentUnavailable)
        #expect(!driver.openedIDs().contains(try #require(InstanceID(validating: personal.id))))
        await host.shutdown()
    }

    @Test func reviewRemovedInstanceAfterFirstRunNeverSwitchesToFallback() async throws {
        let fixture = try MultiAccountFixture()
        defer { fixture.cleanup() }
        let driver = MultiAccountMockDriver(
            version: fixture.version,
            executablePath: fixture.cliPath,
            script: ReplayScript(turns: [[.message(id: "m1", text: "Work done")]])
        )
        let now = OSAllocatedUnfairLock(initialState: Date())
        var config = VeilHost.Configuration(
            dataDirectory: "\(fixture.directory)/data", socketPath: fixture.socket,
            worktreesRoot: "\(fixture.directory)/worktrees", scratchRoot: "\(fixture.directory)/scratch",
            drivers: [driver], resolveLoginShell: false, appVersion: "test", probeOnStart: false
        )
        config.scheduleClock = { now.withLock { $0 } }
        let host = try await VeilHost.start(config)
        try await host.probeProviders()
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let personal = try #require(try await client.call(.providerList).providers.first { $0.driver == "codex" })
        let personalID = try #require(InstanceID(validating: personal.id))
        let work = try await client.call(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = "codex"; $0.displayName = "Work"
        }).provider
        let job = try await client.call(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.name = "Daily"; $0.instructions = "Work report"; $0.selection.instanceID = work.id
            $0.rule = .with { $0.frequency = .daily; $0.hour = 9; $0.timezone = "UTC" }
        }).task
        let schedules = host.context.scheduledTasks
        now.withLock { $0 = Date(timeIntervalSince1970: Double(job.nextRunAtMs) / 1000 + 1) }
        await schedules.evaluateDueTasks()
        try await waitUntil("first_run_settled", timeout: .seconds(5)) {
            let current = try? await schedules.get(id: job.id)
            return current?.lastRunOutcome == .succeeded && current?.threadID.isEmpty == false
        }
        let ran = try #require(try await schedules.get(id: job.id))
        let linkedThreadID = try #require(ThreadID(validating: ran.threadID))
        _ = try await client.call(.providerDelete, VPProviderDeleteRequest.with { $0.instanceID = work.id })
        try await waitUntil("paused_on_instance_delete", timeout: .seconds(5)) {
            let current = try? await schedules.get(id: job.id)
            return current?.status == .paused && current?.pauseReason == .agentUnavailable
        }
        // Even if the thread was retargeted to personal by deleteInstance, running the task manually must refuse.
        #expect(await host.context.processor.read { $0.threads[linkedThreadID]?.selection.instance } == personalID)
        await #expect(throws: VPRemoteError(code: VPErrorCode.providerNotFound, args: ["instance": work.id])) {
            let _: VPScheduleRunResponse = try await client.call(.scheduleRun, VPScheduleRunRequest.with { $0.taskID = job.id })
        }
        #expect(!driver.openedIDs().contains(personalID))
        await host.shutdown()
    }
}
