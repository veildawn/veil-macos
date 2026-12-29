import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilToolchain
import VeilTransport
@testable import VeilHostServices

/// An agent whose probe reads marker files, so a test installer and login
/// can change what the passive probe sees.
private struct MarkerDriver: ProviderDriver {
    let kind = "fake"
    let directory: String

    func probe(_ context: ProbeContext) async -> ProbeResult {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: "\(directory)/installed") else { return ProbeResult(state: .notInstalled, capabilities: Capabilities()) }
        guard fileManager.fileExists(atPath: "\(directory)/logged-in") else {
            return ProbeResult(state: .notLoggedIn, version: "1.0.0", capabilities: Capabilities())
        }
        return ProbeResult(state: .ready, version: "1.0.0", capabilities: Capabilities())
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession { throw ProviderFailure(VPErrorCode.providerNotInstalled) }
}

private struct SetupFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-setup-\(UUID().uuidString.prefix(8))").path
    let socket = "/tmp/veil-setup-\(UUID().uuidString.prefix(8)).sock"

    /// The "installer" announces itself and drops the installed marker; the
    /// "login" prints a link, waits for Enter, then drops the logged-in marker.
    func start(login: String?, recommendedVersion: String? = nil, installer: String? = nil, timeout: Duration = .seconds(600)) async throws -> VeilHost {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let script = "\(directory)/login.sh"
        if let login {
            try "#!/bin/sh\n\(login)\n".write(toFile: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        }
        let entry = ManifestEntry(driver: "fake", executable: "fake", defaultDirectories: [], minimumVersion: "1.0.0", recommendedVersion: recommendedVersion,
                                  knownBadVersions: [], installCommand: installer ?? "echo Installing fake; touch \(directory)/installed",
                                  installDomains: ["example.com"], updateCommand: "fake update", loginCommand: login == nil ? nil : script, documentID: "agents.fake")
        var configuration = VeilHost.Configuration(dataDirectory: "\(directory)/data", socketPath: socket, worktreesRoot: "\(directory)/w",
                                                   scratchRoot: "\(directory)/s", drivers: [MarkerDriver(directory: directory)],
                                                   resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        configuration.manifest = [entry]
        configuration.loginTimeout = timeout
        configuration.loginPollInterval = .milliseconds(100)
        let host = try await VeilHost.start(configuration)
        try await host.probeProviders()
        return host
    }

    func client() async throws -> VPClient {
        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        return client
    }
}

/// Follows setup progress until `done` holds; returns the last flow and all output.
private func follow(_ client: VPClient, _ instance: String, timeout: Duration = .seconds(15),
                    onUpdate: @escaping @Sendable (VPProviderSetupUpdate) async throws -> Void = { _ in },
                    until done: @escaping @Sendable (VPSetupFlow) -> Bool) async throws -> (VPSetupFlow, String) {
    let stream = client.subscribe(.providerSetupSubscribe, VPProviderSetupSubscribeRequest.with { $0.instanceID = instance })
    return try await withThrowingTaskGroup(of: (VPSetupFlow, String)?.self) { group in
        group.addTask {
            var output = ""
            for try await item in stream.items {
                let update = try VPProviderSetupUpdate(serializedBytes: item.payload)
                let text = String(decoding: update.output, as: UTF8.self)
                output = update.reset ? text : output + text
                try await onUpdate(update)
                if done(update.flow) { return (update.flow, output) }
            }
            return nil
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            return nil
        }
        let first = try await group.next() ?? nil
        group.cancelAll()
        guard let first else { throw CancellationError() }
        return first
    }
}

@Suite(.serialized) struct SetupFlowTests {
    @Test(arguments: ["unknown", "menu", "browser"])
    func grokOnlyTimesOutWhileWaitingForUsableOptions(_ scenario: String) async throws {
        struct Observer: ProcessObserver {
            func started(_ stamp: ProcessStamp, kind: String, owner: String) {}
            func exited(_ stamp: ProcessStamp) {}
        }
        let directory = SetupFixture().directory
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let script = directory + "/grok"
        try """
        #!/bin/sh
        test -t 0 && test -t 1 && test "$TERM" = xterm-256color || exit 1
        case "\(scenario)" in
          unknown) echo 'Choose a sign-in method'; echo '▶ Unknown method' ;;
          menu)
            echo 'Choose a sign-in method'
            echo '▶ Sign in with Grok Build'
            printf '  Sign in with Grok\\033[38;5;12m   last used\\033[39m\\n'
            echo 'Select ↑/↓ | Continue Enter | Cancel Esc'
            echo 'Checking for updates...' ;;
          browser) echo 'Open this URL in a browser to sign in: https://accounts.x.ai/oauth2/authorize' ;;
        esac
        /bin/sleep 1
        exit 1
        """.write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let record = InstanceRecord(id: .make(), driver: "grok", authMode: .vendorCLI, state: .notLoggedIn,
                                    capabilities: Capabilities(), models: [])
        let flows = SetupFlows(hooks: .init(
            instance: { _ in record }, manifest: { ProviderManifest.entry(for: $0) }, environment: { [:] },
            isolated: { _, _ in ["HOME": directory, "PATH": directory, "TERM": "dumb"] },
            refreshEnvironment: {}, probe: { _, _ in .notLoggedIn }, mark: { _, _ in }, observer: Observer(),
            loginTimeout: .seconds(3), grokMenuTimeout: .milliseconds(350)))
        let stream = await flows.watch(record.id)
        try await flows.start(record.id, action: .login)
        // The CLI exits after the menu deadline but before the overall deadline.
        var prompt = VPLoginChallenge()
        for await update in stream {
            if update.hasLogin { prompt = update.login }
            if update.flow.phase == .failed {
                #expect(update.flow.loginTimedOut == (scenario == "unknown"))
                #expect(!update.flow.acceptsInput && update.flow.promptID.isEmpty)
                break
            }
        }
        if scenario == "browser" {
            #expect(prompt.kind == .browser && !prompt.authorizationURL.isEmpty)
        } else {
            #expect(prompt.kind == .choice)
            #expect(prompt.choices.isEmpty == (scenario == "unknown"))
        }
        await flows.cancelAll()
    }

    @Test func kimiInstallAndRegionChangeRefreshTheIsolatedACPCatalog() async throws {
        try await checkRegionChanges(profile: .kimi, sites: ["mainland-cn": "kimi.com", "global": "kimi.ai"], browser: false)
    }

    @Test func workBuddyInstallAndRegionChangeRefreshTheIsolatedACPCatalog() async throws {
        try await checkRegionChanges(profile: .workbuddy, sites: ["mainland-cn": "codebuddy.cn", "global": "codebuddy.ai"], browser: true)
    }

    private func checkRegionChanges(profile original: ACPProfile, sites: [String: String], browser: Bool) async throws {
        let fixture = SetupFixture()
        let root = fixture.directory
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        // Login and catalog refresh must use the same private home, whether
        // login uses an ACP request or the CLI's terminal command.
        let script = browser ? #"""
        #!/bin/sh
        set -eu
        test "$CODEBUDDY_CONFIG_DIR" = "$HOME/.codebuddy"
        test "$CODEBUDDY_AUTH_FILE_PATH" = "$HOME/.codebuddy/auth/session.info"
        test -n "$VEIL_AGENT_INSTANCE"
        if [ "$1" = --version ]; then echo 2.192.0; exit 0; fi
        test "$*" = "--acp --strict-mcp-config --setting-sources user"
        read -r request
        echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"authMethods":[{"id":"internal"},{"id":"external"}]}}'
        read -r request
        case "$request" in
          *authenticate*)
            if env | grep -Eq '^CODEBUDDY_(API_KEY|INTERNET_ENVIRONMENT)='; then exit 1; fi
            case "$request" in
              *internal*) echo mainland-cn > "$CODEBUDDY_AUTH_FILE_PATH" ;;
              *external*) echo global > "$CODEBUDDY_AUTH_FILE_PATH" ;;
              *) exit 1 ;;
            esac
            echo '{"jsonrpc":"2.0","id":2,"result":{"_meta":{"account":"PRIVATE_LOGIN"}}}' ;;
          *session*new*)
            if env | grep -q '^CODEBUDDY_API_KEY='; then
              region=key
            elif [ -s "$CODEBUDDY_AUTH_FILE_PATH" ]; then
              region=$(cat "$CODEBUDDY_AUTH_FILE_PATH")
            else
              echo '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}'
              read -r request
              exit 0
            fi
            printf '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"w","models":{"availableModels":[{"modelId":"%s"}]}}}\n' "$region"
            echo '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"w","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"compact"}]}}}' ;;
          *) exit 1 ;;
        esac
        read -r request
        """# : """
        #!/bin/sh
        set -eu
        test "$KIMI_CODE_HOME" = "$HOME/.kimi-code"
        test -n "$VEIL_AGENT_INSTANCE"
        case "$1" in
          --version) echo 2.10.1 ;;
          login)
            test "$#" = 3
            test "$2" = --region
            echo "$3" > "$KIMI_CODE_HOME/test-region" ;;
          acp)
            read -r request
            echo '{"id":1,"result":{"protocolVersion":1}}'
            read -r request
            if [ ! -s "$KIMI_CODE_HOME/test-region" ]; then
              echo '{"id":2,"error":{"code":-32000,"message":"Authentication required"}}'
              read -r request
              exit 0
            fi
            region=$(cat "$KIMI_CODE_HOME/test-region")
            printf '{"id":2,"result":{"models":{"availableModels":[{"modelId":"%s"}]}}}\\n' "$region"
            read -r request ;;
          *) exit 1 ;;
        esac
        """
        try script.write(toFile: "\(root)/installer", atomically: true, encoding: .utf8)
        var profile = original
        profile.executable = "\(root)/fake-\(profile.kind)"
        var entry = try #require(ProviderManifest.entry(for: profile.kind))
        entry.installCommand = "/usr/bin/install -m 755 \(root)/installer \(profile.executable)"
        let executable = entry.executable
        entry.loginVariants = entry.loginVariants?.mapValues { profile.executable + $0.dropFirst(executable.count) }
        var config = VeilHost.Configuration(dataDirectory: "\(root)/data", socketPath: fixture.socket, worktreesRoot: "\(root)/w",
                                            scratchRoot: "\(root)/s", drivers: [ACPDriver(profile)], resolveLoginShell: false,
                                            appVersion: "test", probeOnStart: false)
        config.manifest = [entry]
        config.apiKeyVault = InMemorySecretVault()
        let host = try await VeilHost.start(config)
        defer {
            Task {
                await host.shutdown()
                try? FileManager.default.removeItem(atPath: root)
            }
        }
        try await host.probeProviders()
        let client = try await fixture.client()
        defer { client.close() }
        let instance = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        #expect(instance.state == .notInstalled)
        #expect(instance.capabilities.accountLoginTargets == sites)
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "login_target"])) {
            let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
                $0.instanceID = instance.id
                $0.action = .install
                $0.loginTarget = "global"
            })
        }

        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
            $0.instanceID = instance.id
            $0.action = .install
        })
        let (install, _) = try await follow(client, instance.id, until: { [.failed, .succeeded].contains($0.phase) })
        try #require(install.phase == .succeeded)
        #expect(install.command == entry.installCommand)
        #expect(install.steps == 1 && install.stepAction == .install)
        let installed = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        #expect(installed.state == .notLoggedIn)

        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "login_target"])) {
            let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
                $0.instanceID = instance.id
                $0.action = .login
                $0.loginTarget = "global --other"
            })
        }
        for target in ["global", "mainland-cn"] {
            if browser && target == "mainland-cn" {
                let keyed: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
                    $0.instanceID = instance.id
                    $0.apiKey = "fixture-temporary"
                })
                #expect(keyed.provider.authMode == .apiKey)
            }
            let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with {
                $0.instanceID = instance.id
                $0.loginTarget = target
            })
            try #require(plan.plan.action == .login)
            let login = try #require(entry.loginVariants?[target])
            try #require(plan.plan.commands == [login])
            // Progress is live only. Consume the initial snapshot (which can
            // still be the previous region's success) before starting the CLI.
            let stream = client.subscribe(.providerSetupSubscribe, VPProviderSetupSubscribeRequest.with { $0.instanceID = instance.id })
            defer { client.cancel(stream: stream.sid) }
            let initial = try #require(try await stream.items.first { _ in true })
            try #require(try VPProviderSetupUpdate(serializedBytes: initial.payload).reset)
            let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
                $0.instanceID = instance.id
                $0.action = .login
                $0.loginTarget = target
            })
            let updates = try await follow(stream.items, into: [VPProviderSetupUpdate](), timeout: .seconds(15), apply: { updates, item in
                updates.append(try VPProviderSetupUpdate(serializedBytes: item.payload))
            }, until: { updates in
                guard let step = updates.last?.flow else { return false }
                return [.succeeded, .failed, .cancelled].contains(step.phase)
            })
            if browser {
                #expect(updates.contains { $0.login.kind == .browser })
                #expect(updates.filter { $0.flow.stepAction == .login }.allSatisfy { $0.output.isEmpty })
            }
            let steps = updates.map(\.flow)
            let flow = try #require(steps.last)
            try #require(flow.phase == .succeeded)
            #expect(flow.command == login)
            #expect(steps.contains { $0.phase == .running && $0.action == .login && $0.step == 1 && $0.hasAcceptsInput && !$0.acceptsInput })
            let updated = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
            #expect(updated.isReady)
            #expect(updated.authMode == .vendorCli)
            #expect(updated.models.map(\.id) == [target])
            #expect(updated.models.allSatisfy { $0.promptLoginTarget.isEmpty })
        }
    }

    @Test func loginEchoNeverEntersLiveOrReplayOutput() async throws {
        let fixture = SetupFixture()
        let host = try await fixture.start(login: """
        printf 'Paste authorization code: '
        read line
        echo "$line"
        test "$line" = 'SYNTHETIC_ONLY' || exit 2
        touch \(fixture.directory)/logged-in
        """)
        defer { Task { await host.shutdown() } }
        try "".write(toFile: "\(fixture.directory)/installed", atomically: true, encoding: .utf8)
        try await host.probeProviders()
        let client = try await fixture.client()
        defer { client.close() }
        let id = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first?.id)
        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
            $0.instanceID = id; $0.action = .login
        })
        let (flow, _) = try await follow(client, id, onUpdate: { update in
            #expect(update.output.isEmpty)
            #expect(!String(describing: update).contains("SYNTHETIC_ONLY"))
            if update.login.kind == .secret {
                for key in ["stale", update.flow.promptID] {
                    let _: VPEmpty = try await client.call(.providerSetupInput, VPProviderSetupInputRequest.with {
                        $0.instanceID = id
                        $0.promptID = key
                        $0.data = Data((key == "stale" ? "STALE\r" : "SYNTHETIC_ONLY\r").utf8)
                    })
                }
            }
        }, until: { [.failed, .succeeded].contains($0.phase) })
        #expect(flow.phase == .succeeded)
        let (_, replay) = try await follow(client, id, onUpdate: { update in
            #expect(!update.hasLogin)
        }, until: { _ in true })
        #expect(replay.isEmpty)
    }

    @Test func timeoutReleasesPromptAndAllowsReplanning() async throws {
        let fixture = SetupFixture()
        let host = try await fixture.start(login: "echo 'Device code: FAKE-0000'; read line", timeout: .milliseconds(450))
        defer { Task { await host.shutdown() } }
        try "".write(toFile: "\(fixture.directory)/installed", atomically: true, encoding: .utf8)
        try await host.probeProviders()
        let client = try await fixture.client()
        defer { client.close() }
        let id = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first?.id)
        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
            $0.instanceID = id; $0.action = .login
        })
        let (flow, output) = try await follow(client, id, until: { $0.phase == .failed })
        #expect(flow.loginTimedOut && !flow.acceptsInput && flow.promptID.isEmpty)
        #expect(output.isEmpty)
        let retry: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with { $0.instanceID = id })
        #expect(retry.plan.action == .login)
    }

    @Test func signedOutUpdatePlanDoesNotReplaceLogin() async throws {
        let fixture = SetupFixture()
        let host = try await fixture.start(login: "exit 0", recommendedVersion: "2.0.0")
        defer { Task { await host.shutdown() } }
        try Data().write(to: URL(fileURLWithPath: fixture.directory + "/installed"))
        let client = try await fixture.client()
        defer { client.close() }
        let list: VPProviderListResponse = try await client.call(.providerRefresh, VPProviderRefreshRequest())
        let instance = try #require(list.providers.first { $0.driver == "fake" })
        #expect(instance.state == .notLoggedIn)
        #expect(instance.availableVersion == "2.0.0")
        var request = VPProviderSetupPlanRequest.with { $0.instanceID = instance.id }
        let login: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, request)
        #expect(login.plan.action == .login)
        request.forUpdate = true
        let update: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, request)
        #expect(update.plan.action == .update)
        #expect(update.plan.manual)
        #expect(update.plan.commands == ["fake update"])
    }

    @Test func installOnlyCanRetryAfterNonzeroExitAndRemainSignedOut() async throws {
        let fixture = SetupFixture()
        let command = """
        if [ ! -f \(fixture.directory)/retry ]; then
          touch \(fixture.directory)/retry
          echo "success banner before exit"
          exit 23
        fi
        echo "Warning: fixture warning"
        touch \(fixture.directory)/installed
        """
        let host = try await fixture.start(login: nil, installer: command)
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let list: VPProviderListResponse = try await client.call(.providerList)
        let id = try #require(list.providers.first { $0.driver == "fake" }?.id)
        for attempt in 1...2 {
            let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, .with { $0.instanceID = id })
            #expect(plan.plan.commands == [command])
            #expect(plan.plan.canRetry(after: .install))
            let _: VPEmpty = try await client.call(.providerSetupStart, .with { $0.instanceID = id; $0.action = .install })
            let (flow, log) = try await follow(client, id, until: { [.failed, .succeeded].contains($0.phase) })
            let after: VPProviderListResponse = try await client.call(.providerList)
            let provider = try #require(after.providers.first { $0.id == id })
            if attempt == 1 {
                #expect(flow.phase == .failed)
                #expect(flow.error.args["code"] == "23")
                #expect(log.contains("success banner"))
                #expect(provider.state == .notInstalled)
            } else {
                #expect(flow.phase == .succeeded)
                #expect(log.contains("Warning"))
                #expect(provider.state == .notLoggedIn)
                #expect(provider.version == "1.0.0")
                #expect(!provider.isReady)
            }
        }
    }

    @Test func loginFailureAfterInstallationDoesNotReinstall() async throws {
        let fixture = SetupFixture()
        let host = try await fixture.start(login: "exit 0")
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let list: VPProviderListResponse = try await client.call(.providerList)
        let id = try #require(list.providers.first { $0.driver == "fake" }?.id)
        let _: VPEmpty = try await client.call(.providerSetupStart, .with { $0.instanceID = id; $0.action = .install })
        let (install, _) = try await follow(client, id, until: { [.failed, .succeeded].contains($0.phase) })
        try #require(install.phase == .succeeded)
        let _: VPEmpty = try await client.call(.providerSetupStart, .with { $0.instanceID = id; $0.action = .login })
        let (flow, _) = try await follow(client, id, until: { [.failed, .succeeded].contains($0.phase) })
        #expect(flow.phase == .failed)
        #expect(flow.error.code == VPErrorCode.setupNotReady)
        #expect(flow.stepAction == .login)
        let next: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, .with { $0.instanceID = id })
        #expect(next.plan.action == .login)
        #expect(next.plan.commands.count == 1)
        #expect(!next.plan.canRetry(after: .install))
        #expect(!next.plan.canRetry(after: .update))
    }

    @Test func installWaitsForExplicitLogin() async throws {
        let fixture = SetupFixture()
        let host = try await fixture.start(login: "echo 'Open https://example.com/device then press Enter'\nread line\ntouch \(fixture.directory)/logged-in")
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first { $0.driver == "fake" })
        #expect(instance.state == .notInstalled)

        let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with { $0.instanceID = instance.id })
        #expect(plan.plan.action == .install)
        #expect(plan.plan.commands == ["echo Installing fake; touch \(fixture.directory)/installed"])
        #expect(plan.plan.domains == ["example.com"])
        #expect(!plan.plan.manual)

        // Asking for a step the plan does not offer is refused.
        await #expect(throws: VPRemoteError.self) {
            let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with { $0.instanceID = instance.id; $0.action = .update })
        }
        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with { $0.instanceID = instance.id; $0.action = .install })
        let (install, log) = try await follow(client, instance.id, until: { [.succeeded, .failed, .cancelled].contains($0.phase) })
        try #require(install.phase == .succeeded)
        #expect(install.steps == 1 && install.stepAction == .install)
        #expect(log.contains("Installing fake"))
        let installed: VPProviderListResponse = try await client.call(.providerList)
        #expect(installed.providers.first { $0.id == instance.id }?.state == .notLoggedIn)

        let login: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, .with { $0.instanceID = instance.id })
        #expect(login.plan.action == .login)
        #expect(login.plan.commands == ["\(fixture.directory)/login.sh"])
        let _: VPEmpty = try await client.call(.providerSetupStart, .with { $0.instanceID = instance.id; $0.action = .login })
        let (flow, output) = try await follow(client, instance.id, onUpdate: { update in
            // The user presses Enter in the visible terminal.
            if update.login.kind == .enter && !update.flow.promptID.isEmpty {
                let _: VPEmpty = try await client.call(.providerSetupInput, VPProviderSetupInputRequest.with {
                    $0.instanceID = instance.id
                    $0.promptID = update.flow.promptID
                    $0.data = Data("\r".utf8)
                })
            }
        }, until: { [.succeeded, .failed, .cancelled].contains($0.phase) })
        #expect(flow.phase == .succeeded)
        #expect(flow.steps == 1 && flow.stepAction == .login)
        #expect(!output.contains("Installing fake"))
        #expect(!output.contains("https://example.com/device"))

        let after: VPProviderListResponse = try await client.call(.providerList)
        #expect(after.providers.first { $0.id == instance.id }?.state == .ready)
        let nothing: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with { $0.instanceID = instance.id })
        #expect(!nothing.hasPlan)
        client.close()
    }

    @Test func aLingeringLoginEndsOnceTheProbeSaysReady() async throws {
        let fixture = SetupFixture()
        // Logs in at once, then keeps running like a local callback server.
        let host = try await fixture.start(login: "touch \(fixture.directory)/logged-in\necho waiting\nsleep 30")
        defer { Task { await host.shutdown() } }
        try "".write(toFile: "\(fixture.directory)/installed", atomically: true, encoding: .utf8)
        try await host.probeProviders()
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first)
        #expect(instance.state == .notLoggedIn)
        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with { $0.instanceID = instance.id; $0.action = .login })
        let (flow, _) = try await follow(client, instance.id, until: { [.succeeded, .failed, .cancelled].contains($0.phase) })
        #expect(flow.phase == .succeeded)
        client.close()
    }

    @Test func cancellingStopsTheStepAndReprobes() async throws {
        let fixture = SetupFixture()
        let host = try await fixture.start(login: "echo started\nsleep 30")
        defer { Task { await host.shutdown() } }
        try "".write(toFile: "\(fixture.directory)/installed", atomically: true, encoding: .utf8)
        try await host.probeProviders()
        let client = try await fixture.client()
        let instance = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with { $0.instanceID = instance.id; $0.action = .login })
        _ = try await follow(client, instance.id, until: { $0.phase == .running && $0.step == 1 })
        try await Task.sleep(for: .milliseconds(200))
        let during: VPProviderListResponse = try await client.call(.providerList)
        #expect(during.providers.first?.state == .loggingIn)
        await #expect(throws: VPRemoteError(code: VPErrorCode.setupAlreadyRunning, args: ["instance": instance.id])) {
            let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with { $0.instanceID = instance.id; $0.action = .login })
        }
        let _: VPEmpty = try await client.call(.providerSetupCancel, VPProviderSetupCancelRequest.with { $0.instanceID = instance.id })
        let (flow, _) = try await follow(client, instance.id, until: { [.succeeded, .failed, .cancelled].contains($0.phase) })
        #expect(flow.phase == .cancelled)
        let after: VPProviderListResponse = try await client.call(.providerList)
        #expect(after.providers.first?.state == .notLoggedIn)
        client.close()
    }
}

/// An agent whose version lives in a file, so a test updater can bump it.
private struct VersionedDriver: ProviderDriver {
    let kind = "fake"
    let executable: String
    let versionFile: String

    func probe(_ context: ProbeContext) async -> ProbeResult {
        let version = (try? String(contentsOfFile: versionFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "1.0.0"
        return ProbeResult(state: .ready, version: version, executablePath: executable, capabilities: Capabilities())
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession { throw ProviderFailure(VPErrorCode.providerNotInstalled) }
}

@Suite(.serialized) struct UpdateFlowTests {
    @Test func grokBuildRequiresUpgradeBeforeLoginAndReprobesTheSameInstance() async throws {
        let fixture = SetupFixture()
        let root = fixture.directory
        let home = NSHomeDirectory() + "/.veil-test-grok-\(UUID())"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let grok = home + "/grok"
        let old = """
        #!/bin/sh
        [ "$*" = "--no-auto-update --version" ] || { touch "\(home)/unexpected"; exit 1; }
        echo 'grok 1.0.122 (6601fc1d2a9d)'
        """
        let unified = """
        #!/bin/sh
        case "$*" in
          "--no-auto-update --version") echo 'grok 2.0.31 (6601fc1d2a9d, public 1.0.122) [unified]' ;;
          "--no-auto-update models") echo 'You are not authenticated.'; echo 'Default model: default' ;;
          *) exit 2 ;;
        esac
        """
        try old.write(toFile: grok, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: grok)
        try unified.write(toFile: home + "/unified", atomically: true, encoding: .utf8)
        var profile = ACPProfile.grok
        profile.executable = grok
        var entry = try #require(ProviderManifest.entry(for: profile.kind))
        entry.installCommand = "/usr/bin/install -m 755 '\(home)/unified' '\(grok)'"
        entry.updateCommand = "/usr/bin/false"
        var config = VeilHost.Configuration(dataDirectory: "\(root)/data", socketPath: fixture.socket, worktreesRoot: "\(root)/w",
                                            scratchRoot: "\(root)/s", drivers: [ACPDriver(profile)], resolveLoginShell: false,
                                            appVersion: "test", probeOnStart: false)
        config.apiKeyVault = InMemorySecretVault()
        config.manifest = [entry]
        let host = try await VeilHost.start(config)
        defer {
            Task {
                await host.shutdown()
                try? FileManager.default.removeItem(atPath: root)
            }
        }
        try await host.probeProviders()
        let client = try await fixture.client()
        defer { client.close() }
        let blocked = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        #expect(blocked.state == .versionTooLow)
        #expect(blocked.error.code == VPErrorCode.providerVersionTooLow)
        #expect(blocked.error.args["minimum"] == "2.0.0")
        #expect(blocked.availableVersion == entry.recommendedVersion)
        #expect(!FileManager.default.fileExists(atPath: home + "/unexpected"))
        let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with {
            $0.instanceID = blocked.id
        })
        #expect(plan.plan.action == .update && !plan.plan.manual)
        #expect(plan.plan.commands == [entry.installCommand])
        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
            $0.instanceID = blocked.id
            $0.action = .update
        })
        let (flow, _) = try await follow(client, blocked.id, until: { [.succeeded, .failed, .cancelled].contains($0.phase) })
        #expect(flow.phase == .succeeded)
        let upgraded = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        #expect(upgraded.id == blocked.id)
        #expect(upgraded.version == "2.0.31")
        #expect(upgraded.state == .notLoggedIn)
        #expect(upgraded.models.isEmpty)
    }

    /// A standalone fake CLI the manifest calls outdated (ONB-05): the plan is
    /// automatic, running it bumps the version, and the re-probe turns ready.
    @Test func updateRunsTheOwnedUpdaterAndRefreshes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-update-\(UUID().uuidString.prefix(8))").path
        let socket = "/tmp/veil-update-\(UUID().uuidString.prefix(8)).sock"
        let home = "\(NSHomeDirectory())/.veil-test-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(atPath: home) }
        let bin = "\(home)/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let executable = "\(bin)/fake"
        FileManager.default.createFile(atPath: executable, contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
        let versionFile = "\(directory)/version"
        try "1.0.0".write(toFile: versionFile, atomically: true, encoding: .utf8)
        // The "updater" bumps the version file like a real one swaps the binary.
        let updater = "\(directory)/update.sh"
        try "#!/bin/sh\necho Updating fake\nprintf '\\033[?25l'\nsleep 0.5\nprintf '\\033[?25h\\n'\nprintf '\\033[32mProceed with up'\nprintf 'date? [Y/n]\\033[0m '\nread -t 5 reply || exit 2\n[ \"$reply\" = y ] || exit 3\necho 2.0.0 > \(versionFile)\n".write(toFile: updater, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: updater)

        let entry = ManifestEntry(driver: "fake", executable: "fake", defaultDirectories: [], minimumVersion: "1.0.0", recommendedVersion: "2.0.0",
                                  knownBadVersions: [], installCommand: "true", installDomains: [], updateCommand: updater,
                                  updateDomains: ["example.com"], loginCommand: nil, documentID: "agents.fake")
        var configuration = VeilHost.Configuration(dataDirectory: "\(directory)/data", socketPath: socket, worktreesRoot: "\(directory)/w",
                                                   scratchRoot: "\(directory)/s", drivers: [VersionedDriver(executable: executable, versionFile: versionFile)],
                                                   resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        configuration.manifest = [entry]
        configuration.loginPollInterval = .milliseconds(100)
        let host = try await VeilHost.start(configuration)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()
        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")

        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first)
        // The probe says ready, the manifest disagrees: 2.0.0 is out there.
        #expect(instance.state == .updateAvailable)
        #expect(instance.availableVersion == "2.0.0")
        #expect(instance.version == "1.0.0")

        let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with { $0.instanceID = instance.id })
        #expect(plan.plan.action == .update)
        #expect(!plan.plan.manual)
        #expect(plan.plan.commands == [updater])
        #expect(plan.plan.domains == ["example.com"])

        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with { $0.instanceID = instance.id; $0.action = .update })
        let stream = client.subscribe(.providerSetupSubscribe, VPProviderSetupSubscribeRequest.with { $0.instanceID = instance.id })
        var terminal: VPSetupFlow?
        var output = ""
        for try await item in stream.items {
            let update = try VPProviderSetupUpdate(serializedBytes: item.payload)
            #expect(update.flow.interaction == .none && update.flow.promptID.isEmpty)
            output += String(decoding: update.output, as: UTF8.self)
            if [.succeeded, .failed, .cancelled].contains(update.flow.phase) { terminal = update.flow; break }
        }
        #expect(terminal?.phase == .succeeded)
        #expect(output.contains("Updating fake"))

        let after: VPProviderListResponse = try await client.call(.providerList)
        #expect(after.providers.first?.state == .ready)
        #expect(after.providers.first?.version == "2.0.0")
        #expect(after.providers.first?.availableVersion.isEmpty != false)
        client.close()
    }

    /// The same outdated CLI owned by nobody provable only ever offers the
    /// command to copy; starting the flow is refused (ONB-05).
    @Test func unownedInstallsStayManual() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-update-\(UUID().uuidString.prefix(8))").path
        let socket = "/tmp/veil-update-\(UUID().uuidString.prefix(8)).sock"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        // /tmp is outside the home directory: unknown ownership even when writable.
        let executable = "\(directory)/fake"
        FileManager.default.createFile(atPath: executable, contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
        let versionFile = "\(directory)/version"
        try "1.0.0".write(toFile: versionFile, atomically: true, encoding: .utf8)

        let entry = ManifestEntry(driver: "fake", executable: "fake", defaultDirectories: [], minimumVersion: "1.0.0", recommendedVersion: "2.0.0",
                                  knownBadVersions: [], installCommand: "true", installDomains: [], updateCommand: "fake update",
                                  updateDomains: [], loginCommand: nil, documentID: "agents.fake")
        var configuration = VeilHost.Configuration(dataDirectory: "\(directory)/data", socketPath: socket, worktreesRoot: "\(directory)/w",
                                                   scratchRoot: "\(directory)/s", drivers: [VersionedDriver(executable: executable, versionFile: versionFile)],
                                                   resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        configuration.manifest = [entry]
        let host = try await VeilHost.start(configuration)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()
        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")

        let instance = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        #expect(instance.state == .cannotAutoUpdate)
        #expect(instance.availableVersion == "2.0.0")
        let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with { $0.instanceID = instance.id })
        #expect(plan.plan.manual)
        #expect(plan.plan.commands == ["fake update"])
        await #expect(throws: VPRemoteError(code: VPErrorCode.setupManualOnly, args: ["driver": "fake"])) {
            let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with { $0.instanceID = instance.id; $0.action = .update })
        }
        client.close()
    }

    /// Below the manifest's minimum the probe's ready becomes versionTooLow
    /// with the manifest's floor, and a known-bad version warns while staying
    /// runnable (ONB-07).
    @Test func theManifestsFloorAndBadListOverruleTheProbe() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-update-\(UUID().uuidString.prefix(8))").path
        let socket = "/tmp/veil-update-\(UUID().uuidString.prefix(8)).sock"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let executable = "\(NSHomeDirectory())/.veil-test-\(UUID().uuidString.prefix(6))-fake"
        FileManager.default.createFile(atPath: executable, contents: Data())
        defer { try? FileManager.default.removeItem(atPath: executable) }
        let versionFile = "\(directory)/version"
        try "1.5.0".write(toFile: versionFile, atomically: true, encoding: .utf8)

        let entry = ManifestEntry(driver: "fake", executable: "fake", defaultDirectories: [], minimumVersion: "2.0.0", recommendedVersion: nil,
                                  knownBadVersions: ["2.5.0"], installCommand: "true", installDomains: [], updateCommand: "fake update",
                                  updateDomains: [], loginCommand: nil, documentID: "agents.fake")
        var configuration = VeilHost.Configuration(dataDirectory: "\(directory)/data", socketPath: socket, worktreesRoot: "\(directory)/w",
                                                   scratchRoot: "\(directory)/s", drivers: [VersionedDriver(executable: executable, versionFile: versionFile)],
                                                   resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        configuration.manifest = [entry]
        let host = try await VeilHost.start(configuration)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()
        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")

        let low = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        #expect(low.state == .versionTooLow)
        #expect(low.error.code == VPErrorCode.providerVersionTooLow)
        #expect(low.error.args["minimum"] == "2.0.0")

        // Bump into a runnable but known-bad version: still usable, with a warning.
        try "2.5.0".write(toFile: versionFile, atomically: true, encoding: .utf8)
        let _: VPProviderListResponse = try await client.call(.providerRefresh, VPProviderRefreshRequest())
        let bad = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        #expect(bad.state == .ready)
        #expect(bad.error.code == VPErrorCode.providerVersionKnownBad)
        client.close()
    }

    @Test(arguments: ["openai-codex", "openai"], ["match", "other", "empty", "error"])
    func additiveLoginKeepsRunnableStateAndWaitsForExitWithoutPollingKill(target: String, outcome: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-additive-\(UUID().uuidString.prefix(8))").path
        let socket = "/tmp/veil-additive-\(UUID().uuidString.prefix(8)).sock"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let script = "\(directory)/additive-login.sh"
        try """
        #!/bin/sh
        echo "Sign in at https://example.com/auth"
        IFS= read -r line
        touch "\(directory)/finished"
        echo "done:$line"
        """.write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)

        struct AdditiveDriver: ProviderDriver {
            let kind = "additive"
            let target: String
            let outcome: String
            let marker: String
            var descriptor: DriverDescriptor {
                DriverDescriptor(supportsPassiveLoginCheck: false, additiveLogin: true)
            }
            func probe(_ context: ProbeContext) async -> ProbeResult {
                var caps = Capabilities(permissionModes: [.fullAccess])
                caps.accountLoginTargets = [target: "OpenAI (ChatGPT Plus/Pro)"]
                caps.loginTargetKind = .modelProvider
                let finished = FileManager.default.fileExists(atPath: marker)
                var models = [ModelInfo(id: "existing", isDefault: true, providerID: "github-copilot")]
                if outcome == "empty" { models.append(ModelInfo(id: "cached", providerID: target)) }
                if finished {
                    models = outcome == "empty" ? [] : [ModelInfo(id: "fresh", isDefault: true,
                                                                   providerID: outcome == "match" ? target : "other")]
                }
                return ProbeResult(state: finished && outcome == "error" ? .error : .ready,
                                   version: "1.0.0", executablePath: "/usr/bin/true", capabilities: caps, models: models)
            }
            func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
                throw ProviderFailure(VPErrorCode.providerNotInstalled)
            }
        }

        let entry = ManifestEntry(driver: "additive", executable: "additive", defaultDirectories: [], minimumVersion: "1.0.0",
                                  recommendedVersion: nil, knownBadVersions: [], installCommand: "true", installDomains: [],
                                  updateCommand: "true", loginCommand: nil, documentID: "agents.additive",
                                  loginVariants: [target: script])
        var configuration = VeilHost.Configuration(dataDirectory: "\(directory)/data", socketPath: socket, worktreesRoot: "\(directory)/w",
                                                   scratchRoot: "\(directory)/s", drivers: [AdditiveDriver(target: target, outcome: outcome, marker: "\(directory)/finished")],
                                                   resolveLoginShell: false, appVersion: "test", probeOnStart: false)
        configuration.manifest = [entry]
        configuration.loginPollInterval = .milliseconds(40)
        let host = try await VeilHost.start(configuration)
        defer {
            Task {
                await host.shutdown()
                try? FileManager.default.removeItem(atPath: directory)
            }
        }
        try await host.probeProviders()
        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        defer { client.close() }

        let instance = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        #expect(instance.state == .ready)

        let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with {
            $0.instanceID = instance.id
            $0.loginTarget = target
        })
        #expect(plan.plan.action == .login)
        #expect(plan.plan.commands == [script])

        let stream = client.subscribe(.providerSetupSubscribe, VPProviderSetupSubscribeRequest.with { $0.instanceID = instance.id })
        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
            $0.instanceID = instance.id
            $0.action = .login
            $0.loginTarget = target
        })

        var sawBanner = false
        var terminal: VPSetupFlow?
        var sentInput = false
        for try await item in stream.items {
            let update = try VPProviderSetupUpdate(serializedBytes: item.payload)
            let text = String(decoding: update.output, as: UTF8.self)
            #expect(!text.contains("https://example.com/auth"))
            #expect(!text.contains("done:go"))
            if update.flow.stepAction == .login && !update.flow.promptID.isEmpty { sawBanner = true }
            if sawBanner && !sentInput {
                // Wait past multiple loginPollInterval ticks to verify pollLogin does not kill the step.
                try await Task.sleep(for: .milliseconds(200))
                let mid = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
                #expect(mid.state == .ready)
                sentInput = true
                let _: VPEmpty = try await client.call(.providerSetupInput, VPProviderSetupInputRequest.with {
                    $0.instanceID = instance.id
                    $0.promptID = update.flow.promptID
                    $0.data = Data("go\r".utf8)
                })
            }
            if [.succeeded, .failed, .cancelled].contains(update.flow.phase) {
                terminal = update.flow
                break
            }
        }
        let targetPresent = outcome == "match"
        #expect(terminal?.loginTarget == target)
        #expect(terminal?.verifiedLoginTarget == (targetPresent ? target : ""))
        #expect(terminal?.phase == (targetPresent ? .succeeded : .failed))
        if !targetPresent { #expect(terminal?.error.code == VPErrorCode.setupNotReady) }
        let after = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first)
        #expect(after.state == .ready)
        #expect(after.models.first == instance.models.first)
        if targetPresent {
            #expect(after.models.last?.providerID == target)
            #expect(after.models.last?.isDefault == false)
        } else {
            #expect(after.models == instance.models)
        }
    }
}
