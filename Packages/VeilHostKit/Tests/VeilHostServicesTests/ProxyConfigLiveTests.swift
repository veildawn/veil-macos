import Foundation
import Testing
import VeilClientRuntime
@testable import VeilEngine
@testable import VeilHostServices
import VeilProtocol
@testable import VeilProviders
import VeilSystem
import VeilTransport

/// Opt-in live E2E verification against the user's real local Magpie proxy
/// (`127.0.0.1:3425`) and installed `codex` & `claude` CLIs.
///
/// Runs inside a completely isolated temp `dataDirectory` with `socketPath: nil`
/// and `InMemoryTransport.pair()` so it never connects to, restarts, or modifies
/// any running Veil app/host or real `~/.codex` / `~/.claude` config files.
///
/// Requires Magpie to be running, with `HOME` set to the home directory it
/// configured and `codex` & `claude` resolvable on `PATH`. Run with:
/// `VEIL_PROXY_LIVE=1 swift test --skip-build --filter ProxyConfigLiveTests`
///
/// A sandbox that relocates `HOME`, the XDG directories or the CLI config
/// directories (`CODEX_HOME`, `CLAUDE_CONFIG_DIR`) has to pass the real ones
/// through, e.g.:
/// `env -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_CACHE_HOME -u XDG_STATE_HOME -u CODEX_HOME -u CLAUDE_CONFIG_DIR VEIL_PROXY_LIVE=1 HOME=<real home> PATH=<node bin dir>:/opt/homebrew/bin:/usr/bin:/bin swift test --skip-build --filter ProxyConfigLiveTests`
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VEIL_PROXY_LIVE"] == "1"))
struct ProxyConfigLiveTests {
    private struct LiveNoOpPowerBackend: PowerAssertionBackend {
        func acquire(reason: String) -> UInt32? { nil }
        func release(_ id: UInt32) {}
    }

    private func fileMTime(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    private func collectTurnResult(
        client: VPClient,
        threadID: String,
        turnID: String,
        timeoutSeconds: TimeInterval = 90
    ) async throws -> (turnStatus: VPTurnStatus, error: VPVeilError?, assistantText: String, requestCount: Int) {
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadID })
        defer { client.cancel(stream: stream.sid) }

