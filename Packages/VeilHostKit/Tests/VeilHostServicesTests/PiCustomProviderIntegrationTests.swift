import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
@testable import VeilHostServices

/// Optional local CLI smoke check. No real account, model endpoint or prompt.
/// VEIL_TEST_LOCAL_PI=1 swift test --filter PiCustomProviderIntegrationTests
@Suite struct PiCustomProviderIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_PI"] == "1"))
    func connectRefreshOpenSessionAndDisconnectThroughLocalRPC() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("pi-fixture-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let hits = OSAllocatedUnfairLock(initialState: 0)
        let server = try LoopbackHTTPServer { req in
            let attempt = hits.withLock { count in count += 1; return count }
            guard req.path == "/prefix/v1/models", req.method == "GET",
                  req.headers["authorization"] == "Bearer fixture-token" else { return .text(401, "unauthorized") }
            let model = attempt == 1 ? "alpha" : "beta"
            return .text(200, "{\"data\":[{\"id\":\"test/\(model)\"}]}", type: "application/json")
        }
        defer { server.stop() }
        let vault = InMemorySecretVault()
        let driver = PiDriver()
        let socket = "/tmp/pi-test-\(UUID()).sock"
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: socket,
                                            worktreesRoot: root.appendingPathComponent("worktrees").path,
                                            scratchRoot: root.appendingPathComponent("scratch").path, drivers: [driver],
                                            resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        config.apiKeyVault = vault
        config.providerVerificationFetch = verifiedFixture
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        let host = try await VeilHost.start(config)
        do {
            try await host.probeProviders()
            let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
            _ = try await client.handshake(kind: .cli, appVersion: "test")
            defer { client.close() }
            let list: VPProviderListResponse = try await client.call(.providerList)
            let pi = try #require(list.providers.first { $0.driver == "pi" })
            try #require(pi.state == .notLoggedIn)

            var put = VPProviderAPIKeyPutRequest.with {
                $0.instanceID = pi.id
                $0.modelProvider = "veil-test"
                $0.apiKey = "fixture-token"
                $0.custom.baseURL = "http://127.0.0.1:\(server.port)/prefix/v1/"
                $0.custom.api = "openai-completions"
                $0.custom.manualModelIds = ["pinned"]
            }
            let connected: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, put)
            #expect(Set(connected.provider.models.map(\.id)) == ["veil-test/pinned", "veil-test/test/alpha"])
            #expect(connected.provider.capabilities.modelProviders.contains { $0.id == put.modelProvider && $0.hasCustom })
            #expect(!String(describing: connected).contains("fixture-token"))
            #expect(try vault.get("\(pi.id)/VEIL_PI_VEIL_TEST_API_KEY") == "fixture-token")
            let database = root.appendingPathComponent("data/host.sqlite")
            for path in [database.path, database.path + "-wal"] where fm.fileExists(atPath: path) {
                let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
                #expect(bytes.range(of: Data("fixture-token".utf8)) == nil)
            }
            #expect(fm.fileExists(atPath: database.path))

            put.apiKey = ""
            put.editingCustom = true
            let refreshed: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, put)
            #expect(Set(refreshed.provider.models.map(\.id)) == ["veil-test/pinned", "veil-test/test/beta"])
            #expect(hits.withLock { $0 } == 2)
            var changed = put
            changed.custom.baseURL += "new"
            await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "api_key"])) {
                let _: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, changed)
            }
            #expect(hits.withLock { $0 } == 2)
            var bad = put
            bad.apiKey = "fixture-invalid"
            await #expect(throws: VPRemoteError.self) {
                let _: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, bad)
            }
            #expect(try vault.get("\(pi.id)/VEIL_PI_VEIL_TEST_API_KEY") == "fixture-token")
            try await host.probeProviders()
            let afterFailure: VPProviderListResponse = try await client.call(.providerList)
            #expect(afterFailure.providers.first { $0.id == pi.id }?.models == refreshed.provider.models)
            #expect(hits.withLock { $0 } == 3)

            let id = InstanceID(pi.id)
            let record = try #require(await host.context.instanceMap()[id])
            var env = try await host.context.library.variables(record)
            env["PI_OFFLINE"] = "1"
            let agentDir = try #require(env["PI_CODING_AGENT_DIR"])
            let session = try await driver.openSession(SessionRequest(
                threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: root.path,
                selection: ModelSelection(instance: id, model: "veil-test/test/beta"),
                runtimeMode: .fullAccess, environment: env, executablePath: record.executablePath))
            var events = session.events.makeAsyncIterator()
            _ = await events.next()
            let published = await events.next()?.event
            await session.close()
            if case let .modelsPublished(models) = published {
                #expect(models.contains { $0.id == "veil-test/test/beta" })
            } else { Issue.record("No model catalog at session startup") }
            #expect(!fm.fileExists(atPath: agentDir + "/models.json"))
            #expect(hits.withLock { $0 } == 3)

            let other: VPProviderCreateResponse = try await client.call(.providerCreate, VPProviderCreateRequest.with {
                $0.driver = "pi"
                $0.displayName = "Other"
            })
            let secondary = try #require(await host.context.instanceMap()[InstanceID(other.provider.id)])
            let otherEnv = try await host.context.library.variables(secondary)
            #expect(otherEnv["VEIL_PI_VEIL_TEST_API_KEY"] == nil)
            #expect(otherEnv["VEIL_PI_CUSTOM_CATALOG"] == nil)

            // Manual mode uses the alternate API without any discovery, even
            // after re-probing. The two providers must remain independent.
            var manual = put
            manual.modelProvider = "veil-local"
            manual.editingCustom = false
            manual.custom.manualOnly = true
            manual.custom.api = "openai-responses"
            manual.custom.manualModelIds = ["local:1"]
            let added: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, manual)
            #expect(added.provider.models.count == 3)
            #expect(added.provider.capabilities.modelProviders.first { $0.id == "veil-local" }?.custom.manualOnly == true)
            // Declaring capabilities reuses the saved catalog and key
            // without another discovery request.
            let fetches = hits.withLock { $0 }
            var settings = VPProviderAPIKeyPutRequest.with {
                $0.instanceID = pi.id
                $0.modelProvider = "veil-test"
                $0.editingCustom = true
                $0.modelSettingsOnly = true
                $0.custom.models = [VPCustomModelSettings.with {
                    $0.id = "test/beta"
                    $0.efforts = ["max", "off", "high"]
                    $0.effortValues = ["max": "xhigh"]
                    $0.imageInput = true
                    $0.contextWindow = 200_000
                    $0.maxOutputTokens = 8_000
                }]
            }
            let declared: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, settings)
            #expect(hits.withLock { $0 } == fetches)
            #expect(declared.provider.models.first { $0.id == "veil-test/test/beta" }?.efforts == ["off", "high", "max"])
            #expect(declared.provider.models.first { $0.id == "veil-test/pinned" }?.efforts == [])
            let saved = declared.provider.capabilities.modelProviders.first { $0.id == "veil-test" }?.custom
            #expect(saved?.baseURL == put.custom.baseURL.dropLast().description && saved?.manualModelIds == ["pinned"])
            #expect(saved?.models.first?.effortValues == ["max": "xhigh"] && saved?.models.first?.contextWindow == 200_000)
            #expect(try vault.get("\(pi.id)/VEIL_PI_VEIL_TEST_API_KEY") == "fixture-token")
            settings.custom.models[0].efforts = ["off"]
            await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "model_settings"])) {
                let _: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, settings)
            }
            settings.modelProvider = "veil-missing"
            await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "model_provider"])) {
                let _: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, settings)
            }
            let retained: VPProviderUpdateResponse = try await client.call(.providerAPIKeyDelete, VPProviderAPIKeyDeleteRequest.with {
                $0.instanceID = pi.id
                $0.modelProvider = "veil-local"
            })
            #expect(Set(retained.provider.models.map(\.id)) == ["veil-test/pinned", "veil-test/test/beta"])
            #expect(hits.withLock { $0 } == 3)
            let deleted: VPProviderUpdateResponse = try await client.call(.providerAPIKeyDelete, VPProviderAPIKeyDeleteRequest.with {
                $0.instanceID = pi.id
                $0.modelProvider = put.modelProvider
            })
            #expect(deleted.provider.models.isEmpty)
            #expect(!deleted.provider.capabilities.modelProviders.contains { $0.id == put.modelProvider })
            #expect(try vault.listNames().isEmpty)
            #expect(hits.withLock { $0 } == 3)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }
}
