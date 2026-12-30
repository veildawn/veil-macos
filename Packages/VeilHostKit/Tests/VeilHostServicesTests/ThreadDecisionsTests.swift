import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProviders
import VeilProtocol
import VeilTransport
@testable import VeilHostServices

@Suite struct ThreadDecisionsTests {
    @Test func requestContainsOnlySignalsAndRejectsUnknownChoice() async throws {
        let context = ThreadDecision(trigger: .user, goal: "review example-private", pendingChildren: 0,
                                     returnedFailure: false, hasChanges: false)
        let answer = try await Jev.decide(context, key: "example") { request in
            #expect(request.url?.absoluteString == "https://api.typesafe.ai/v1/systemone")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer example")
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            #expect(body.contains("review") && body.contains("criteria") && !body.contains("example-private"))
            return (200, Data(#"{"answers":{"next":{"type":"choice","choice":"proceed","confidence":0.85,"probabilities":{"primary":0.01,"split":0.03,"proceed":0.95,"clarify":0.01}}}}"#.utf8))
        }
        #expect(answer.action == .proceed)
        await #expect(throws: URLError.self) {
            try await Jev.decide(context, key: "example") { _ in
                (200, Data(#"{"answers":{"next":{"type":"choice","choice":"approve","confidence":1,"probabilities":{"approve":1}}}}"#.utf8))
            }
        }
    }

    @Test func lowConfidenceFailureAndInvalidationFallBack() async throws {
        let fixture = Fixture()
        try FileManager.default.createDirectory(atPath: fixture.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let store = try EngineStore(path: fixture.directory + "/host.sqlite")
        let context = ThreadDecision(trigger: .user, goal: "review", pendingChildren: 0, returnedFailure: false, hasChanges: false)
        let id = ThreadID.make()
        let vault = InMemorySecretVault()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let decisions = ThreadDecisions(store: store, vault: vault) { _, _ in
            let count = calls.withLock { $0 += 1; return $0 }
            if count == 1 { return .init(action: .proceed, confidence: 0.2) }
            if count == 2 { throw URLError(.timedOut) }
            try await Task.sleep(for: .seconds(10))
            return .init(action: .split, confidence: 1)
        }
        #expect(await decisions.advice(for: id, context: context) { _ in true } == nil)
        #expect(calls.withLock { $0 } == 0)
        let local = try await decisions.update(.with { $0.mode = .local })
        #expect(!local.configured && local.effective == .local)
        let hint = await decisions.advice(for: id, context: context) { _ in true }
        #expect(hint?.contains("Local rule") == true)
        #expect(calls.withLock { $0 } == 0)
        _ = try await decisions.update(.with { $0.mode = .assist; $0.apiKey = "example" })
        #expect(await decisions.advice(for: id, context: context) { _ in true } == nil)
        #expect(await decisions.advice(for: id, context: context) { _ in true } == nil)
        let polls = OSAllocatedUnfairLock(initialState: 0)
        let start = ContinuousClock.now
        let value = await decisions.advice(for: id, context: context) { _ in
            polls.withLock { $0 += 1; return $0 == 1 }
        }
        #expect(value == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(calls.withLock { $0 } == 3)
        _ = try await decisions.update(.with { $0.mode = .primary; $0.apiKey = "" })
        #expect(try vault.listNames().isEmpty)
    }

    @Test func aChangedSettingCancelsAnUnfinishedObservation() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let store = try EngineStore(path: fixture.directory + "/host.sqlite")
        let call = OSAllocatedUnfairLock(initialState: (started: false, finished: false))
        let decisions = ThreadDecisions(store: store, vault: InMemorySecretVault()) { _, _ in
            call.withLock { $0.started = true }
            defer { call.withLock { $0.finished = true } }
            try await Task.sleep(for: .seconds(10))
            return .init(action: .split, confidence: 1)
        }
        _ = try await decisions.update(.with { $0.mode = .observe; $0.apiKey = "example" })
        let context = ThreadDecision(trigger: .user, goal: "Review", pendingChildren: 0, returnedFailure: false, hasChanges: false)
        let deadline = ContinuousClock.now + .seconds(2)
        let value = await decisions.advice(for: .make(), context: context, record: { _, _, _ in
            Issue.record("An obsolete observation was recorded")
        }) { _ in true }
        #expect(value == nil)
        while !call.withLock({ $0.started }) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(call.withLock { $0.started && !$0.finished })
        _ = try await decisions.update(.with { $0.mode = .primary; $0.apiKey = "" })
        while !call.withLock({ $0.finished }) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(call.withLock { $0.finished })
        await decisions.stop()
    }

    @Test(arguments: [VPDecisionMode.observe, .assist])
    func roleFreeThreadRunsThroughHost(mode: VPDecisionMode) async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var config = fixture.configuration()
        let replied = OSAllocatedUnfairLock(initialState: false)
        let provider: ThreadDecisions.Decide = { context, _ in
            #expect(context.trigger == .user)
            // An observation completes only after the provider has answered.
            // Waiting for it on the start lane would make this impossible.
            if mode == .observe {
                while !replied.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            }
            return .init(action: .proceed, confidence: 0.92)
        }
        config.makeDecisions = { ThreadDecisions(store: $0, vault: InMemorySecretVault(), decide: provider) }
        let host = try await VeilHost.start(config)
        do {
            try await host.probeProviders()
            let context = host.context
            let instance = try #require(await context.instanceMap().values.first { $0.driver == "replay" })
            let call = CallContext(commandID: CommandID.make().rawValue, peer: .macApp)
            let profile = VPOrchestratorProfile.with { $0.name = "Example"; $0.primary.instanceID = instance.id.rawValue }
            _ = try await context.handleOrchestratorPut(.with {
                $0.settings.active = profile.name
                $0.settings.presets = [profile]
                $0.settings.defaultMode = .direct
            }, call)
            _ = try await context.decisions.update(.with { $0.mode = mode; $0.apiKey = "example" })
            let created = try await context.handleThreadCreate(.with {
                $0.workMode = .orchestrated
                $0.selection = profile.primary
                $0.initialMessage.text = "Review this example"
            }, call)
            let id = ThreadID(created.threadID)
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            var messages: [EngineStore.ItemWithText] = []
            while ContinuousClock.now < deadline {
                messages = try context.store.items(in: id, before: nil, limit: 30, maxTextBytes: 1024).items
                if messages.contains(where: { $0.item.kind == .assistantMessage && $0.item.status == .completed }) { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let echo = try #require(messages.first { $0.item.kind == .assistantMessage })
            replied.withLock { $0 = true }
            #expect(echo.text.contains("Jev suggestion") == (mode == .assist))
            #expect(messages.first { $0.item.kind == .userMessage }?.text == "Review this example")
            if mode == .observe {
                while ContinuousClock.now < deadline {
                    if try await context.decisions.settings(created.threadID).lastAction == "proceed" { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let turns = try context.store.turns(in: id)
                #expect(turns.first?.decisions?.contains { $0.source == "observe" && $0.action == "proceed" } == true)
            }
            let result = try await context.decisions.settings(created.threadID)
            #expect(result.mode == .inherit && result.effective == mode)
            #expect(result.lastAction == "proceed")
            let override = try await context.decisions.update(.with { $0.threadID = created.threadID; $0.mode = .primary })
            #expect(override.effective == .primary)
            #expect(try await context.decisions.settings("").mode == mode)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test(arguments: [false, true])
    func returnUsesLatestUserGoalAndSkipsWorker(explicit: Bool) async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let worker = ReplayDriver(script: ReplayScript(turns: [[.message(id: "verified", text: "Checked")]]), kind: "worker")
        var arguments = #"{"role":"verify","task":"Check result"}"#
        if explicit {
            // Resolve the persistent instance ID before constructing the replay script.
            let seed = try await fixture.start(others: [worker])
            let target = await seed.context.instanceMap().values.first { $0.driver == "worker" }
            await seed.shutdown()
            let id = try #require(target).id.rawValue
            arguments = #"{"instance_id":"\#(id)","workspace":"shared","task":"Check result"}"#
        }
        let lead = ReplayScript(turns: [
            [.tool(id: "delegate", name: "veil_delegate_task", arguments: arguments)],
            [.message(id: "summary", text: "Done")]
        ])
        var config = fixture.configuration(script: lead, others: [worker])
        let calls = OSAllocatedUnfairLock(initialState: [ThreadDecision]())
        let provider: ThreadDecisions.Decide = { input, _ in
            calls.withLock { $0.append(input) }
            return .init(action: input.trigger == .user ? .primary : .synthesize, confidence: 0.93)
        }
        config.makeDecisions = { ThreadDecisions(store: $0, vault: InMemorySecretVault(), decide: provider) }
        let host = try await VeilHost.start(config)
        do {
            try await host.probeProviders()
            let context = host.context
            let instances = await context.instanceMap().values
            let primary = try #require(instances.first { $0.driver == "replay" })
            let secondary = try #require(instances.first { $0.driver == "worker" })
            let profile = VPOrchestratorProfile.with {
                $0.name = "Example"
                $0.primary.instanceID = primary.id.rawValue
                // Team and pipeline limits cannot interrupt an ordinary role.
                $0.maxTokens = 1
                $0.maxSeconds = 1
                $0.roles = explicit ? [] : [.with {
                    $0.id = "verify"
                    $0.selection.instanceID = secondary.id.rawValue
                    $0.ceiling = .supervised
                    $0.workspace = .shared
                    $0.maxConcurrent = 1
                }]
            }
            _ = try await context.handleOrchestratorPut(.with {
                $0.settings.active = profile.name
                $0.settings.presets = [profile]
                $0.settings.defaultMode = .direct
            }, .init(commandID: CommandID.make().rawValue, peer: .macApp))
            _ = try await context.decisions.update(.with { $0.mode = .assist; $0.apiKey = "example" })
            let created = try await context.handleThreadCreate(.with {
                $0.workMode = .orchestrated
                $0.selection = profile.primary
                $0.initialMessage.text = "只分析，暂时别改"
            }, .init(commandID: CommandID.make().rawValue, peer: .macApp))
            let id = ThreadID(created.threadID)
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            while ContinuousClock.now < deadline {
                let turns = try context.store.turns(in: id)
                if turns.count >= 2 && turns.last?.status.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let recorded = calls.withLock { $0 }
            #expect(recorded.map(\.trigger) == [.user, .child])
            let progress = try await context.threadProgress(created.threadID)
            let child = try #require(progress.children.first)
            let node = try #require(progress.nodes.first)
            #expect(node.depth == 1 && node.thread.id == child.id)
            #expect(!node.turnID.isEmpty && !node.sourceTurnID.isEmpty)
            let job = try #require(try context.store.thread(ThreadID(child.id))?.delegation)
            #expect(job.role.id == (explicit ? "explicit" : "verify"))
            #expect(job.maxTokens == nil && job.maxSeconds == nil)
            #expect(job.returned && job.limitReason == nil)
            #expect(progress.tokens == 3 * 1380)
            let last = try #require(recorded.last)
            #expect(String(decoding: try JSONEncoder().encode(last), as: UTF8.self).contains("analysisOnly"))
            #expect(try await context.decisions.settings(created.threadID).lastAction == "synthesize")
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }
}

extension ThreadDecisionsTests {
    @Test(arguments: ["met", "verified", "stalled", "repeatedFailure"])
    func localGoalLoopNeedsNeitherJevNorRoles(outcome: String) async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let incomplete = #"{"verdict":"incomplete","evidence":"Needs verification","remaining":["Run tests"]}"#
        let met = #"{"verdict":"met","evidence":"Tests passed","remaining":[]}"#
        let success = outcome == "met" || outcome == "verified"
        let rounds = success ? 2 : 3
        let script = ReplayScript(turns: (1...rounds).map { index -> [ReplayScript.Action] in
            var actions: [ReplayScript.Action] = []
            if outcome == "repeatedFailure" {
                actions.append(.command(id: "test", command: "swift test", approval: false, exitCode: 1, output: "Failed"))
            }
            let done = success && index == rounds
            if done && outcome == "verified" {
                actions.append(.command(id: "check", command: "make acceptance", approval: false, exitCode: 0, output: "OK"))
            }
            actions.append(.tool(id: "report", name: "veil_goal_report", arguments: done ? met : incomplete))
            return actions
        })
        var config = fixture.configuration(script: script)
        config.makeDecisions = {
            ThreadDecisions(store: $0, vault: InMemorySecretVault()) { _, _ in
                Issue.record("Unexpected external decision")
                throw CancellationError()
            }
        }
        let host = try await VeilHost.start(config)
        do {
            try await host.probeProviders()
            let context = host.context
            let (server, app) = InMemoryTransport.pair()
            host.serve(server)
            let client = VPClient(transport: app)
            defer { client.close() }
            _ = try await client.handshake(kind: .macApp, appVersion: "test")
            let defaults = try await client.call(.decisionGet, VPDecisionScope())
            #expect(defaults.effective == .primary && !defaults.configured)
            let mode: VPDecisionMode = outcome == "verified" ? .local : .primary
            _ = try await client.call(.decisionPut, .with { $0.mode = mode })
            let providers = try await client.call(.providerList)
            let instance = try #require(providers.providers.first { $0.driver == "replay" })
            let profile = VPOrchestratorProfile.with { $0.name = "Example"; $0.primary.instanceID = instance.id }
            _ = try await client.call(.orchestratorPut, .with {
                $0.settings.active = profile.name
                $0.settings.presets = [profile]
                $0.settings.defaultMode = .direct
            })
            let created = try await client.call(.threadCreate, .with {
                $0.workMode = .orchestrated
                $0.selection = profile.primary
            })
            let id = ThreadID(created.threadID)
            let scope = VPDecisionScope.with { $0.threadID = created.threadID }
            _ = try await client.call(.threadPolicyPut, .with {
                $0.threadID = created.threadID
                $0.policy.continuations = 5
                $0.policy.acceptance = "Tests pass"
                if outcome == "verified" { $0.policy.requiredCheck = "make acceptance" }
            })
            _ = try await client.call(.turnSend, .with {
                $0.threadID = created.threadID
                $0.message.text = "Check this example"
            })
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            var result = try await client.call(.threadProgressGet, .with { $0.threadID = scope.threadID })
            while ContinuousClock.now < deadline && !["met", "verified", "unverified", "blocked", "stalled", "repeatedFailure"].contains(result.phase) {
                try await Task.sleep(for: .milliseconds(25))
                result = try await client.call(.threadProgressGet, .with { $0.threadID = scope.threadID })
            }
            let calls = try context.store.items(in: id, before: nil, limit: 16, maxTextBytes: 512).items.compactMap { $0.item.toolCall }
            #expect(calls.filter { $0.tool == "veil_goal_report" }.count == rounds)
            #expect(result.phase == outcome)
            #expect(result.continuations == UInt32(rounds - 1))
            #expect(result.tokens == UInt64(rounds * 1380))
            #expect(result.history.first?.action == outcome)
            if outcome == "verified" {
                #expect(result.checkPassed)
                #expect(result.history.filter { $0.source == "rules" }.count == rounds)
            }
            if success {
                #expect(result.evidence == "Tests passed")
                #expect(result.history.filter { $0.source == "agent" }.map(\.action) == ["met", "incomplete"])
            } else {
                let items = try context.store.items(in: id, before: nil, limit: 30, maxTextBytes: 512).items
                #expect(items.filter { $0.item.notice?.code == "orchestration." + outcome }.count == 1)
            }
            #expect(try await client.call(.decisionGet, scope).effective == mode)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }
}
