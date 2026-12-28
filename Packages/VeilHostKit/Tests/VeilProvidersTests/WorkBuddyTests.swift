import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
import VeilToolchain
@testable import VeilProviders

@Suite struct WorkBuddyTests {
    private let driver = ACPDriver(.workbuddy)

    @Test func notificationAliasesStayWithTheirDeclaringProfile() {
        for profile in [ACPProfile.grok, .workbuddy, .kiro, .antigravity, .devin, .kimi, .dsh] {
            #expect(profile.extensions.acceptsSessionUpdate("session/update"))
            #expect(profile.extensions.acceptsSessionUpdate("_x.ai/session_notification") == (profile.kind == "grok"))
            #expect(!profile.extensions.acceptsSessionUpdate("_unknown/session_notification"))
        }
    }

    @Test func standaloneCLIAndIsolationContract() throws {
        let profile = driver.profile
        let entry = try #require(ProviderManifest.entry(for: profile.kind))
        #expect(entry.installCommand == "npm install -g @tencent-ai/codebuddy-code@latest")
        #expect(entry.executable == "codebuddy")
        #expect(profile.arguments == ["--acp", "--strict-mcp-config", "--setting-sources", "user"])
        #expect(driver.descriptor.requiresSessionForLogin)
        #expect(!driver.descriptor.supportsPassiveLoginCheck)
        let caps = profile.capabilities
        #expect(caps.loginTargetKind == .region)
        #expect(caps.apiKeyEnvVar == "CODEBUDDY_API_KEY")
        #expect(caps.resume && caps.compaction && caps.modelSwitchInSession && caps.imageInput)
        #expect(!caps.steer && !caps.rollback && !caps.accountUsage)
        #expect(caps.permissionModes == Set(RuntimeMode.allCases))
        #expect(caps.modeSupport[.supervised]?.nativeID == "default")
        #expect(caps.modeSupport[.autoAcceptEdits]?.nativeID == "acceptEdits")
        #expect(caps.modeSupport[.auto]?.nativeID == "auto")
        #expect(caps.modeSupport[.fullAccess]?.nativeID == "fullAccess")
        #expect(profile.approvesEverything.isEmpty)
        for target in caps.accountLoginTargets.keys {
            let login = try #require(SetupPlanner.login(entry, target: target)?.steps.first)
            #expect(login.arguments == profile.arguments)
            #expect(!login.acceptsTerminalInput && !login.viaShell)
        }
        #expect(SetupPlanner.login(entry, target: "internal --other") == nil)
    }

