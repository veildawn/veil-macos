import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilClientRuntime
import VeilTransport
@testable import VeilHostServices

struct ZCodeIsolatedTests {
    @Test func loginRequiresLiveModelsFromTheSelectedAccount() async throws {
        let fm = FileManager.default
        let data = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: data) }
        let driver = ZCodeDriver()
        #expect(driver.descriptor.requiresSessionForLogin)
        var record = InstanceRecord(id: .make(), driver: driver.kind, authMode: .vendorCLI, state: .loggingIn,
                                    capabilities: .init(), models: [])
        let paths = AgentEnvironment(data: data, base: { [:] })
        let env = try paths.make(record, isolation: ZCodeDriver.isolation)
        defer { paths.remove(record.id) }
        let app = data.appendingPathComponent("ZCode.app")
        func write(_ path: String, _ content: String) throws -> URL {
            let file = app.appendingPathComponent("Contents/" + path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: file, atomically: true, encoding: .utf8)
            return file
        }
        _ = try write("Resources/glm/zcode.cjs", "")
        _ = try write("Resources/config/provider/zcode-builtin.json", #"""
        {"config":{"providerConfigRules":{"providerRules":[
          {"providerId":"account:bigmodel-individual-coding-plan","config":{"builtinModelIds":["example"],
           "access":{"type":"zhipu-account","accountType":"bigmodel","mode":"individual-coding-plan"}}}
        ]}}}
        """#)
        // 0.18.4 exposes account models only to the standalone interactive client.
        // A stale receipt, the other account and disabled entries cannot verify it.
        let helper = try write("Frameworks/ZCode Helper.app/Contents/MacOS/ZCode Helper", #"""
        #!/bin/sh
        set -eu
        models='[]'
        if [ "$1" = "--import" ]; then
            test "$4" = tui
            test "$VEIL_ZCODE_PROVIDER" = account:bigmodel-individual-coding-plan
            test -f "${ZCODE_PERSONAL_PROVIDER_CONFIG_FILE%/*}/client.mjs"
            if [ -n "$EXAMPLE_FAMILY" ]; then
                models='[{"ref":{"providerId":"account:'"$EXAMPLE_FAMILY"'-individual-coding-plan","modelId":"example"}},{"ref":{"providerId":"account:bigmodel-individual-coding-plan","modelId":"disabled"},"disabledReason":"unavailable"}]'
            fi
        else
            test "$2" = app-server
            if [ "$EXAMPLE_PERSONAL" = yes ]; then
                models='[{"ref":{"providerId":"personal","modelId":"example"}}]'
            fi
        fi
        read -r request
        echo '{"id":1,"result":{"session":{"sessionId":"sess_example"},"settings":{"model":{"available":'"$models"'}}}}'
        read -r request
        echo '{"id":2,"result":{"closed":true}}'
        """#)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let login = try driver.prepareSetupLaunch(.init(kind: .login, instanceID: record.id, executable: nil,
            arguments: ["login", "bigmodel"], environment: env, executableOverride: app.path, versionArguments: [], isolated: true))
        func harvest(_ family: String, personal: Bool = false) async -> HarvestResult {
            var launch = env
            launch["EXAMPLE_FAMILY"] = family
            launch["EXAMPLE_PERSONAL"] = personal ? "yes" : "no"
            return await driver.harvestCatalog(.init(instanceID: record.id, environment: launch,
                                                       executablePath: app.path, workspacePath: data.path))
        }
        try await login.complete(exitCode: 1)
        #expect(await harvest("bigmodel").error?.code == VPErrorCode.providerNotLoggedIn)
        try await login.complete(exitCode: 0)
        for missing in ["", "zai"] {
            let result = await harvest(missing)
            #expect(result.error?.code == VPErrorCode.providerNotLoggedIn)
            #expect(result.models.isEmpty)
        }
        let signedIn = await harvest("bigmodel")
        #expect(signedIn.error == nil)
        record.models = signedIn.models
        #expect(record.models.map(\.id) == ["account:bigmodel-individual-coding-plan/example"])
        #expect(record.hasAccountPlan("bigmodel") && !record.hasAccountPlan("zai"))
        #expect(record.models.first?.promptLoginTarget == "bigmodel")
        #expect(record.models.first?.sessionBinding == .perModel)
        let combined = await harvest("bigmodel", personal: true)
        #expect(combined.models.map(\.id) == ["personal/example", "account:bigmodel-individual-coding-plan/example"])
        let personalFile = try #require(env["ZCODE_PERSONAL_PROVIDER_CONFIG_FILE"])
        #expect(!fm.fileExists(atPath: personalFile))
    }

    @Test func homesIgnoreAllDesktopAndShellOverrides() async throws {
        let data = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: data) }
        let paths = AgentEnvironment(data: data, base: {
            ["HOME": "/other", "ZCODE_DATA_BASE_DIR": "/other", "ZCODE_STORAGE_DIR": "/other",
             "ZCODE_CREDENTIALS_FILE": "/other", "ZCODE_PERSONAL_PROVIDER_CONFIG_FILE": "/other", "NODE_PATH": "/other"]
        })
        var roots = Set<String>()
        for _ in 0..<2 {
            let id = InstanceID.make()
            let record = InstanceRecord(id: id, driver: "zcode", authMode: .vendorCLI, state: .ready, capabilities: .init(), models: [])
            let env = try paths.make(record, isolation: ZCodeDriver.isolation)
            let home = paths.home(id).path
            #expect(roots.insert(home).inserted)
            #expect(env["HOME"] == home && env["ZCODE_DATA_BASE_DIR"] == home)
            #expect(env["ZCODE_STORAGE_DIR"] == home + "/.zcode")
            #expect(env["ZCODE_PERSONAL_PROVIDER_CONFIG_FILE"] == home + "/.zcode/v2/provider_config.json")
            #expect(env["ZCODE_CREDENTIALS_FILE"] == "")
            #expect(!env.values.contains("/other"))
            #expect(env["VEIL_AGENT_INSTANCE"] == id.rawValue)
            let driver = ZCodeDriver()
            let wrongID = await driver.harvestCatalog(.init(instanceID: .make(), environment: env, workspacePath: data.path))
            #expect(wrongID.error?.code == VPErrorCode.isolationFailed)
            let config = try #require(env["ZCODE_PERSONAL_PROVIDER_CONFIG_FILE"])
            try FileManager.default.createSymbolicLink(atPath: config, withDestinationPath: "/other")
            let redirected = await driver.harvestCatalog(.init(instanceID: id, environment: env, workspacePath: data.path))
            #expect(redirected.error?.code == VPErrorCode.isolationFailed)
            if let tmp = env["TMPDIR"] { try? FileManager.default.removeItem(atPath: tmp) }
        }
    }

    @Test func switchingToAnIsolatedCatalogDropsOldModelsBeforeHarvest() {
        let record = InstanceRecord(id: .make(), driver: "zcode", authMode: .vendorCLI, state: .ready,
                                    capabilities: .init(), models: [ModelInfo(id: "external/old")])
        var capabilities = Capabilities()
        capabilities.accountLoginTargets = ["bigmodel": "BigModel"]
        let result = ProbeResult(state: .ready, capabilities: capabilities)
        var updated = HostContext.applying(result, to: record)
        #expect(updated.models.isEmpty)
        updated.models = [ModelInfo(id: "local/one")]
        #expect(HostContext.applying(result, to: updated).models == updated.models)
        updated.state = .loggingIn
        #expect(HostContext.applying(result, to: updated).models.isEmpty)
    }

    /// Check discovery and an empty session, never start a model turn or browser login.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ZCODE_CATALOG_LIVE"] == "1"), .timeLimit(.minutes(3)))
    func loginIsNotInheritedByAnotherInstance() async throws {
        let id = try #require(InstanceID(validating: ProcessInfo.processInfo.environment["VEIL_ZCODE_INSTANCE"] ?? ""))
        let data = URL(fileURLWithPath: LocalEndpoint.dataDirectory).resolvingSymlinksInPath()
        let scratch = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let driver = ZCodeDriver()
        for signedIn in [true, false] {
            let instance = signedIn ? id : .make()
            let paths = AgentEnvironment(data: signedIn ? data : scratch, base: { ProcessInfo.processInfo.environment })
            let record = InstanceRecord(id: instance, driver: driver.kind, authMode: .vendorCLI, state: .ready,
                                        capabilities: .init(), models: [])
            let env = try paths.make(record, isolation: ZCodeDriver.isolation)
            defer { if !signedIn, let tmp = env["TMPDIR"] { try? FileManager.default.removeItem(atPath: tmp) } }
            let catalog = await driver.harvestCatalog(.init(instanceID: instance, environment: env, workspacePath: scratch.path))
            if signedIn {
                let plans = catalog.models.filter { $0.promptLoginTarget == "bigmodel" }
                let plan = try #require(plans.first)
                #expect(plans.allSatisfy { $0.supportsInteractiveApproval && !$0.efforts.isEmpty && $0.defaultEffort == $0.efforts.last })
                #expect(!catalog.models.contains { $0.promptLoginTarget == "zai" })
                var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: scratch.path,
                                             selection: .init(instance: instance, model: plan.id), runtimeMode: .supervised, environment: env)
                request.selectedModel = plan
                let session = try await driver.openSession(request)
                var events = session.events.makeAsyncIterator()
                let first = await events.next()
                await session.close()
                await driver.closeInstance(instance)
                guard case .sessionReady = first?.event else { Issue.record("Expected an interactive account session"); return }
            } else {
                #expect(catalog.error?.code == VPErrorCode.providerNotLoggedIn)
                #expect(catalog.models.isEmpty)
            }
        }
    }

    /// With explicit opt-in, use the same local VP flow as the Mac picker.
    /// Never inspect the CLI transcript or the vendor's credential store.
    private func loginOnRunningHost(_ id: InstanceID) async throws {
        let client = VPClient(transport: try UnixSocketConnector.connect(path: LocalEndpoint.socketPath()))
        defer { client.close() }
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        let list: VPProviderListResponse = try await client.call(.providerList)
        let record = try #require(list.providers.first { $0.id == id.rawValue && $0.driver == "zcode" })
        try #require(record.state == .notLoggedIn)
        let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with {
            $0.instanceID = record.id
            $0.loginTarget = "bigmodel"
        })
        try #require(plan.plan.action == .login && plan.plan.commands == ["zcode login bigmodel"])
        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
            $0.instanceID = record.id
            $0.loginTarget = "bigmodel"
            $0.action = .login
        })
        let stream = client.subscribe(.providerSetupSubscribe, VPProviderSetupSubscribeRequest.with { $0.instanceID = record.id })
        for try await item in stream.items {
            let flow = try VPProviderSetupUpdate(serializedBytes: item.payload).flow
            if flow.phase == .succeeded { break }
            if flow.phase == .failed || flow.phase == .cancelled { throw DomainError(flow.error.code) }
        }
        let fresh: VPProviderListResponse = try await client.call(.providerList)
        let updated = try #require(fresh.providers.first { $0.id == record.id })
        try #require(updated.isReady && updated.models.contains { $0.promptLoginTarget == "bigmodel" })
    }

    /// Two small prompts consume plan usage. Only the additional login flag
    /// permits an official browser flow on a signed-out Veil instance.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ZCODE_PLAN_LIVE"] == "1"), .timeLimit(.minutes(4)))
    func officialLoginAndColdResume() async throws {
        let id = try #require(InstanceID(validating: ProcessInfo.processInfo.environment["VEIL_ZCODE_INSTANCE"] ?? ""))
        let data = URL(fileURLWithPath: LocalEndpoint.dataDirectory).resolvingSymlinksInPath()
        let paths = AgentEnvironment(data: data, base: { ProcessInfo.processInfo.environment })
        let driver = ZCodeDriver()
        let initial = InstanceRecord(id: id, driver: driver.kind, authMode: .vendorCLI, state: .ready, capabilities: .init(), models: [])
        let env = try paths.make(initial, isolation: ZCodeDriver.isolation)
        let probe = await driver.probe(ProbeContext(instanceID: id, environment: env))
        try #require(probe.state == .ready && probe.capabilities.accountLoginTargets["bigmodel"] != nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-plan-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let context = HarvestContext(instanceID: id, environment: env, workspacePath: dir.path)
        if ProcessInfo.processInfo.environment["ZCODE_PLAN_LOGIN"] == "1" {
            try await loginOnRunningHost(id)
        }
        let catalog = await driver.harvestCatalog(context)
        let model = try #require(catalog.models.first { $0.promptLoginTarget == "bigmodel" && $0.id.hasSuffix("/GLM-5.3") })
        let nonDefault = try #require(model.efforts.first { $0 != model.defaultEffort })
        let selection = ModelSelection(instance: id, model: model.id, options: [VPSelectionOption.effort: nonDefault])
        var native: String?
        for index in 0...1 {
            let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: dir.path,
                                         selection: selection, runtimeMode: .supervised, resumeNativeSessionID: native, environment: env)
            let session = try await driver.openSession(request)
            let message = index == 0 ? "Reply with exactly VEIL_PLAN_OK. No tools or file access." : "Repeat your previous answer exactly. No tools or file access."
            try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: message)],
                                                  selection: selection, runtimeMode: .supervised))
            var answer = "", ready = false, complete = false
            for await event in session.events {
                switch event.event {
                case .sessionReady(let sid):
                    if let native { #expect(sid == native) }
                    native = sid
                    ready = true
                case .textDelta(_, .assistantMessage, let delta): answer += delta
                case .turnCompleted(let result):
                    if case .failed(let error) = result { Issue.record("Official CLI failed (\(error.code))") }
                    complete = result == .completed
                default: break
                }
                if case .turnCompleted = event.event { break }
            }
            await session.close()
            try #require(ready && complete)
            #expect(answer.trimmingCharacters(in: .whitespacesAndNewlines) == "VEIL_PLAN_OK")
        }
    }
}
