import Foundation
import os
import Testing
import VeilClientRuntime
@testable import VeilEngine
@testable import VeilHostServices
import VeilProtocol
@testable import VeilProviders
import VeilSystem
import VeilTransport

/// Self-contained proxy-capable mock driver used to test Host RPCs, Keychain
/// persistence, secret isolation, and re-probe stability without touching any live CLI or proxy.
private final class ProxyMockDriver: ProviderDriver, @unchecked Sendable {
    let kind: String
    let replay: ReplayDriver

    struct State {
        var localProxy: ResolvedCustomProxy?
        var lastProbeEnv: [String: String] = [:]
        var cleanedHomes: [URL] = []
    }
    private let state: OSAllocatedUnfairLock<State>

    var descriptor: DriverDescriptor {
        DriverDescriptor(
            receivesBuiltinMCP: true,
            customProxy: CustomProxyCapabilities(
                wireAPIs: ["responses", "chat"],
                tierModelKeys: ["sonnet", "haiku"],
                supportsCustomHeaders: true,
                authStyles: [.bearerToken, .apiKey, .none]
            )
        )
    }

    init(kind: String = "proxymock", localProxy: ResolvedCustomProxy? = nil) {
        self.kind = kind
        self.replay = ReplayDriver(pace: .milliseconds(1), kind: kind)
        self.state = OSAllocatedUnfairLock(initialState: State(localProxy: localProxy))
    }

    func setLocalProxy(_ value: ResolvedCustomProxy?) {
        state.withLock { $0.localProxy = value }
    }

    func lastProbeEnv() -> [String: String] {
        state.withLock(\.lastProbeEnv)
    }

    func cleanedHomeCount() -> Int {
        state.withLock { $0.cleanedHomes.count }
    }

    func detectLocalProxy(baseEnvironment: [String: String]) -> ResolvedCustomProxy? {
        state.withLock(\.localProxy)
    }

    func validateCustomProxy(_ config: CustomProxyConfig, secret: String?, headers: [String: String]) throws -> CustomProxyConfig {
        if config.source == .localSync { return CustomProxyConfig(source: .localSync) }
        let url = try CustomProxyValidation.normalizeBaseURL(config.baseURL)
        _ = try CustomProxyValidation.validateSecret(secret)
        let cleanHeaders = try CustomProxyValidation.validateHeaders(headers)
        let defaultModel = try CustomProxyValidation.validateSingleModelID(config.defaultModel)
        let modelIDs = try CustomProxyValidation.validateModelIDs(config.modelIDs)
        return CustomProxyConfig(
            source: .manual,
            baseURL: url,
            authStyle: config.authStyle,
            wireAPI: config.wireAPI ?? "responses",
            defaultModel: defaultModel,
            modelIDs: modelIDs,
            tierModels: config.tierModels,
            headerNames: cleanHeaders.keys.sorted()
        )
    }

    func applyCustomProxy(
        _ config: CustomProxyConfig,
        secret: String?,
        headers: [String: String],
        baseEnvironment: [String: String],
        isolatedHome: URL,
        into environment: inout [String: String]
    ) throws -> ProxyConfigSummary {
        let resolved: ResolvedCustomProxy
        switch config.source {
        case .localSync:
            guard let local = state.withLock(\.localProxy) else {
                environment["MOCK_PROXY_MISSING"] = "1"
                return ProxyConfigSummary(source: .localSync, baseURL: "")
            }
            resolved = local
        case .manual:
            resolved = ResolvedCustomProxy(
                detectedSource: "manual",
                baseURL: config.baseURL,
                authStyle: config.authStyle,
                secret: config.authStyle == .none ? nil : secret,
                wireAPI: config.wireAPI ?? "responses",
                defaultModel: config.defaultModel,
                modelIDs: config.modelIDs,
                tierModels: config.tierModels,
                customHeaders: headers
            )
        }
        if CustomProxyValidation.isLoopbackBaseURL(resolved.baseURL) {
            CustomProxyValidation.appendLoopbackNoProxy(to: &environment)
        }
        environment["MOCK_PROXY_URL"] = resolved.baseURL
        if let secret = resolved.secret { environment["MOCK_PROXY_SECRET"] = secret }
        if !resolved.customHeaders.isEmpty {
            environment["MOCK_PROXY_HEADERS"] = resolved.customHeaders.sorted(by: { $0.key < $1.key })
                .map { "\($0.key)=\($0.value)" }.joined(separator: ";")
        }
        if let defaultModel = resolved.defaultModel { environment["MOCK_PROXY_MODEL"] = defaultModel }
        return resolved.summary(source: config.source)
    }

