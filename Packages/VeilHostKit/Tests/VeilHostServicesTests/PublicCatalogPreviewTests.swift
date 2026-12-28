import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
@testable import VeilHostServices

@Suite struct PublicCatalogPreviewTests {
    @Test func onlyPreviewContactsZCodeAndSavingOnlyContactsTheChosenProvider() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = InMemorySecretVault()
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let offline = OSAllocatedUnfairLock(initialState: false)
        var config = VeilHost.Configuration(dataDirectory: root.appendingPathComponent("data").path, socketPath: nil,
            worktreesRoot: root.appendingPathComponent("worktrees").path, scratchRoot: root.appendingPathComponent("scratch").path,
            drivers: [PiDriver()], resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        config.apiKeyVault = vault
        config.secretVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.providerVerificationFetch = { request in
            let url = try #require(request.url)
            calls.withLock { $0.append(url.path) }
            #expect(url.scheme == "https")
            if url.host == "open.bigmodel.cn" {
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
                return try await verifiedFixture(request)
            }
            #expect(request.httpMethod == "GET")
            #expect(request.httpBody == nil)
            #expect(request.allHTTPHeaderFields == ["Accept": "application/json"])
            #expect(!url.absoluteString.contains("fixture-token"))
            if offline.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            if url.host == "zcode.z.ai" {
                #expect(url.path == "/api/v1/client/configs")
                return (200, Data(#"{"code":0,"data":{"configs":{"builtin_provider_config_json":"https://cdn-zcode.z.ai/zcode/assets/zcode-builtin-production-r100.json"}}}"#.utf8))
            }
            #expect(url.host == "cdn-zcode.z.ai")
            return (200, Data(#"""
                {"schemaVersion":1,"revision":100,"config":{
                  "providerConfigRules":{"templateRules":[
                    {"templateId":"bigmodel-api","config":{"builtinModelIds":["GLM-5.4","GLM-5.3-Flash"],"api":{"baseUrl":"https://untrusted.invalid"}}},
                    {"templateId":"bigmodel-standard-api","config":{"builtinModelIds":["glm-5.3-flashx"]}}
                  ]},
                  "modelConfigRules":{"templateModelRules":[]}
                }}
                """#.utf8))
        }
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        var request = VPProviderCatalogPreviewRequest.with {
            $0.id = "veil-glm-coding-2"
            $0.baseURL = "https://open.bigmodel.cn/api/coding/paas/v4"
        }
        #expect(calls.withLock { $0.isEmpty })
        let catalog = try await host.context.previewCatalog(request)
        #expect(catalog.modelIds == ["GLM-5.4", "GLM-5.3-Flash"])
        #expect(catalog.presets.map(\.settings.id) == catalog.modelIds)
        #expect(catalog.modelApis.isEmpty)
        #expect(try vault.listNames().isEmpty)
        let previewPaths = ["/api/v1/client/configs", "/zcode/assets/zcode-builtin-production-r100.json"]
        #expect(calls.withLock { $0 } == previewPaths)

        let revision = await host.context.library.list([]).revision
        let save = VPSharedProviderChangeRequest.with {
            $0.id = request.id
            $0.action = .create
            $0.revision = revision
            $0.apiKey = "fixture-token"
            $0.custom.baseURL = request.baseURL
            $0.custom.manualOnly = true
            $0.custom.manualModelIds = ["GLM-5.3-Flash"]
        }
        calls.withLock { $0.removeAll() }
        let saved = try await host.context.changeSharedProvider(save, command: UUID().uuidString)
        #expect(saved.sharedProviders.first?.modelIds == ["GLM-5.3-Flash"])
        #expect(calls.withLock { $0.sorted() } == ["/api/anthropic/v1/messages", "/api/coding/paas/v4/chat/completions", "/api/v1/responses"])

        calls.withLock { $0.removeAll() }
        request.editing = true
        request.apiKey = "fixture-token"
        #expect(try await host.context.previewCatalog(request) == catalog)
        #expect(calls.withLock { $0 } == previewPaths)
        calls.withLock { $0.removeAll() }
        offline.withLock { $0 = true }
        await #expect(throws: DomainError(VPErrorCode.providerModelUnavailable, ["reason": "preset_catalog"])) {
            try await host.context.previewCatalog(request)
        }
        #expect(await host.context.library.list([]).sharedProviders.first?.modelIds == ["GLM-5.3-Flash"])
        request.manualIds = ["manual"]
        #expect(try await host.context.previewCatalog(request).modelIds == ["manual"])
        #expect(calls.withLock { $0 } == ["/api/v1/client/configs"])
    }
}