    @Test(arguments: ["mainland-cn", "global", ""])
    func loginOnlyUsesAnAdvertisedMethod(_ target: String) async throws {
        let login = try #require(driver.profile.browserLogin)
        let method = try login.method(for: target)
        #expect(method == (target == "global" ? "external" : "internal"))
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "authMethods": [["id": "internal"], ["id": "external"]]],
            "authenticate": ["_meta": ["private": "ignored"]],
        ])
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: server.receive, includeVersion: true)
        try await driver.authenticate(rpc: rpc, method: method)
        let requests = server.requests.withLock { $0 }
        #expect(requests.compactMap { $0["method"]?.string } == ["initialize", "authenticate"])
        #expect(requests.last?["params"] == ["methodId": .string(method)])
        #expect(requests.first?["params"]?["protocolVersion"] == 1)
    }

    @Test func noFallbackOrImplicitBrowserLogin() async throws {
        let server = ScriptedACPServer(answers: ["initialize": ["authMethods": [["id": "external"]]]])
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: server.receive, includeVersion: true)
        await #expect(throws: ProviderFailure.self) { try await driver.authenticate(rpc: rpc, method: "internal") }
        #expect(await !ACPSession.authenticateIfNeeded(rpc: rpc, profile: .workbuddy,
                                                       initialize: ["authMethods": [["id": "cached_token"]]],
                                                       environment: [:], onAuthError: true))
        #expect(server.requests.withLock { $0.count } == 1)
        let id = InstanceID.make()
        var request = SetupLaunchRequest(kind: .login, instanceID: id, executable: "/test/codebuddy",
                                         arguments: driver.profile.arguments, environment: ["HOME": "/tmp"],
                                         executableOverride: nil, versionArguments: ["--version"], isolated: false)
        #expect(throws: DomainError.self) { _ = try driver.prepareSetupLaunch(request) }
        request.isolated = true
        request.environment["VEIL_AGENT_INSTANCE"] = id.rawValue
        request.environment["CODEBUDDY_CONFIG_DIR"] = "/tmp/.codebuddy"
        request.environment["CODEBUDDY_AUTH_FILE_PATH"] = "/other/account"
        #expect(throws: DomainError.self) { _ = try driver.prepareSetupLaunch(request) }
    }

    @Test func catalogReadsPerModelMetadataWithoutChangingSelections() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1],
            "session/new": ["sessionId": "w", "configOptions": [
                ["id": "model", "type": "select", "currentValue": "m1", "options": [
                    ["value": "m1", "name": "First", "_meta": ["supportsReasoning": false, "effortOptions": [["value": "high"]]]],
                    ["value": "m2", "name": "Second", "_meta": ["supportsReasoning": true, "effortOptions": [["value": "low"], ["value": "high"]]]],
                ]],
                ["id": "thought_level", "type": "select", "currentValue": "enabled", "options": [["value": "enabled"]]],
            ]],
        ], lateNotifications: [("session/update", ["sessionId": "w", "update": [
            "sessionUpdate": "available_commands_update", "availableCommands": [["name": "compact"], ["name": "test-skill"]]
        ]])])
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: server.receive, includeVersion: true)
        let found = try await ACPDriver.harvestResult(rpc: rpc, profile: .workbuddy, workspace: "/tmp", instance: .make())
        #expect(found.models.map(\.id) == ["m1", "m2"])
        #expect(found.models.first?.efforts == [] && found.models.first?.defaultEffort == nil)
        #expect(found.models.last?.efforts == ["low", "high"])
        #expect(found.slashCommands.contains { $0.name == "test-skill" })
        #expect(server.requests.withLock { $0.count } == 2)
    }

    /// Point at an installed CLI. Uses disposable homes and a loopback model.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_WORKBUDDY_CLI"] != nil), .timeLimit(.minutes(1)))
    func localCLIStreamsSkillsUsageAndReloadsHistory() async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["VEIL_TEST_WORKBUDDY_CLI"])
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("veil-workbuddy-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home"), workspace = root.appendingPathComponent("project")
        let config = home.appendingPathComponent(".codebuddy")
        let skill = config.appendingPathComponent("skills/veil-check")
        for dir in [skill, workspace, config.appendingPathComponent("auth")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let seen = OSAllocatedUnfairLock(initialState: false)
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
            guard req.path == "/v1/chat/completions" else { return .text(404, "") }
            if String(decoding: req.body, as: UTF8.self).contains("veil-check") { seen.withLock { $0 = true } }
            return .text(200, #"""
            data: {"id":"local","object":"chat.completion.chunk","model":"test-two","choices":[{"index":0,"delta":{"role":"assistant","content":"VEIL_LOCAL_OK"},"finish_reason":null}]}

            data: {"id":"local","object":"chat.completion.chunk","model":"test-two","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":152,"completion_tokens":3,"total_tokens":155}}

            data: [DONE]


            """#, type: "text/event-stream")
        }
        defer { mock.stop() }
        let instance = InstanceID.make()
        let url = "http://127.0.0.1:\(mock.port)"
        var environment = ["PATH": env["PATH"] ?? "/usr/bin:/bin", "HOME": home.path, "TMPDIR": home.path + "/",
                           "VEIL_AGENT_INSTANCE": instance.rawValue, "DISABLE_TELEMETRY": "1", "DISABLE_AUTOUPDATER": "1", "CODEBUDDY_CONFIG_DIR": config.path,
                           "CODEBUDDY_AUTH_FILE_PATH": config.appendingPathComponent("auth/session.info").path, "CODEBUDDY_BASE_URL": url]
        try "---\nname: veil-check\ndescription: Check isolated skills\n---\nTest".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let models = ["test-one", "test-two"].map { id -> JSONValue in
            ["id": .string(id), "name": .string(id), "vendor": "OpenAI", "url": .string(url + "/v1/chat/completions"),
             "apiKey": "local-test-only", "maxInputTokens": 100000, "maxOutputTokens": 8192, "supportsToolCall": true]
        }
        let catalog: JSONValue = ["models": .array(models), "availableModels": ["test-one", "test-two"]]
        try catalog.serialized().write(to: config.appendingPathComponent("models.json"))
        let out = await driver.harvestCatalog(.init(instanceID: instance, environment: environment, executablePath: path, workspacePath: workspace.path))
        #expect(out.error?.code == VPErrorCode.providerNotLoggedIn)
        environment["CODEBUDDY_API_KEY"] = "ck_offline_test_key"
        environment["CODEBUDDY_INTERNET_ENVIRONMENT"] = "internal"
        let found = await driver.harvestCatalog(.init(instanceID: instance, environment: environment, executablePath: path, workspacePath: workspace.path))
        #expect(found.error == nil)
        let second = try #require(found.models.first { $0.id == "custom-local:test-two" }, "Advertised ids: \(found.models.map(\.id))")
        let selection = ModelSelection(instance: instance, model: second.id)
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: workspace.path,
                                     selection: selection, runtimeMode: .supervised, environment: environment, executablePath: path)
        request.externalMCP = [.init(name: "fixture", transport: .http(url: url + "/mcp", headers: ["Authorization": "Bearer test-only"]))]
        let session = try await driver.openSession(request)
        var events = session.events.makeAsyncIterator()
        guard case let .sessionReady(nativeID)? = await events.next()?.event else {
            await session.close()
            Issue.record("Missing session id")
            return
        }
        try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: "Test")], selection: selection, runtimeMode: .autoAcceptEdits))
        var text = "", usages: [Usage] = []
        while let event = await events.next() {
            if case let .textDelta(_, .assistantMessage, chunk) = event.event { text += chunk }
            if case let .usageUpdated(value) = event.event { usages.append(value) }
            if case .turnCompleted = event.event { break }
        }
        await session.close()
        #expect(text == "VEIL_LOCAL_OK")
        #expect(seen.withLock { $0 })
        #expect(listed.withLock { $0 })
        #expect(usages.count == 1 && usages.first?.inputTokens == 152)
        request.sessionID = .make()
        request.resumeNativeSessionID = nativeID
        let resumed = try await driver.openSession(request)
        var restored = resumed.events.makeAsyncIterator()
        #expect(await restored.next()?.event == .sessionReady(nativeSessionID: nativeID))
        await resumed.close()
    }
}