        let task = Task<ThreadModel, Error> {
            var model = ThreadModel()
            for try await item in stream.items {
                let update = try VPThreadUpdate(serializedBytes: item.payload)
                model.apply(update, seq: item.seq)
                if let turn = model.turns[turnID],
                   [.completed, .failed, .interrupted, .limited].contains(turn.status) {
                    return model
                }
                if !model.openRequests.isEmpty {
                    return model
                }
            }
            return model
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(timeoutSeconds))
            task.cancel()
        }
        defer { timer.cancel() }

        let model = try await task.value
        let turn = model.turns[turnID]
        let assistantText = model.timeline
            .filter { $0.kind == .assistantMessage }
            .map(\.text)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (turn?.status ?? .unspecified, turn?.hasError == true ? turn?.error : nil, assistantText, model.openRequests.count)
    }

    @Test func liveMagpieNoLoginCodexAndClaudeRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-proxy-live-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let realHome = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let codexConfigPath = (realHome as NSString).appendingPathComponent(".codex/config.toml")
        let claudeSettingsPath = (realHome as NSString).appendingPathComponent(".claude/settings.json")
        let codexMTimeBefore = fileMTime(codexConfigPath)
        let claudeMTimeBefore = fileMTime(claudeSettingsPath)

        // Capture non-generic local secrets in memory purely to assert they never leak to SQLite or projected files.
        let codexLocalSecret = CodexProxy.detectLocal(baseEnvironment: ProcessInfo.processInfo.environment)?.secret
        let claudeLocalSecret = ClaudeProxy.detectLocal(baseEnvironment: ProcessInfo.processInfo.environment)?.secret
        let secretsToGuard = [codexLocalSecret, claudeLocalSecret]
            .compactMap { $0 }
            .filter { $0.count >= 6 && $0.lowercased() != "magpie" }

        var config = VeilHost.Configuration(
            dataDirectory: root.appendingPathComponent("data").path,
            socketPath: nil,
            worktreesRoot: root.appendingPathComponent("wt").path,
            scratchRoot: root.appendingPathComponent("scratch").path,
            drivers: [CodexDriver(), ClaudeDriver()],
            resolveLoginShell: false,
            appVersion: "0.2.28-live-test",
            probeOnStart: false
        )
        let apiKeyVault = InMemorySecretVault()
        config.apiKeyVault = apiKeyVault
        config.secretVault = InMemorySecretVault()
        config.skillGitHubVault = InMemorySecretVault()
        config.inboundMCPSecretVault = InMemorySecretVault()
        config.keepAwakeBackend = LiveNoOpPowerBackend()

        let host = try await VeilHost.start(config)
        let (server, app) = InMemoryTransport.pair()
        host.serve(server)
        let client = VPClient(transport: app)
        var cleanedUp = false
        defer {
            if !cleanedUp {
                client.close()
                Task { await host.shutdown() }
            }
            try? FileManager.default.removeItem(at: root)
        }

        _ = try await client.handshake(kind: .macApp, appVersion: "0.2.28-live-test")
        try await host.probeProviders()

        let initialList: VPProviderListResponse = try await client.call(.providerList)
        let codex = try #require(initialList.providers.first { $0.driver == "codex" })
        let claude = try #require(initialList.providers.first { $0.driver == "claude" })

        print("[LIVE] initial codex state=\(codex.state) auth=\(codex.authMode) version=\(codex.version) exe=\(codex.executablePath)")
        print("[LIVE] initial claude state=\(claude.state) auth=\(claude.authMode) version=\(claude.version) exe=\(claude.executablePath)")

        #expect(codex.state == .notLoggedIn, "Isolated Codex instance must not inherit host login")
        #expect(claude.state == .notLoggedIn, "Isolated Claude instance must not inherit host login")
        #expect(codex.capabilities.supportsCustomProxy)
        #expect(claude.capabilities.supportsCustomProxy)

        var detectedByDriver: [String: VPProviderLocalProxyDetectResponse] = [:]

        for provider in [codex, claude] {
            let detect: VPProviderLocalProxyDetectResponse = try await client.call(
                .providerLocalProxyDetect,
                VPProviderLocalProxyDetectRequest.with { $0.instanceID = provider.id }
            )
            print("[LIVE] detect \(provider.driver): detected=\(detect.detected) sourceKind=\(detect.sourceKind) baseURL=\(detect.baseURL) defaultModel=\(detect.defaultModel) models=\(detect.modelIds.count) hasSecret=\(detect.hasSecret_p) headers=\(detect.headerNames)")
            #expect(detect.detected)
            #expect(detect.sourceKind == "magpie")
            #expect(!detect.baseURL.isEmpty)
            #expect(!detect.modelIds.isEmpty)
            detectedByDriver[provider.driver] = detect

            // Never leak non-generic secret over RPC detection response.
            let detectText = String(decoding: try detect.serializedData(), as: UTF8.self)
            for secret in secretsToGuard {
                #expect(!detectText.contains(secret))
            }

            let enabled: VPProviderUpdateResponse = try await client.call(
                .providerProxyConfigPut,
                VPProviderProxyConfigPutRequest.with {
                    $0.instanceID = provider.id
                    $0.source = .localSync
                }
            )
            let ready = enabled.provider
            let defaultModelID = ready.models.first(where: \.isDefault)?.id ?? ""
            print("[LIVE] enabled \(provider.driver): state=\(ready.state) auth=\(ready.authMode) source=\(ready.proxyConfig.source) detectedSource=\(ready.proxyConfig.detectedSource) models=\(ready.models.count) defaultModel=\(defaultModelID) error=\(ready.error.code)")
            #expect(ready.state == .ready)
            #expect(ready.authMode == .customProxy)
            #expect(ready.proxyConfig.source == .localSync)
            #expect(ready.proxyConfig.detectedSource == "magpie")
            #expect(!ready.models.isEmpty)

            // Execute a real turn through VeilHost using the default proxy model.
            let created: VPThreadCreateResponse = try await client.call(
                .threadCreate,
                VPThreadCreateRequest.with {
                    $0.workspaceMode = .scratch
                    $0.runtimeMode = .supervised
                    $0.selection = .with {
                        $0.instanceID = ready.id
                        $0.model = ""
                    }
                    $0.initialMessage = .with {
                        $0.text = "Reply with exactly: VEIL_PROXY_OK"
                    }
                }
            )
            let outcome = try await collectTurnResult(
                client: client,
                threadID: created.threadID,
                turnID: created.turnID,
                timeoutSeconds: 90
            )
            print("[LIVE] turn \(provider.driver): status=\(outcome.turnStatus) requests=\(outcome.requestCount) error=\(outcome.error?.code ?? "none") args=\(outcome.error?.args ?? [:]) reply=\(outcome.assistantText.debugDescription)")
            #expect(outcome.requestCount == 0, "\(provider.driver) should not request tool approvals for a plain text reply")
            #expect(outcome.turnStatus == .completed, "\(provider.driver) turn failed: \(String(describing: outcome.error))")
            #expect(outcome.assistantText.localizedCaseInsensitiveContains("VEIL_PROXY_OK"), "\(provider.driver) unexpected reply: \(outcome.assistantText)")
        }

        // Verify isolated Claude projected settings strips host hooks/plugins/permissions/mcpServers and secrets.
        let claudeProjected = root
            .appendingPathComponent("data/\(DataDirectory.agents)/\(claude.id)/home/\(ClaudeProxy.projectedSettingsRelativePath)")
        let claudeProjectedData = try Data(contentsOf: claudeProjected)
        let claudeProjectedText = String(decoding: claudeProjectedData, as: UTF8.self)
        print("[LIVE] claude projected settings bytes=\(claudeProjectedData.count)")
        for forbidden in ["\"hooks\"", "\"statusLine\"", "\"enabledPlugins\"", "\"extraKnownMarketplaces\"", "\"permissions\"", "\"mcpServers\""] {
            #expect(!claudeProjectedText.contains(forbidden), "Projected settings leaked \(forbidden)")
        }
        for secret in secretsToGuard {
            #expect(!claudeProjectedText.contains(secret))
        }

        // Verify Manual mode + importFromLocal + Delete cleanup on Claude.
        let claudeDetect = try #require(detectedByDriver["claude"])
        let manualRes: VPProviderUpdateResponse = try await client.call(
            .providerProxyConfigPut,
            VPProviderProxyConfigPutRequest.with {
                $0.instanceID = claude.id
                $0.source = .manual
                $0.importFromLocal = true
                $0.baseURL = claudeDetect.baseURL
                $0.authStyle = claudeDetect.authStyle
                $0.defaultModel = claudeDetect.defaultModel
                $0.modelIds = Array(claudeDetect.modelIds.prefix(3))
            }
        )
        print("[LIVE] manual claude: state=\(manualRes.provider.state) auth=\(manualRes.provider.authMode) source=\(manualRes.provider.proxyConfig.source) hasSecret=\(manualRes.provider.proxyConfig.hasSecret_p) models=\(manualRes.provider.models.count)")
        #expect(manualRes.provider.state == .ready)
        #expect(manualRes.provider.authMode == .customProxy)
        #expect(manualRes.provider.proxyConfig.source == .manual)

        let deletedRes: VPProviderUpdateResponse = try await client.call(
            .providerProxyConfigDelete,
            VPProviderProxyConfigDeleteRequest.with { $0.instanceID = claude.id }
        )
        print("[LIVE] deleted claude: state=\(deletedRes.provider.state) auth=\(deletedRes.provider.authMode) hasProxyConfig=\(deletedRes.provider.hasProxyConfig)")
        #expect(deletedRes.provider.authMode == .vendorCli)
        #expect(deletedRes.provider.state == .notLoggedIn)
        #expect(!deletedRes.provider.hasProxyConfig)
        #expect(!FileManager.default.fileExists(atPath: claudeProjected.path))

        // Verify SQLite never stores non-generic proxy tokens.
        let dbBytes = try Data(contentsOf: root.appendingPathComponent("data/\(DataDirectory.database)"))
        let dbText = String(decoding: dbBytes, as: UTF8.self)
        for secret in secretsToGuard {
            #expect(!dbText.contains(secret))
        }

        // Verify real local CLI config files were never modified.
        #expect(fileMTime(codexConfigPath) == codexMTimeBefore)
        #expect(fileMTime(claudeSettingsPath) == claudeMTimeBefore)

        cleanedUp = true
        client.close()
        await host.shutdown()
    }
}
