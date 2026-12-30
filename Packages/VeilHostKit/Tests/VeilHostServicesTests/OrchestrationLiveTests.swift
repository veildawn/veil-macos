import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilTransport
@testable import VeilHostServices

// An explicitly selected vendor CLI login. Everything else, including Veil's
// database, MCP tokens, settings and workspaces, belongs to a disposable host.
private struct LiveOrchestrationDriver: ProviderDriver {
    let driver = CodexDriver()
    let loginHome: String
    var kind: String { driver.kind }
    var descriptor: DriverDescriptor { driver.descriptor }
    var declaredCapabilities: Capabilities { driver.declaredCapabilities }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        var isolated = context
        isolated.environment["CODEX_HOME"] = loginHome
        return await driver.probe(isolated)
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        guard request.runtimeMode == .supervised, request.traceDirectory == nil else { throw CancellationError() }
        var isolated = request
        isolated.environment["CODEX_HOME"] = loginHome
        return try await driver.openSession(isolated)
    }

    func closeInstance(_ instanceID: InstanceID) async {
        await driver.closeInstance(instanceID)
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["VEIL_ORCHESTRATION_LIVE"] == "1"))
struct OrchestrationLiveTests {
    private enum Scenario { case parallel, acceptance, dependency }

    @Test func supervisedRoundTrip() async throws { try await run(.parallel) }
    @Test func supervisedAcceptance() async throws { try await run(.acceptance) }
    @Test func supervisedDependency() async throws { try await run(.dependency) }

