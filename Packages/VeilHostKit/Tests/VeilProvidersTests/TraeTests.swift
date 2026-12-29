import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
import VeilToolchain
@testable import VeilProviders

@Suite struct TraeTests {
    let driver = TraeDriver()

    @Test func nativeCapabilitiesAndAccountIsolation() throws {
        let manifest = try #require(ProviderManifest.entry(for: driver.kind))
        #expect(manifest.executable == "traecli")
        #expect(manifest.loginVariants?["personal"]?.contains("--personal") == true)
        let enterprise = try #require(SetupPlanner.login(manifest, target: "enterprise", installFirst: true))
        #expect(enterprise.steps.map(\.action) == [.install, .login])
        #expect(enterprise.steps.last?.arguments == ["login", "--enterprise", "-c", "cli_auth_credentials_store=file"])
        #expect(SetupPlanner.login(manifest, target: "unknown") == nil)
        #expect(SetupPlanner.configure(manifest)?.steps.first?.arguments == ["--no-daemon", "-c", "cli_auth_credentials_store=file"])
        let caps = driver.declaredCapabilities
        #expect(caps.accountLoginTargets.keys.sorted() == ["enterprise", "personal"])
        #expect(caps.apiKeyEnvVar == nil && caps.cloudProviders == nil)
        #expect(caps.modeSupport == CodexDriver.capabilities.modeSupport)
        #expect(caps.supervisedReadOnly == true && caps.resume && caps.steer && caps.compaction && caps.rollback)
        #expect(caps.imageInput && caps.modelSwitchInSession && caps.nativeSubagents && caps.structuredSkillInput == true)
        #expect(caps.usageReporting && caps.accountUsage && caps.mcp == .http && caps.systemInstructions)
        #expect(driver.descriptor.sharesSessionProcess && driver.descriptor.supportsPassiveLoginCheck)
        #expect(TraeDriver.isolation.supports("0.226.0"))
        #expect(!TraeDriver.isolation.supports("0.225.0"))
        #expect(!AppServerAgent.trae.hasNoCredentials(["CODEX_HOME": "/tmp", "VEIL_AGENT_INSTANCE": "pin_trae"]))
        #expect(AppServerAgent.trae.requiresAuth(["requiresAuth": true, "requiresOpenaiAuth": false]) == true)
        #expect(throws: ProviderFailure.self) {
            try AppServerAgent.trae.validateHome(["traeHome": "/external"], expected: "/private/instance")
        }
        #expect(TraeMapping.needsLogin(.init(code: -32600, message: "No Trae auth token available for Trae model fetch")))
    }

    @Test func mapsNativeIdentityPlansAndQuota() throws {
        let personal = try #require(TraeMapping.account(["account": ["type": "trae", "accountKind": "personal",
                                                                     "displayName": "Demo", "userId": "secret-id"]],
            limits: ["personalPlan": ["type": "active", "remainingPercent": 73, "endsAt": 2_000_000_000]]))
        #expect(personal.accountName == "Demo")
        #expect(personal.layout == .cadenceArcs)
        #expect(personal.usage.first?.usedPercent == 27)
        #expect(personal.usage.first?.resetsAt == Date(timeIntervalSince1970: 2_000_000_000))
        #expect(personal.redactedForStorage().accountName == nil)
        var record = InstanceRecord(id: .make(), driver: driver.kind, authMode: .vendorCLI,
                                    state: .ready, capabilities: driver.declaredCapabilities, models: [])
        record.account = personal.redactedForStorage()
        #expect(record.hasAccountPlan("personal"))
        #expect(!record.hasAccountPlan("enterprise"))
        let enterprise = try #require(TraeMapping.account(["account": ["type": "trae", "accountKind": "enterprise"]],
            limits: ["agentPlan": ["currentPeriod": ["used": .double(2.5), "quota": 10, "resetsAt": 2_000_000_000], "addonRemainingAfp": .double(1.5)]]))
        #expect(enterprise.usage.first?.usedPercent == 25)
        #expect(enterprise.credits?.amount == "1.5")
        #expect(enterprise.layout == .cadenceArcs)
        record.account = enterprise
        #expect(record.hasAccountPlan("enterprise"))
        #expect(!record.hasAccountPlan("personal"))
    }

    @Test func creditsWithoutSubscriptionRemainVisible() throws {
        let read: JSONValue = ["account": ["type": "trae", "accountKind": "personal"]]
        let snapshot: JSONValue = ["limitId": "trae_personal", "primary": .null, "secondary": .null,
                                   "credits": ["balance": "500", "unlimited": false, "hasCredits": true]]
        let limits: JSONValue = ["personalPlan": ["type": "noActiveSubscription"], "agentPlan": .null,
                                 "rateLimits": snapshot, "rateLimitsByLimitId": ["trae_personal": snapshot]]
        let account = try #require(TraeMapping.account(read, limits: limits))
        #expect(account.kind == "trae_personal")
        #expect(account.plan == "no_active_subscription")
        #expect(account.usage.isEmpty)
        #expect(account.credits?.amount == "500")
        #expect(account.layout == .creditVault)

        let empty = try #require(TraeMapping.account(read, limits: ["rateLimitsByLimitId": [
            "trae_personal": ["credits": ["balance": "0", "unlimited": false, "hasCredits": false]]]]))
        #expect(empty.credits?.amount == "0")
        #expect(empty.layout == .creditVault)
        #expect(empty.plan == nil)
        #expect(TraeMapping.account(read, limits: nil)?.credits == nil)
    }

    @Test func creditsAndWindowsCanComeFromDifferentSnapshots() throws {
        let read: JSONValue = ["account": ["type": "trae", "accountKind": "personal"]]
        let window: JSONValue = ["primary": ["usedPercent": 25, "windowDurationMins": 60]]
        let limits: JSONValue = ["rateLimits": window, "rateLimitsByLimitId": [
            "default": window, "trae_personal": ["credits": ["balance": "9.5", "unlimited": false, "hasCredits": true]]]]
        let account = try #require(TraeMapping.account(read, limits: limits))
        #expect(account.layout == .cadenceArcs)
        #expect(account.usage.map(\.usedPercent) == [25])
        #expect(account.credits?.amount == "9.5")
        #expect(account.plan == nil)
    }

    @Test func mapsTraeCatalogAndFailure() throws {
        let value: JSONValue = ["model": "target", "id": "catalog-id", "modelProviderId": "team",
                                "supportedReasoningEfforts": [["reasoningEffort": "high"]], "defaultReasoningEffort": "high"]
        let model = try #require(TraeMapping.model(value))
        #expect(model.id == "target" && model.providerID == "team")
        #expect(model.efforts == ["high"] && model.effortOptionsKnown)
        #expect(TraeMapping.model(["id": "blocked", "businessMetadata": ["access": ["assessment": ["type": "blocked"]]]]) == nil)
        let turn: JSONValue = ["status": "failed", "error": ["traeErrorInfo": "unauthorized"]]
        let instance = InstanceID.make()
        let depleted: JSONValue = ["status": "failed", "error": ["traeErrorInfo": "agentPlanQuotaExceeded"]]
        #expect(CodexMapping.outcome(depleted, instance: instance, agent: .trae) == .quotaExhausted(resetAt: nil))
        #expect(CodexMapping.outcome(turn, instance: instance, agent: .trae) == .failed(
            DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "trae"], recovery: [.runSetup(instance: instance, driver: "trae")])))
    }

    @Test func boundProviderNeverSharesNativeCredentials() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let runtime = home.appendingPathComponent("cli")
        try fm.createDirectory(at: runtime, withIntermediateDirectories: true)
        let provider = try await ModelProviderBinding.prepare(id: "veil-test", config: .init(
            baseURL: "https://example.org/v1", api: "openai-responses", manualModelIDs: ["example"]),
            key: "fixture-secret", manualOnly: true, driver: "trae")
        var env = ["VEIL_AGENT_INSTANCE": "pin_trae", "TRAE_HOME": home.path, "TRAECLI_HOME": runtime.path,
                   provider.variable: "fixture-secret"]
        try ModelProviderBinding.inject([provider], into: &env, driver: "trae")
        let launch = try CodexLaunch(env, agent: .trae)
        #expect(launch.arguments.starts(with: ["app-server", "-c", "cli_auth_credentials_store=file"]))
        #expect(!launch.arguments.joined().contains("fixture-secret"))
        #expect(launch.environment[provider.variable] == "fixture-secret")
        #expect(launch.environment[ModelProviderBinding.catalogVariable] == nil)
        for folder in [home, runtime] {
            let file = folder.appendingPathComponent("auth.json")
            try Data("{}".utf8).write(to: file)
            #expect(throws: ProviderFailure.self) { try CodexLaunch(env, agent: .trae) }
            try fm.removeItem(at: file)
        }
    }

    @Test func resumeAndSwitchSendMatchingProvidersAndChargeOnlyNewTokens() async throws {
        let fake = FakeCodexServer(catalog: [
            ["model": "a", "modelProviderId": "first", "isDefault": true],
            ["model": "b", "modelProviderId": "second"]
        ])
        defer { fake.finish() }
        let previous: JSONValue = ["total": ["inputTokens": 130, "outputTokens": 7]]
        let rpc = JSONRPCConnection(input: fake.toClient, writer: { line in
            guard let message = try? JSONValue.parse(line.dropLast()), let id = message["id"],
                  let method = message["method"]?.string, ["thread/resume", "turn/start"].contains(method) else {
                return fake.receive(line)
            }
            fake.received.withLock { $0.append(message) }
            let result: JSONValue = method == "thread/resume"
                ? ["thread": ["id": "th-1"], "model": "b", "tokenUsage": previous] : ["turn": ["id": "next"]]
            fake.send(["id": id, "result": result])
            return true
        })
        let instance = InstanceID.make()
        let server = CodexAppServer(rpc: rpc, process: nil, instanceID: instance, observer: nil, agent: .trae)
        try await server.initialize()
        let session = try await server.openThread(.init(threadID: .make(), sessionID: .make(), instanceID: instance,
            workspacePath: "/w", selection: .init(instance: instance, model: "b"), runtimeMode: .supervised,
            resumeNativeSessionID: "th-1", environment: [:]))
        let item = ItemID.make()
        try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: item, text: "next")],
                                          selection: .init(instance: instance, model: "a"), runtimeMode: .supervised))
        try await session.steer(.init(itemID: .make(), text: "follow-up"))
        let messages = fake.received.withLock { $0 }
        let start = try #require(messages.first { $0["method"] == "turn/start" }?["params"])
        #expect(messages.first { $0["method"] == "thread/resume" }?["params"]?["modelProvider"] == "second")
        #expect(start["modelProvider"] == "first")
        #expect(start["userMessageId"]?.string == item.rawValue)
        #expect(start["clientUserMessageId"] == nil)
        #expect(messages.first { $0["method"] == "turn/steer" }?["params"]?["clientUserMessageId"] == nil)
        session.handle(notification: "thread/tokenUsage/updated", params: ["turnId": "next", "tokenUsage": previous])
        session.handle(notification: "thread/tokenUsage/updated", params: ["turnId": "next",
            "tokenUsage": ["total": ["inputTokens": 260, "outputTokens": 14]]])
        await session.close()
        var usage: Usage?
        for await event in session.events {
            if case let .usageUpdated(value) = event.event { usage = value }
        }
        #expect(usage?.inputTokens == 130 && usage?.outputTokens == 7)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_TRAE_CLI"] != nil), .timeLimit(.minutes(2)))
    func nativeCLIWithLocalModel() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["VEIL_TEST_TRAE_CLI"])
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("veil-trae-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home"), workspace = root.appendingPathComponent("project")
        let config = home.appendingPathComponent(".trae"), runtime = config.appendingPathComponent("cli")
        let skill = config.appendingPathComponent("skills/veil-check")
        for dir in [runtime, skill, workspace] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try "---\nname: veil-check\ndescription: Isolated check\n---\nHello".write(to: skill.appendingPathComponent("SKILL.md"),
                                                                                atomically: true, encoding: .utf8)
        let instance = InstanceID.make()
        var env = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path, "TMPDIR": home.path + "/",
                   "VEIL_AGENT_INSTANCE": instance.rawValue, "TRAE_HOME": config.path, "TRAECLI_HOME": runtime.path]
        let loggedOut = await driver.probe(.init(instanceID: instance, environment: env, executablePath: path))
        #expect(loggedOut.state == .notLoggedIn)
        #expect(loggedOut.capabilities.supportsCustomModelProviders == true)
        let bodies = OSAllocatedUnfairLock(initialState: [String]())
        let listed = OSAllocatedUnfairLock(initialState: false)
        let mock = try LoopbackHTTPServer { req in
            if req.path == "/mcp" {
                guard req.method == "POST" else { return .text(405, "") }
                guard req.headers["authorization"] == "Bearer test-only",
                      let message = try? JSONValue.parse(req.body) else { return .text(401, "") }
                guard let id = message["id"] else { return .text(202, "") }
                let result: JSONValue
                switch message["method"]?.string {
                case "initialize":
                    result = ["protocolVersion": message["params"]?["protocolVersion"] ?? "2025-03-26",
                              "capabilities": ["tools": [:]], "serverInfo": ["name": "fixture", "version": "1.0.0"]]
                case "tools/list":
                    listed.withLock { $0 = true }
                    result = ["tools": []]
                default: result = [:]
                }
                let reply: JSONValue = ["jsonrpc": "2.0", "id": id, "result": result]
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: (try? reply.serialized()) ?? Data())
            }
            guard req.path == "/v1/responses" else { return .text(404, "") }
            bodies.withLock { $0.append(String(decoding: req.body, as: UTF8.self)) }
            return .text(200, #"""
            event: response.created
            data: {"type":"response.created","response":{"id":"resp_fixture","status":"in_progress","output":[]}}

            event: response.output_item.added
            data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","role":"assistant","id":"msg_fixture","content":[]}}

            event: response.output_text.delta
            data: {"type":"response.output_text.delta","item_id":"msg_fixture","output_index":0,"content_index":0,"delta":"Hello"}

            event: response.output_item.done
            data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","role":"assistant","id":"msg_fixture","content":[{"type":"output_text","text":"Hello","annotations":[]}]}}

            event: response.completed
            data: {"type":"response.completed","response":{"id":"resp_fixture","status":"completed","output":[],"usage":{"input_tokens":130,"output_tokens":7,"total_tokens":137}}}
            """# + "\n\n", type: "text/event-stream")
        }
        defer { mock.stop() }
        let url = "http://127.0.0.1:\(mock.port)"
        let provider = try await ModelProviderBinding.prepare(id: "veil-test", config: .init(
            baseURL: url + "/v1", api: "openai-responses", manualModelIDs: ["model-a", "model-b"]),
            key: "", manualOnly: true, driver: driver.kind)
        try ModelProviderBinding.inject([provider], into: &env, driver: driver.kind)
        let result = await driver.probe(.init(instanceID: instance, environment: env, executablePath: path))
        #expect(result.state == .ready)
        #expect(result.models.map(\.id) == ["model-a", "model-b"])
        #expect(!result.capabilities.accountUsage && result.capabilities.accountLoginTargets.isEmpty)
        #expect(result.slashCommands.contains { $0.name == "veil-check" })
        let selection = ModelSelection(instance: instance, model: "model-a")
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: workspace.path,
                                     selection: selection, runtimeMode: .supervised, environment: env, executablePath: path)
        request.externalMCP = [.init(name: "fixture", transport: .http(url: url + "/mcp", headers: ["Authorization": "Bearer test-only"]))]
        func ask(_ session: any ProviderSession, _ prompt: String, model: String, mode: RuntimeMode) async throws -> String {
            let timeout = Task {
                try await Task.sleep(for: .seconds(30))
                await session.close()
            }
            defer { timeout.cancel() }
            try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: prompt)],
                                               selection: .init(instance: instance, model: model), runtimeMode: mode))
            var turnID: String?, text = "", usages: [Usage] = []
            for await event in session.events {
                switch event.event {
                case let .turnStarted(id): turnID = id
                case let .textDelta(_, .assistantMessage, chunk): text += chunk
                case let .usageUpdated(usage): usages.append(usage)
                case let .turnCompleted(outcome):
                    #expect(outcome == .completed)
                    #expect(text == "Hello")
                    #expect(usages.last?.inputTokens == 130)
                    #expect(usages.last?.outputTokens == 7)
                    return try #require(turnID)
                default: continue
                }
            }
            throw CancellationError()
        }
        var session = try await driver.openSession(request)
        do {
            var events = session.events.makeAsyncIterator()
            let ready = await events.next()
            guard case let .sessionReady(nativeID)? = ready?.event else { throw CancellationError() }
            _ = try await ask(session, "retain-111", model: "model-a", mode: .supervised)
            let second = try await ask(session, "discard-222", model: "model-b", mode: .autoAcceptEdits)
            _ = try await session.rollback(.init(nativeTurnID: second, turns: 1))
            await session.close()
            await driver.closeInstance(instance)
            request.sessionID = .make()
            request.resumeNativeSessionID = nativeID
            session = try await driver.openSession(request)
            _ = try await ask(session, "replace-333", model: "model-a", mode: .auto)
            let requests = bodies.withLock { $0 }
            #expect(requests.contains { $0.contains("discard-222") && $0.contains("model-b") })
            let resumed = try #require(requests.last { $0.contains("replace-333") })
            #expect(resumed.contains("retain-111"))
            #expect(!resumed.contains("discard-222"))
            #expect(listed.withLock { $0 })
            // Also resume without a preceding rollback. Neither resume may
            // charge any of the previous requests to this new turn.
            await session.close()
            await driver.closeInstance(instance)
            request.sessionID = .make()
            session = try await driver.openSession(request)
            _ = try await ask(session, "after-444", model: "model-a", mode: .fullAccess)
            let last = try #require(bodies.withLock { $0.last { $0.contains("after-444") } })
            #expect(last.contains("replace-333") && !last.contains("discard-222"))
        } catch {
            await session.close()
            await driver.closeInstance(instance)
            throw error
        }
        await session.close()
        await driver.closeInstance(instance)
    }
}
