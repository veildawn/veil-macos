import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
@testable import VeilHostServices

/// Optional local CLI smoke check. No real account, model endpoint or external requests.
/// VEIL_TEST_LOCAL_DSH=1 swift test --filter DSHIntegrationTests
@Suite struct DSHIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_DSH"] == "1"))
    func connectSendResumeAndDisconnectThroughLocalRPC() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("dsh-fixture-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let server = try LoopbackHTTPServer { req in
            guard req.headers["authorization"] == "Bearer fixture-token" else { return .text(401, "unauthorized") }
            if req.path == "/v1/models" {
                return .text(200, #"{"data":[{"id":"demo"}]}"#, type: "application/json")
            }
            guard req.path == "/v1/chat/completions" else { return .text(404, "unexpected route") }
            let event = #"{"id":"example","object":"chat.completion.chunk","created":1,"model":"demo","choices":[{"index":0,"delta":{"role":"assistant","content":"Fixture response"},"finish_reason":null}]}"#
            let stop = #"{"id":"example","object":"chat.completion.chunk","created":1,"model":"demo","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
            return .text(200, "data: \(event)\n\ndata: \(stop)\n\ndata: [DONE]\n\n", type: "text/event-stream")
        }
        defer { server.stop() }
        let vault = InMemorySecretVault()
        let driver = DSHDriver()
        let socket = "/tmp/dsh-test-\(UUID()).sock"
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
            let instance = try #require(list.providers.first { $0.driver == "dsh" })
            try #require(instance.state == .notLoggedIn)

            #expect(instance.capabilities.supportsCustomModelProviders)
            #expect(instance.capabilities.modelProviders.contains { $0.id == "deepseek-official" })
            let put = VPProviderAPIKeyPutRequest.with {
                $0.instanceID = instance.id
                $0.modelProvider = "veil-test"
                $0.apiKey = "fixture-token"
                $0.custom.baseURL = "http://127.0.0.1:\(server.port)/v1"
                $0.custom.api = "openai-completions"
            }
            let connected: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, put)
            let model = try #require(connected.provider.models.first)
            #expect(model.id == #"["veil-test","demo"]"#)
            #expect(connected.provider.models.count == 1)
            #expect(!String(describing: connected).contains("fixture-token"))

            let id = InstanceID(instance.id)
            let record = try #require(await host.context.instanceMap()[id])
            let env = try await host.context.library.variables(record)
            #expect(env["DSH_HOME"]?.hasPrefix(root.path) == true)
            let selection = ModelSelection(instance: id, model: model.id)
            var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: root.path,
                                         selection: selection, runtimeMode: .supervised, environment: env, executablePath: record.executablePath)
            let session = try await driver.openSession(request)
            try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "Hello")],
                                                 selection: selection, runtimeMode: .supervised))
            var text = ""
            loop: for await message in session.events {
                switch message.event {
                case let .sessionReady(native): request.resumeNativeSessionID = native
                case let .textDelta(_, .assistantMessage, chunk): text += chunk
                case let .turnCompleted(outcome):
                    if case .completed = outcome {} else { Issue.record("Turn failed: \(outcome)") }
                    break loop
                default: break
                }
            }
            await session.close()
            #expect(text == "Fixture response")
            try #require(request.resumeNativeSessionID != nil)
            let resumed = try await driver.openSession(request)
            await resumed.close()

            // A second manual route and the official profile must coexist.
            var local = put
            local.modelProvider = "veil-local"
            local.apiKey = ""
            local.custom.api = "openai-responses"
            local.custom.manualOnly = true
            local.custom.manualModelIds = ["demo"]
            let both: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, local)
            #expect(Set(both.provider.models.map(\.id)) == [model.id, #"["veil-local","demo"]"#])
            let combined: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
                $0.instanceID = instance.id
                $0.modelProvider = "deepseek-official"
                $0.apiKey = "fixture-official"
            })
            #expect(combined.provider.models.count >= 3)
            for target in ["deepseek-official", local.modelProvider] {
                let _: VPProviderUpdateResponse = try await client.call(.providerAPIKeyDelete, VPProviderAPIKeyDeleteRequest.with {
                    $0.instanceID = instance.id
                    $0.modelProvider = target
                })
            }
            let deleted: VPProviderUpdateResponse = try await client.call(.providerAPIKeyDelete, VPProviderAPIKeyDeleteRequest.with {
                $0.instanceID = instance.id
                $0.modelProvider = put.modelProvider
            })
            #expect(deleted.provider.models.isEmpty)
            #expect(try vault.listNames().isEmpty)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }
}