    private func run(_ scenario: Scenario) async throws {
        let check = scenario == .acceptance ? "printf VEIL_CHECK_OK" : nil
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let id = try #require(InstanceID(validating: ProcessInfo.processInfo.environment["VEIL_CODEX_INSTANCE"] ?? ""))
        let paths = AgentEnvironment(data: URL(fileURLWithPath: LocalEndpoint.dataDirectory), base: { [:] })
        let home = paths.home(id).appendingPathComponent(".codex", isDirectory: true)
        try #require(FileManager.default.fileExists(atPath: home.path))
        try #require(home.resolvingSymlinksInPath().path == home.path)
        var config = fixture.configuration()
        config.drivers = [LiveOrchestrationDriver(loginHome: home.path)]
        config.makeDecisions = { ThreadDecisions(store: $0, vault: InMemorySecretVault()) }
        config.secretVault = InMemorySecretVault()
        config.apiKeyVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        let host = try await VeilHost.start(config)
        do {
            try await host.probeProviders()
            let context = host.context
            let instance = try #require(await context.instanceMap().values.first { $0.driver == "codex" })
            try #require(instance.state == .ready)
            let profile = VPOrchestratorProfile.with {
                $0.name = "round-trip"
                $0.primary.instanceID = instance.id.rawValue
                $0.maxFanout = 2
                $0.maxDepth = 1
                if let model = instance.models.first(where: { $0.isDefault }) {
                    $0.primary.model = model.id
                    if model.efforts.contains("low") { $0.primary.options[VPSelectionOption.effort] = "low" }
                }
            }
            _ = try await context.handleOrchestratorPut(.with {
                $0.settings.active = profile.name
                $0.settings.presets = [profile]
                $0.settings.defaultMode = .direct
            }, .init(commandID: CommandID.make().rawValue, peer: .macApp))
            let started = ContinuousClock.now
            let created = try await context.handleThreadCreate(.with {
                $0.workMode = .orchestrated
                $0.selection = profile.primary
                $0.runtimeMode = .supervised
                if let check {
                    $0.initialPolicy.requiredCheck = check
                    $0.initialMessage.text = """
                        Synthetic verification only. Run exactly one command in the current working directory: \(check)
                        Do not read or change files, use external services, delegate, or run additional commands.
                        If it prints VEIL_CHECK_OK and succeeds, call veil_goal_report with evidence and reply OK.
                        """
                    return
                }
                $0.initialPolicy.parallelism = 2
                guard scenario == .parallel else { return }
                $0.initialMessage.text = """
                    This is a synthetic orchestration test. Do not use files, commands, native agents, or external tools.
                    Use Veil's veil_delegate_task exactly twice, with the current instance_id and workspace readOnly.
                    Ask one worker to return only the result of 47+16 and the other only the result of 6*9. No tools for workers.
                    Dispatch both independently before ending your turn. Do not poll or repeat assignments.
                    Once BOTH return, call veil_goal_report with both results as evidence and answer SUM=<their sum>.
                    """
            }, .init(commandID: CommandID.make().rawValue, peer: .macApp))
            let root = ThreadID(created.threadID)
            if scenario == .dependency {
                let deadline = ContinuousClock.now + .seconds(5)
                while try context.store.thread(root)?.workspace.path == nil && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let path = try #require(try context.store.thread(root)?.workspace.path)
                let scratch = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                let directory = URL(fileURLWithPath: fixture.directory).resolvingSymlinksInPath()
                try #require(scratch.path.hasPrefix(directory.path + "/"))
                try "include 37\nvoid 900\ninclude 14\ninclude 27\n".write(
                    to: scratch.appendingPathComponent("orders.txt"), atomically: true, encoding: .utf8)
                try "subtract 15\n".write(to: scratch.appendingPathComponent("adjustment.txt"), atomically: true, encoding: .utf8)
                let message = MessageInput(text: """
                    Synthetic test. Call veil_delegate_task twice using this instance and workspace readOnly in this turn.
                    First worker runs only cat orders.txt and reports SUBTOTAL, the sum of rows marked include.
                    Second worker must have depends_on containing the first thread_id. Ask it to run only cat adjustment.txt,
                    apply the adjustment to the first worker's subtotal from the reference and report NET.
                    End your turn after both dispatches. No polling, repeats, changes, other tools, or commands by you.
                    When both results arrive call veil_goal_report with both numbers as evidence. Answer NET=<number>.
                    """)
                try await context.processor.submit(.sendMessage(threadID: root, message: message, delivery: .queue, route: nil), origin: .local)
            }
            var latest = ""
            while ContinuousClock.now - started < .seconds(90) {
                let progress = try await context.threadProgress(created.threadID, historyLimit: 0)
                let turns = try context.store.turns(in: root)
                let requests = await context.processor.read { $0.openRequests(presentedIn: root) }
                let state = "\(progress.phase) \(turns.count) \(progress.children.count) \(turns.last?.status.rawValue ?? "-")"
                if state != latest {
                    print("LIVE", ContinuousClock.now - started, state, turns.last?.error?.code ?? "")
                    latest = state
                }
                for request in requests {
                    try #require(request.threadID == root)
                    if let check, request.kind == .commandApproval {
                        let cwd = try context.store.thread(root)?.workspace.path
                        let allowed = [check, "/bin/zsh -lc '\(check)'", "/bin/bash -lc '\(check)'", "/bin/sh -c '\(check)'"]
                        let matches = allowed.contains(request.command ?? "")
                        let here = cwd != nil && request.cwd == cwd
                        print("LIVE fixed command approval", matches, "in scratch", here)
                        try #require(matches && here)
                        try await context.processor.submit(.respondToRequest(requestID: request.id, decision: .init(kind: .accept)), origin: .local)
                        continue
                    }
                    let tools = await context.processor.read { state in
                        state.items.values.filter { $0.threadID == root && $0.status == .inProgress && $0.turnID == request.turnID }
                            .compactMap(\.toolCall)
                    }
                    try #require(request.kind == .mcpElicitation && request.builtinVeilMCP)
                    let expected = tools.allSatisfy { tool in
                        guard tool.server == "veil" else { return false }
                        if tool.tool == "veil_goal_report" { return true }
                        guard check == nil, tool.tool == "veil_delegate_task", let raw = tool.argumentsSummary,
                              let args = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
                        else { return false }
                        return args["workspace"] as? String == "readOnly" && args["instance_id"] as? String == instance.id.rawValue
                    }
                    try #require(!tools.isEmpty && expected)
                    try await context.processor.submit(.respondToRequest(requestID: request.id, decision: .init(kind: .accept)), origin: .local)
                }
                if turns.count > 4 || ["blocked", "met", "verified", "incomplete", "stopped", "unverified"].contains(progress.phase) { break }
                try await Task.sleep(for: .milliseconds(150))
            }
            let result = try await context.threadProgress(created.threadID)
            let turns = try context.store.turns(in: root)
            let items = try context.store.items(in: root, before: nil, limit: 64, maxTextBytes: 512).items
            if let check {
                let commands = items.compactMap(\.item.command)
                let command = try #require(commands.first)
                let form = command.command == check ? "exact" : command.command.contains(check) ? "wrapped" : "other"
                print("LIVE acceptance", result.phase, "form", form, "shell", command.command.hasPrefix("/bin/zsh -lc "),
                      "singleQuoted", command.command.hasSuffix("'\(check)'"), "exit", command.exitCode ?? -1)
                #expect(commands.count == 1 && command.exitCode == 0)
                #expect(result.phase == "verified" && result.checkPassed)
                #expect(result.policy.requiredCheck == check && result.requiredCheckStatus == "passed")
                #expect(items.contains { $0.item.id.rawValue == result.requiredCheckItemID && $0.item.command != nil })
                #expect(result.history.contains { $0.itemID == result.requiredCheckItemID && $0.action == "checkPassed" })
                #expect(turns.count == 1 && result.children.isEmpty)
                await host.shutdown()
                return
            }
            let answer = items.last(where: { $0.item.kind == .assistantMessage })?.text ?? ""
            let workers = try result.nodes.compactMap { try context.store.lastTurn(in: ThreadID($0.thread.id)) }
            let starts = workers.compactMap(\.startedAt), finishes = workers.compactMap(\.completedAt)
            let overlap = starts.count == 2 && finishes.count == 2 && (starts.max() ?? .distantFuture) < (finishes.min() ?? .distantPast)
            let expected = scenario == .parallel ? "SUM=117" : "NET=63"
            print("LIVE summary", result.phase, "primary", turns.count, "workers", workers.count, "overlap", overlap,
                  "tokens", result.tokens, "check", answer.contains(expected), "tools", items.compactMap(\.item.toolCall?.tool))
            #expect(result.phase == "met" && result.policy.parallelism == 2)
            #expect(result.nodes.allSatisfy { $0.outcome == "completed" && !$0.reopened })
            try #require(workers.count == 2)
            #expect(turns.count == 2 && overlap == (scenario == .parallel))
            #expect(workers.allSatisfy { $0.status == .completed && $0.role?.readOnly == true })
            #expect(result.evidence.contains("63") && result.evidence.contains(scenario == .parallel ? "54" : "78"))
            #expect(answer.contains(expected))
            if scenario == .dependency {
                #expect(result.nodes[1].dependsOn == [result.nodes[0].thread.id])
                for worker in workers {
                    let items = try context.store.items(in: worker.threadID, before: nil, limit: 32, maxTextBytes: 256).items
                    let denials = await context.processor.read { state in
                        state.requests.values.filter { $0.turnID == worker.id && $0.resolution?.decision.kind == .decline }
                            .map { $0.kind.rawValue }
                    }
                    print("LIVE worker", worker.status.rawValue, worker.error?.code ?? "-", "started", worker.startedAt != nil,
                          "declined", denials, "events", items.map { $0.item.kind.rawValue + "." + $0.item.status.rawValue },
                          "exits", items.compactMap(\.item.command?.exitCode))
                    #expect(items.compactMap(\.item.command).contains { $0.exitCode == 0 })
                }
            }
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }
}
