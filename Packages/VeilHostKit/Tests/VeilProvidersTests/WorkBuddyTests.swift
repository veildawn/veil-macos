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
        #expect(profile.isolation?.staticVariables["CODEBUDDY_DISABLE_PRODUCT_CACHE"] == "1")
        #expect(driver.descriptor.requiresSessionForLogin)
        #expect(!driver.descriptor.supportsPassiveLoginCheck)
        let caps = profile.capabilities
        #expect(caps.loginTargetKind == .region)
        #expect(caps.apiKeyEnvVar == "CODEBUDDY_API_KEY")
        #expect(caps.resume && caps.compaction && caps.modelSwitchInSession && caps.imageInput && caps.systemInstructions)
        #expect(caps.steer && caps.rollback && caps.rollbackStopsAtCompaction == true && caps.accountUsage)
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

    @Test func freeAccessRequiresAnExplicitPriceOrQuotaAndKeepsRoutingIDs() throws {
        let features: JSONValue = [
            "productFeatures": ["ModelFreeQuota": true],
            "productFeaturesConfig": ["ModelRateLimitCap": ["lines": [
                ["freeId": "flash", "paidId": "flash-paid", "displayName": "Hy4.1 flash"],
                ["freeId": "missing", "paidId": "only-paid"],
            ]]],
        ]
        let selector: JSONValue = ["id": "model", "type": "select", "currentValue": "flash-paid", "options": [
            ["value": "auto", "name": "Auto"],
            ["value": "flash-paid", "name": "Hy4.1 flash", "_meta": ["credits": "x0.03"]],
            ["value": "flash", "name": "Hy4.1 flash", "_meta": ["credits": "x0.03"]],
            ["value": "kimi-k3-2", "name": "Kimi-K3"],
            ["value": "kimi-k3.2-flash", "name": "Kimi-K3.2-Flash", "_meta": ["credits": "x0.10"]],
            ["value": "only-paid", "name": "Paid"],
            ["value": "hy3", "name": "Hy3", "_meta": ["credits": "x0.00 credits"]],
            ["value": "hy3-x", "name": "Hy3", "_meta": ["credits": "x0.05 credits"]],
            ["value": "custom-local:flash", "name": "Hy4.1 flash"],
        ]]
        let raw = ACPMapping.catalog(models: nil, configOptions: ["model": selector], profile: .workbuddy)
        let result = WorkBuddyCatalog.normalize(raw, features: features)
        #expect(result.map(\.displayName) == ["Auto", "Hy4.1 flash", "Kimi-K3", "Kimi-K3.2-Flash", "Paid", "Hy3", "Hy4.1 flash"])
        #expect(result.filter(\.isDefault).map(\.id) == ["flash"])
        #expect(result.compactMap(\.freeAccess) == [.limited, .free])
        #expect(result.map(\.creditMultiplier) == [nil, 0, nil, 0.10, nil, 0, nil])
        #expect(result.last?.id == "custom-local:flash")
        let fallback = WorkBuddyCatalog.normalize(raw, features: nil)
        #expect(fallback.map(\.id) == result.map(\.id))
        #expect(fallback.first { $0.id == "flash" }?.freeAccess == nil)
        #expect(fallback.first { $0.id == "flash" }?.creditMultiplier == 0.03)
    }

    @Test func modelRatesAcceptOnlyCompleteCreditValues() {
        #expect(WorkBuddyCatalog.creditMultiplier("x0.002 credits") == 0.002)
        #expect(WorkBuddyCatalog.creditMultiplier(" 0.29× ") == 0.29)
        #expect(WorkBuddyCatalog.creditMultiplier("0.00x") == 0)
        #expect(WorkBuddyCatalog.creditMultiplier(0) == 0)
        #expect(WorkBuddyCatalog.creditMultiplier(.double(1.56)) == 1.56)
        for value: JSONValue in ["0.00x after discount", "x-2", "x0.1x", "$5", "", .double(.infinity), -1, true, .null] {
            #expect(WorkBuddyCatalog.creditMultiplier(value) == nil)
        }
    }

    @Test func offPeakBadgesRespectTheAdvertisedScheduleAndModelList() throws {
        let promotions: JSONValue = [
            ["enabled": true, "kind": "discount", "badge": ["label": "错峰使用"], "modelIds": ["flash", "pro"],
             "schedule": ["timezone": "Asia/Shanghai", "daily": [["start": "23:00", "end": "7:50"]],
                          "validFrom": "2026-12-01T00:00:00+08:00", "validUntil": "2027-01-01T00:00:00+08:00"]],
            ["enabled": false, "kind": "discount", "badge": ["label": "错峰优惠"], "modelIds": ["disabled"]],
            ["enabled": true, "kind": "discount", "badge": ["label": "限时免费"], "modelIds": ["trial"]],
        ]
        let night = try Date("2026-12-20T23:15:00+08:00", strategy: .iso8601)
        #expect(WorkBuddyCatalog.offPeakModels(promotions, at: night) == ["flash", "pro"])
        #expect(WorkBuddyCatalog.offPeakModels(promotions, at: night.addingTimeInterval(7200)) == ["flash", "pro"])
        #expect(WorkBuddyCatalog.offPeakModels(promotions, at: night.addingTimeInterval(43200)).isEmpty)
        #expect(WorkBuddyCatalog.offPeakModels(promotions, at: night.addingTimeInterval(20 * 86400)).isEmpty)
    }

    @Test func loadDiscoveryOnlyUsesIsolatedMainlandCatalogModels() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let config = home.appendingPathComponent(".codebuddy")
        let storage = config.appendingPathComponent("local_storage")
        try fm.createDirectory(at: storage, withIntermediateDirectories: true)
        var environment = ["HOME": home.path, "CODEBUDDY_CONFIG_DIR": config.path, "VEIL_AGENT_INSTANCE": "w"]
        let metadata: JSONValue = ["productFeatures": ["ModelBusyStatus": true, "ModelFreeQuota": true],
            "productFeaturesConfig": ["ModelRateLimitCap": ["lines": [["freeId": "m", "paidId": "paid"]]]]]
        let product: JSONValue = [["storedAt": 1, "data": [
            "productFeatures": ["ModelBusyStatus": true], "links": ["helpLink": "https://copilot.tencent.com/docs/ide/"],
            "modelPromotions": [["enabled": true, "kind": "discount", "badge": ["label": "错峰使用"],
                                 "modelIds": ["pro", "custom-local:x", "local", "unlisted"]]],
            "agents": [["name": "cli", "models": ["m", "paid", "custom-local:x", "unlisted", "pro"]]],
        ]]]
        let features = storage.appendingPathComponent("entry_4348632e75ae0692960c04ccaf0a17df.info")
        try metadata.serialized().write(to: features)
        try product.serialized().write(to: storage.appendingPathComponent("entry_21caf7919e993ca71d2c4f280574d575.info"))
        var models = ["m", "paid", "custom-local:x", "local", "pro"].map { ModelInfo(id: $0) }
        models[4].creditMultiplier = 0.51
        let resolve = WorkBuddyCatalog.snapshot(environment: environment)
        let result = resolve(models)
        #expect(result.map(\.id) == ["m", "custom-local:x", "local", "pro"])
        #expect(result.filter { $0.reportsLoad == true }.map(\.id) == ["m", "pro"])
        #expect(result.filter { $0.offPeakDiscount == true }.map(\.id) == ["pro"])
        #expect(result.last?.creditMultiplier == 0.51)
        #expect(result.first?.freeAccess == .limited)
        // The promotion comes from the catalog even if live load is disabled.
        try JSONValue.object(["productFeatures": ["ModelBusyStatus": false]]).serialized().write(to: features)
        let offline = resolve(models)
        #expect(!offline.contains { $0.reportsLoad == true })
        #expect(offline.filter { $0.offPeakDiscount == true }.map(\.id) == ["pro"])
        environment["CODEBUDDY_INTERNET_ENVIRONMENT"] = "external"
        #expect(!WorkBuddyCatalog.snapshot(environment: environment)(models).contains { $0.reportsLoad == true })
        environment["CODEBUDDY_INTERNET_ENVIRONMENT"] = "internal"
        environment["CODEBUDDY_BASE_URL"] = "http://127.0.0.1"
        #expect(!WorkBuddyCatalog.snapshot(environment: environment)(models).contains { $0.reportsLoad == true })
        try fm.moveItem(at: features, to: home.appendingPathComponent("old"))
        try fm.createSymbolicLink(at: features, withDestinationURL: home.appendingPathComponent("old"))
        #expect(resolve(models) == models)
    }

    @Test func freshSelectorAfterCommandsReplacesStartupCatalog() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1],
            "session/new": ["sessionId": "w", "configOptions": [
                ["id": "model", "type": "select", "currentValue": "old", "options": [["value": "old", "name": "Old"]]],
            ]],
        ], lateNotifications: [("session/update", ["sessionId": "w", "update": [
            "sessionUpdate": "available_commands_update", "availableCommands": [["name": "compact"]]
        ]])])
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: server.receive, includeVersion: true)
        async let found = ACPDriver.harvestResult(rpc: rpc, profile: .workbuddy, workspace: "/tmp", instance: .make())
        _ = await server.waitForRequests(2)
        try await Task.sleep(for: .milliseconds(100))
        server.announce([["id": "model", "options": [["value": "unrelated"]]]], session: "child")
        server.announce([["id": "model", "type": "select", "currentValue": "new", "options": [
            ["value": "new", "name": "Kimi-K3.2-Flash"],
        ]]], session: "w")
        let updated = try await found
        #expect(updated.models.map(\.displayName) == ["Kimi-K3.2-Flash"])
        #expect(updated.models.first?.isDefault == true)
        #expect(server.requests.withLock { $0.count } == 2)
    }

    @Test func liveSnapshotsRemoveOldModelsWithoutChangingDefaultOnSelection() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1],
            "session/new": ["sessionId": "w", "configOptions": [
                ["id": "model", "type": "select", "currentValue": "old", "options": [["value": "old"]]],
            ]],
        ])
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: server.receive, includeVersion: true)
        let instance = InstanceID.make()
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/tmp",
                                     selection: ModelSelection(instance: instance), runtimeMode: .supervised, environment: [:])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .workbuddy, request: request)
        var events = session.events.makeAsyncIterator()
        #expect(await events.next()?.event == .sessionReady(nativeSessionID: "w"))
        guard case .modelsPublished = await events.next()?.event else { Issue.record("Missing startup catalog"); return }
        let choices: JSONValue = [["value": "a", "name": "Auto"], ["value": "b", "name": "Kimi-K3"]]
        server.announce([["id": "model", "type": "select", "currentValue": "a", "options": choices]], session: "w")
        guard case let .modelsPublished(models) = await events.next()?.event else { Issue.record("Missing full refresh"); return }
        #expect(models.map(\.id) == ["a", "b"])
        #expect(session.state.withLock { $0.defaultModel } == "a")
        server.announce([["id": "model", "type": "select", "currentValue": "b", "options": choices]], session: "w")
        server.announce([["id": "model", "type": "select", "currentValue": "b",
                          "options": [["value": "a", "name": "Auto"], ["value": "b", "name": "Kimi-K3.2-Flash"]]]], session: "w")
        guard case let .modelsPublished(changed) = await events.next()?.event else { Issue.record("Expected a new snapshot"); return }
        #expect(changed.last?.displayName == "Kimi-K3.2-Flash")
        #expect(changed.first?.isDefault == true)
        await session.close()
    }

    @Test func loadIsTransientAndLimitedToRequestedModels() async throws {
        let levels = await WorkBuddyCatalog.load(["a", "b", "c", "d", "e"]) { request in
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try JSONValue.parse(request.httpBody ?? Data())
            #expect(body == ["models": ["a", "b", "c", "d", "e"]])
            let response: JSONValue = ["code": 0, "data": [
                ["model": "a", "busy_level": "busy"], ["model": "b", "busy_level": "congested"],
                ["model": "c", "busy_level": "unknown"], ["model": "d", "busy_level": "normal"],
                ["model": "e", "busy_level": "queued"], ["model": "other", "busy_level": "unavailable"],
            ]]
            return (200, try response.serialized())
        }
        #expect(levels == ["a": "busy", "b": "congested", "e": "queued"])
        let global = await WorkBuddyCatalog.load(["a"], region: .international) { request in
            #expect(request.url?.absoluteString == "https://www.workbuddy.ai/v2/chat/busy")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (200, Data(#"{"code":0,"data":[{"model":"a","busy_level":"congested"}]}"#.utf8))
        }
        #expect(global == ["a": "congested"])
        let offline = await WorkBuddyCatalog.load(["a"]) { _ in (503, Data()) }
        #expect(offline.isEmpty)
    }

    static func localEnvironment(home: URL, url: String, instance: InstanceID) throws -> [String: String] {
        let config = home.appendingPathComponent(".codebuddy")
        try FileManager.default.createDirectory(at: config.appendingPathComponent("auth"), withIntermediateDirectories: true)
        let models = ["test-one", "test-two"].map { id -> JSONValue in
            ["id": .string(id), "name": .string(id), "vendor": "OpenAI", "url": .string(url + "/v1/chat/completions"),
             "apiKey": "local-test-only", "maxInputTokens": 100000, "maxOutputTokens": 8192, "supportsToolCall": true,
             "supportsReasoning": true]
        }
        let catalog: JSONValue = ["models": .array(models), "availableModels": ["test-one", "test-two"]]
        try catalog.serialized().write(to: config.appendingPathComponent("models.json"))
        return ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": home.path, "TMPDIR": home.path + "/",
                "VEIL_AGENT_INSTANCE": instance.rawValue, "DISABLE_TELEMETRY": "1", "DISABLE_AUTOUPDATER": "1", "CODEBUDDY_CONFIG_DIR": config.path,
                "CODEBUDDY_AUTH_FILE_PATH": config.appendingPathComponent("auth/session.info").path, "CODEBUDDY_BASE_URL": url]
    }

    /// Point at an installed CLI. Uses disposable homes and a loopback model.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_WORKBUDDY_CLI"] != nil), .timeLimit(.minutes(1)),
          arguments: ["internal", "external"])
    func localCLIStreamsSkillsUsageAndReloadsHistory(region: String) async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["VEIL_TEST_WORKBUDDY_CLI"])
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("veil-workbuddy-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home"), workspace = root.appendingPathComponent("project")
        let config = home.appendingPathComponent(".codebuddy")
        let skill = config.appendingPathComponent("skills/veil-check")
        for dir in [skill, workspace] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let seen = OSAllocatedUnfairLock(initialState: false)
        let listed = OSAllocatedUnfairLock(initialState: false)
        let running = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let injected = OSAllocatedUnfairLock(initialState: false)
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
            let body = String(decoding: req.body, as: UTF8.self)
            if body.contains("veil-check") { seen.withLock { $0 = true } }
            if body.contains("VEIL_STEER_INPUT") {
                injected.withLock { $0 = true }
            } else if body.contains("VEIL_STEER_START") {
                // Hold the model response until the CLI acknowledges the mid-turn input.
                running.continuation.finish()
                for await _ in release.stream {}
            }
            return .text(200, #"""
            data: {"id":"local","object":"chat.completion.chunk","model":"test-two","choices":[{"index":0,"delta":{"role":"assistant","content":"VEIL_LOCAL_OK"},"finish_reason":null}]}

            data: {"id":"local","object":"chat.completion.chunk","model":"test-two","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":152,"completion_tokens":3,"total_tokens":155}}

            data: [DONE]


            """#, type: "text/event-stream")
        }
        defer { mock.stop() }
        let instance = InstanceID.make()
        let url = "http://127.0.0.1:\(mock.port)"
        var environment = try Self.localEnvironment(home: home, url: url, instance: instance)
        try "---\nname: veil-check\ndescription: Check isolated skills\n---\nTest".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let out = await driver.harvestCatalog(.init(instanceID: instance, environment: environment, executablePath: path, workspacePath: workspace.path))
        #expect(out.error?.code == VPErrorCode.providerNotLoggedIn)
        environment["CODEBUDDY_API_KEY"] = "ck_offline_test_key"
        environment["CODEBUDDY_INTERNET_ENVIRONMENT"] = region
        if region == "external" { environment["CLIENT_INFO_APPLICATION_NAME"] = "WorkBuddy" }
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
        try await resumed.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: "VEIL_STEER_START")],
                                          selection: selection, runtimeMode: .autoAcceptEdits))
        do {
            defer { release.continuation.finish() }
            for await _ in running.stream {}
            try await resumed.steer(.init(itemID: .make(), text: "VEIL_STEER_INPUT"))
        }
        var completion: TurnOutcome?
        while let event = await restored.next() {
            if case let .turnCompleted(outcome) = event.event {
                completion = outcome
                break
            }
        }
        await resumed.close()
        #expect(completion == .completed)
        #expect(injected.withLock { $0 })
    }
}