    func cleanupCustomProxy(isolatedHome: URL) {
        state.withLock { $0.cleanedHomes.append(isolatedHome) }
    }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        state.withLock { $0.lastProbeEnv = context.environment }
        var caps = ReplayDriver.capabilities
        caps.accountUsage = true
        caps.customProxy = descriptor.customProxy
        if context.environment["MOCK_PROXY_MISSING"] == "1" {
            return ProbeResult(
                state: .error,
                version: "1.0.0",
                executablePath: "/usr/bin/true",
                capabilities: caps,
                error: DomainError(VPErrorCode.providerProxyConfigMissing, ["driver": kind])
            )
        }
        if let url = context.environment["MOCK_PROXY_URL"], !url.isEmpty {
            let modelID = context.environment["MOCK_PROXY_MODEL"] ?? "proxy-default"
            return ProbeResult(
                state: .ready,
                version: "1.0.0",
                executablePath: "/usr/bin/true",
                capabilities: caps,
                models: [ModelInfo(id: modelID, displayName: modelID, isDefault: true)],
                account: AccountInfo(kind: "custom")
            )
        }
        return ProbeResult(
            state: .notLoggedIn,
            version: "1.0.0",
            executablePath: "/usr/bin/true",
            capabilities: caps,
            error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind])
        )
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        try await replay.openSession(request)
    }
}

@Suite struct ProxyConfigHostTests {
    @Test func hostProxyRPCLifecycleProtectsSecretsAndPreservesAuthModeAcrossProbes() async throws {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-proxy-host-\(UUID().uuidString.prefix(8))").path
        let vault = InMemorySecretVault()
        let localSecret = "super-secret-magpie-token-991"
        let localHeaderSecret = "header-secret-value-882"
        let driver = ProxyMockDriver(
            localProxy: ResolvedCustomProxy(
                detectedSource: "magpie",
                sourcePath: "/Users/example/.codex/config.toml",
                baseURL: "http://127.0.0.1:3425/v1",
                authStyle: .bearerToken,
                secret: localSecret,
                wireAPI: "responses",
                defaultModel: "group/dev-steady",
                modelIDs: ["group/dev-steady", "group/free-flash"],
                tierModels: ["sonnet": "group/dev-steady"],
                customHeaders: ["X-Magpie-Key": localHeaderSecret]
            )
        )
        var config = VeilHost.Configuration(
            dataDirectory: dir,
            socketPath: nil,
            worktreesRoot: dir + "/wt",
            scratchRoot: dir + "/scratch",
            drivers: [driver],
            resolveLoginShell: false,
            appVersion: "0.1.0",
            probeOnStart: false
        )
        config.apiKeyVault = vault
        config.secretVault = InMemorySecretVault()
        config.skillGitHubVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()

        let host = try await VeilHost.start(config)
        try await host.probeProviders()
        let (server, app) = InMemoryTransport.pair()
        host.serve(server)
        let client = VPClient(transport: app)
        defer {
            client.close()
            try? FileManager.default.removeItem(atPath: dir)
        }
        _ = try await client.handshake(kind: .macApp, appVersion: "0.1.0")

        let list: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(list.providers.first { $0.driver == "proxymock" })
        #expect(instance.state == .notLoggedIn)
        #expect(instance.capabilities.supportsCustomProxy)
        #expect(instance.capabilities.proxyWireApis == ["responses", "chat"])
        #expect(instance.capabilities.proxySupportsCustomHeaders)

        // 1. Detect local proxy: never leaks secret or header values over RPC.
        let detect: VPProviderLocalProxyDetectResponse = try await client.call(
            .providerLocalProxyDetect,
            VPProviderLocalProxyDetectRequest.with { $0.instanceID = instance.id }
        )
        #expect(detect.detected)
        #expect(detect.sourceKind == "magpie")
        #expect(detect.baseURL == "http://127.0.0.1:3425/v1")
        #expect(detect.hasSecret_p)
        #expect(detect.headerNames == ["X-Magpie-Key"])
        let detectBytes = try detect.serializedData()
        #expect(!String(decoding: detectBytes, as: UTF8.self).contains(localSecret))
        #expect(!String(decoding: detectBytes, as: UTF8.self).contains(localHeaderSecret))

        // 2. Enable Follow Local Config (localSync): becomes ready without login!
        let enabledLocal: VPProviderUpdateResponse = try await client.call(
            .providerProxyConfigPut,
            VPProviderProxyConfigPutRequest.with {
                $0.instanceID = instance.id
                $0.source = .localSync
            }
        )
        #expect(enabledLocal.provider.state == .ready)
        #expect(enabledLocal.provider.authMode == .customProxy)
        #expect(enabledLocal.provider.proxyConfig.source == .localSync)
        #expect(enabledLocal.provider.proxyConfig.detectedSource == "magpie")
        #expect(enabledLocal.provider.models.contains(where: { $0.id == "group/dev-steady" }))
        #expect(driver.lastProbeEnv()["NO_PROXY"]?.contains("127.0.0.1") == true)
        #expect(driver.lastProbeEnv()["MOCK_PROXY_SECRET"] == localSecret)

        // 3. Re-probe preserves .customProxy and picks up local config updates!
        driver.setLocalProxy(ResolvedCustomProxy(
            detectedSource: "magpie",
            sourcePath: "/Users/example/.codex/config.toml",
            baseURL: "http://127.0.0.1:3425/v1",
            authStyle: .bearerToken,
            secret: localSecret,
            wireAPI: "responses",
            defaultModel: "group/free-flash",
            modelIDs: ["group/free-flash"]
        ))
        let refreshed: VPProviderListResponse = try await client.call(
            .providerRefresh,
            VPProviderRefreshRequest.with { $0.instanceID = instance.id }
        )
        let afterRefresh = try #require(refreshed.providers.first { $0.id == instance.id })
        #expect(afterRefresh.authMode == .customProxy)
        #expect(afterRefresh.proxyConfig.defaultModel == "group/free-flash")
        #expect(afterRefresh.models.contains(where: { $0.id == "group/free-flash" }))

        // 4. Switch to Manual mode with importFromLocal: copies secrets directly on host into Keychain.
        driver.setLocalProxy(ResolvedCustomProxy(
            detectedSource: "magpie",
            baseURL: "http://127.0.0.1:3425/v1",
            authStyle: .bearerToken,
            secret: localSecret,
            customHeaders: ["X-Magpie-Key": localHeaderSecret]
        ))
        let manualPut: VPProviderUpdateResponse = try await client.call(
            .providerProxyConfigPut,
            VPProviderProxyConfigPutRequest.with {
                $0.instanceID = instance.id
                $0.source = .manual
                $0.baseURL = "http://127.0.0.1:3425/v1"
                $0.authStyle = .bearerToken
                $0.wireApi = "responses"
                $0.defaultModel = "manual-model"
                $0.importFromLocal = true
            }
        )
        #expect(manualPut.provider.state == .ready)
        #expect(manualPut.provider.authMode == .customProxy)
        #expect(manualPut.provider.proxyConfig.source == .manual)
        #expect(manualPut.provider.proxyConfig.hasSecret_p)
        #expect(manualPut.provider.proxyConfig.headerNames == ["X-Magpie-Key"])
        #expect(driver.lastProbeEnv()["MOCK_PROXY_SECRET"] == localSecret)
        #expect(driver.lastProbeEnv()["MOCK_PROXY_HEADERS"] == "X-Magpie-Key=\(localHeaderSecret)")

        // Changing baseURL without re-entering secret MUST NOT send old secret to a different host!
        let changedHost: VPProviderUpdateResponse = try await client.call(
            .providerProxyConfigPut,
            VPProviderProxyConfigPutRequest.with {
                $0.instanceID = instance.id
                $0.source = .manual
                $0.baseURL = "https://other-proxy.example.com/v1"
                $0.authStyle = .bearerToken
                $0.wireApi = "responses"
                $0.defaultModel = "other-model"
            }
        )
        #expect(!changedHost.provider.proxyConfig.hasSecret_p)
        #expect(driver.lastProbeEnv()["MOCK_PROXY_SECRET"] == nil)

        // Verify ZERO secret bytes exist anywhere in host.sqlite!
        let dbBytes = try Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent(DataDirectory.database))
        let dbLossy = String(decoding: dbBytes, as: UTF8.self)
        #expect(!dbLossy.contains(localSecret))
        #expect(!dbLossy.contains(localHeaderSecret))

        // 5. Delete proxy config: cleans Keychain, projected files, and returns to .vendorCLI / .notLoggedIn.
        let deleted: VPProviderUpdateResponse = try await client.call(
            .providerProxyConfigDelete,
            VPProviderProxyConfigDeleteRequest.with { $0.instanceID = instance.id }
        )
        #expect(deleted.provider.authMode == .vendorCli)
        #expect(deleted.provider.state == .notLoggedIn)
        #expect(!deleted.provider.hasProxyConfig)
        #expect(driver.cleanedHomeCount() == 1)
        #expect((try? vault.get("\(instance.id)/proxy_secret")) == nil)
        #expect((try? vault.get("\(instance.id)/proxy_headers")) == nil)

        await host.shutdown()
    }

    @Test func hostApplyingPreservesCloudAndCustomProxyAuthModesAndSwitchPolicyIsolatesProxy() {
        let model = ModelInfo(id: "group/dev-steady", displayName: "Dev Steady", isDefault: true)
        var caps = Capabilities(permissionModes: [.supervised])
        caps.accountUsage = true
        var base = InstanceRecord(
            id: InstanceID("pin_proxy"),
            driver: "codex",
            authMode: .customProxy,
            state: .ready,
            capabilities: caps,
            models: [model]
        )
        base.proxyConfig = ProxyConfigSummary(source: .localSync, baseURL: "http://127.0.0.1:3425/v1")
        let probe = ProbeResult(state: .ready, version: "0.180.0", executablePath: "/usr/bin/codex",
                                capabilities: caps, account: AccountInfo(kind: "custom"))
        let applied = HostContext.applying(probe, to: base)
        #expect(applied.authMode == .customProxy)
        #expect(!applied.canCheckQuota(for: model))

        var cloud = base
        cloud.authMode = .cloudProvider
        cloud.cloudProvider = "azure"
        cloud.proxyConfig = nil
        let cloudApplied = HostContext.applying(
            ProbeResult(state: .ready, version: "0.180.0", executablePath: "/usr/bin/codex",
                        capabilities: caps, account: AccountInfo(kind: "azure")),
            to: cloud
        )
        #expect(cloudApplied.authMode == .cloudProvider)

        // Switch policy must never mix vendorCLI and customProxy or differing proxy configs.
        let selection = ModelSelection(instance: base.id, model: model.id)
        var otherProxy = base
        otherProxy.id = InstanceID("pin_proxy_2")
        otherProxy.proxyConfig = ProxyConfigSummary(source: .manual, baseURL: "https://other.example/v1")
        #expect(!otherProxy.canReplace(base, model: model, selection: selection, mode: .supervised))

        var sameProxy = base
        sameProxy.id = InstanceID("pin_proxy_3")
        #expect(sameProxy.canReplace(base, model: model, selection: selection, mode: .supervised))
    }
}
