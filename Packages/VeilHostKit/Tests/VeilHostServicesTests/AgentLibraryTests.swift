import Foundation
import Testing
import os
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
@testable import VeilHostServices

private final class TestSecrets: MCPSecretStore, Sendable {
    let entries = OSAllocatedUnfairLock(initialState: [String: [String: String]]())
    func read(_ id: String) throws -> [String: String] {
        guard let entry = entries.withLock({ $0[id] }) else { throw DomainError(VPErrorCode.secretUnavailable) }
        return entry
    }
    func add(_ values: [String: String], id: String) throws { entries.withLock { $0[id] = values } }
    func remove(_ id: String) { entries.withLock { $0[id] = nil } }
}

private struct TestLibrary {
    let root: URL
    let store: EngineStore
    let library: AgentLibrary
    let secrets = TestSecrets()
    let environment: AgentEnvironment
    let a = InstanceRecord(id: .make(), driver: "codex", authMode: .vendorCLI, state: .ready,
                           capabilities: .init(), models: [], version: "0.175.0")
    let b = InstanceRecord(id: .make(), driver: "claude", authMode: .vendorCLI, state: .ready,
                           capabilities: .init(), models: [], version: "2.1.340")
    let drivers = DriverRegistry(DriverRegistry.builtInDrivers())
    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("library " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        environment = AgentEnvironment(data: root, base: {
            ["HOME": "/external", "PATH": "/bin:.:/usr/bin", "SSH_AUTH_SOCK": "/socket", "XDG_CONFIG_HOME": "/external",
             "OPENAI_API_KEY": "external", "CLAUDE_CODE_OAUTH_TOKEN": "external", "CODEX_HOME": "/external",
             "TRAE_HOME": "/external", "TRAECLI_HOME": "/external", "TRAE_TOKEN": "external",
             "CODEBUDDY_API_KEY": "external", "CODEBUDDY_AUTH_FILE_PATH": "/external", "CODEBUDDY_CONFIG_DIR": "/external",
             "CODEBUDDY_AUTH_TOKEN": "external", "CODEBUDDY_INTERNET_ENVIRONMENT": "external", "NODE_OPTIONS": "bad", "GROK_AUTH_PATH": "/external", "GIT_CONFIG_GLOBAL": "/git", "NPM_CONFIG_USERCONFIG": "/npm"]
        })
        library = try AgentLibrary(store: store, environment: environment, drivers: drivers, secrets: secrets, apiKeys: InMemorySecretVault())
    }
    func clean() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func change(_ op: VPOperation, _ request: VPLibraryRequest) async throws -> VPAgentLibrary {
        try await library.change(op, request: request, records: [a, b], command: UUID().uuidString)
    }
    func skillFolder(_ name: String = "demo") throws -> URL {
        let dir = root.appendingPathComponent("package")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "---\nname: \(name)\ndescription: >\n  Example skill\n---\nHello".write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        return dir
    }
}

struct AgentLibraryTests {
    @Test func minimaxRemovalClearsOnlyTheInstanceKeyAndCanRetry() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let record = InstanceRecord(id: .make(), driver: "minimax", authMode: .apiKey, state: .ready,
                                    capabilities: .init(), models: [], version: "0.9.3")
        let driver = try #require(t.drivers[record.driver])
        try await t.library.setAPIKey("sk-example", for: record.id)
        let env = try await t.library.variables(record)
        let file = URL(fileURLWithPath: try #require(env["MINIMAX_DATA_DIR"])).appendingPathComponent("config.yaml")
        let source = """
        defaultModel: minimax_api/example
        minimax_api:
          apiKey: sk-example
          modelContextLimits:
            example: 4096
        minimaxModelSource: minimax_api_key
        custom_provider:
          demo:
            apiKey: keep-this
        """
        try source.write(to: file, atomically: true, encoding: .utf8)
        let lock = file.appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        await #expect(throws: DomainError.self) { try await t.library.removeAPIKey(for: record, driver: driver) }
        #expect(await t.library.hasAPIKey(for: record.id))
        #expect(try String(contentsOf: file, encoding: .utf8) == source)
        try FileManager.default.removeItem(at: lock)
        try await t.library.removeAPIKey(for: record, driver: driver)
        #expect(await !t.library.hasAPIKey(for: record.id))
        let clean = try String(contentsOf: file, encoding: .utf8)
        #expect(!clean.contains("sk-example"))
        #expect(clean.contains("minimaxModelSource: token_plan"))
        #expect(clean.contains("example: 4096"))
        #expect(clean.contains("apiKey: keep-this"))
        #expect(!FileManager.default.fileExists(atPath: lock.path))
        try await t.library.removeAPIKey(for: record, driver: driver)
        #expect(try String(contentsOf: file, encoding: .utf8) == clean)
    }

    @Test func isolatedHomesWithoutGrantsForEveryAdapter() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        var roots = Set<String>()
        for (driver, profile) in AgentIsolation.profiles {
            var record = t.a
            record.id = .make(); record.driver = driver; record.version = profile.version
            let catalog = await t.library.list([record])
            let defaults = try #require(catalog.environments.first)
            #expect(defaults.gitConfig && defaults.sshAgent && defaults.npmConfig)
            let request = VPLibraryRequest.with {
                $0.revision = catalog.revision
                $0.environment.instanceID = record.id.rawValue
            }
            _ = try await t.library.change(.environmentPut, request: request, records: [record], command: UUID().uuidString)
            let env = try await t.library.launch(record).environment
            let root = try #require(env["HOME"])
            #expect(root.hasPrefix(t.root.path + "/agents/"))
            #expect(roots.insert(root).inserted)
            #expect(env["PATH"] == "/bin:/usr/bin")
            #expect(env.values.allSatisfy { !$0.contains("external") })
            #expect(env["SSH_AUTH_SOCK"] == nil && env["GIT_CONFIG_GLOBAL"] == nil && env["NPM_CONFIG_USERCONFIG"] == nil)
            #expect(env["NODE_OPTIONS"] == nil && env["OPENAI_API_KEY"] == nil)
            #expect(FileManager.default.fileExists(atPath: root + "/" + profile.skillDirectory))
            if driver == "trae" {
                #expect(env["TRAE_HOME"] == root + "/.trae")
                #expect(env["TRAECLI_HOME"] == root + "/.trae/cli")
                #expect(env["TRAE_TOKEN"] == nil && env["CODEX_HOME"] == nil)
                #expect(FileManager.default.fileExists(atPath: root + "/.trae/skills"))
            }
            if driver == "antigravity" { #expect(env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1") }
            if driver == "zcode" {
                let tmp = try #require(env["TMPDIR"])
                #expect((tmp + "znr-" + UUID().uuidString + ".sock").utf8.count < 104)
            }
            if driver == "grok" { #expect((env["GROK_LEADER_SOCKET"]?.utf8.count ?? 300) < 104) }
            if driver == "pi" {
                #expect(env["PI_CODING_AGENT_DIR"] == root + "/.pi/agent")
                #expect(env["PI_CODING_AGENT_SESSION_DIR"] == root + "/.pi/agent/sessions")
                #expect(env["PI_SKIP_VERSION_CHECK"] == "1")
                #expect(FileManager.default.fileExists(atPath: root + "/.pi/agent/sessions"))
            }
            if driver == "opencode" {
                #expect(env["OPENCODE_CONFIG_CONTENT"] == "{}")
                #expect(FileManager.default.fileExists(atPath: root + "/.agents/skills"))
            }
            if driver == "devin" {
                let instanceRoot = URL(fileURLWithPath: root).deletingLastPathComponent().path
                #expect(FileManager.default.fileExists(atPath: root + "/.agents/skills"))
                #expect(FileManager.default.fileExists(atPath: root + "/.devin"))
                #expect(env["XDG_CONFIG_HOME"]?.hasPrefix(instanceRoot + "/") == true)
                #expect(env["XDG_DATA_HOME"]?.hasPrefix(instanceRoot + "/") == true)
            }
            // Newer CLI versions stay forward-compatible; older or unparseable versions are rejected.
            record.version = "9999.99.99"
            let newerEnv = try await t.library.launch(record).environment
            #expect(newerEnv["HOME"] == root)

            record.version = "0.0.1"
            await #expect(throws: DomainError.self) { try await t.library.launch(record) }
            record.version = nil
            await #expect(throws: DomainError.self) { try await t.library.launch(record) }
            record.version = "not-a-version"
            await #expect(throws: DomainError.self) { try await t.library.launch(record) }
        }
        #expect(roots.count == DriverRegistry.builtInDrivers().count)
    }

    @Test func workBuddyInstancesKeepCredentialsSkillsAndMCPSeparate() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let version = try #require(AgentIsolation.profiles["workbuddy"]?.version)
        var a = t.a, b = t.b
        a.driver = "workbuddy"
        b.driver = "workbuddy"
        a.version = version
        b.version = version
        let records = [a, b]
        let dir = try t.skillFolder()
        let saved = try await t.library.change(.skillPut, request: .with { $0.importPath = dir.path },
                                               records: records, command: UUID().uuidString)
        let skill = try #require(saved.skills.first)
        let projected = ".codebuddy/skills/demo/SKILL.md"
        _ = try await t.library.launch(b)
        #expect(FileManager.default.fileExists(atPath: t.environment.home(b.id).appendingPathComponent(projected).path))
        let scoped = try await t.library.change(.skillPut, request: .with {
            $0.revision = saved.revision
            $0.id = skill.id
            $0.skill = skill
            $0.skill.excludedInstances = [b.id.rawValue]
        }, records: records, command: UUID().uuidString)
        _ = try await t.library.change(.mcpPut, request: .with {
            $0.revision = scoped.revision
            $0.server = .with {
                $0.name = "test"
                $0.enabled = true
                $0.url = "https://example.test/mcp"
                $0.excludedInstances = [a.id.rawValue]
            }
        }, records: records, command: UUID().uuidString)
        a.authMode = .apiKey
        try await t.library.setAPIKey("fixture-one", for: a.id)
        let first = try await t.library.launch(a)
        let second = try await t.library.launch(b)
        for (record, launch) in [(a, first), (b, second)] {
            let home = t.environment.home(record.id).path
            #expect(launch.environment["HOME"] == home)
            #expect(launch.environment["CODEBUDDY_CONFIG_DIR"] == home + "/.codebuddy")
            #expect(launch.environment["CODEBUDDY_AUTH_FILE_PATH"] == home + "/.codebuddy/auth/session.info")
            #expect(launch.environment["CODEBUDDY_AUTH_TOKEN"] == nil)
            #expect(FileManager.default.fileExists(atPath: home + "/" + projected) == (record.id == a.id))
        }
        #expect(first.environment["HOME"] != second.environment["HOME"])
        #expect(first.environment["CODEBUDDY_API_KEY"] == "fixture-one")
        #expect(first.environment["CODEBUDDY_INTERNET_ENVIRONMENT"] == "internal")
        #expect(second.environment["CODEBUDDY_API_KEY"] == nil)
        #expect(second.environment["CODEBUDDY_INTERNET_ENVIRONMENT"] == nil)
        #expect(first.configuration.startupSkillIDs == [skill.id])
        #expect(second.configuration.startupSkillIDs.isEmpty)
        #expect(first.servers.isEmpty && second.servers.count == 1)
        try await t.library.removeAPIKey(for: a.id)
        let after = try await t.library.launch(a).environment
        #expect(after["CODEBUDDY_API_KEY"] == nil && after["CODEBUDDY_INTERNET_ENVIRONMENT"] == nil)
    }

    @Test func linkedHomesNeverCreateExternalFiles() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let external = t.root.appendingPathComponent("unrelated")
        let link = t.root.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        await #expect(throws: DomainError.self) { try await t.library.launch(t.a) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: external.path).isEmpty)
    }

    @Test func replacingExecutableAfterProbeBlocksSensitiveLaunch() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        var record = t.a
        let cli = t.root.appendingPathComponent("test-cli")
        record.executablePath = cli.path
        func install(_ version: String) throws {
            try "#!/bin/sh\necho codex-cli \(version)\n".write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        }
        try install("0.175.0")
        try await t.library.verifyInstallation(record)
        try install("0.176.0")
        try await t.library.verifyInstallation(record)
        try install("0.174.0")
        await #expect(throws: DomainError.self) { try await t.library.verifyInstallation(record) }
        try "#!/bin/sh\necho unknown\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        await #expect(throws: DomainError.self) { try await t.library.verifyInstallation(record) }
        let revision = try await t.library.invalidate(record.id)
        #expect(revision > 0)
        #expect(await t.library.revision(t.b.id) == 0)
    }

    @Test func secretsCannotBeSavedInOrdinaryArguments() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        for value in ["--token=private", "--api-key", "Authorization: Bearer local-test"] {
            let request = VPLibraryRequest.with {
                $0.server.name = "example"; $0.server.command = "test"; $0.server.arguments = [value]
            }
            await #expect(throws: DomainError.self) { try await t.change(.mcpPut, request) }
        }
    }

    @Test func proxyIsOptInPerInstanceAndRefreshesOnlyAffectedSessions() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        var other = t.a
        other.id = .make()
        let records = [t.a, other]
        let address = "http://127.0.0.1:7890"
        let configured = try await t.library.change(.agentProxyPut, request: .with { $0.proxyURL = " \(address)/ " },
                                                    records: records, command: "configure")
        #expect(configured.proxyURL == address)
        #expect(configured.environments.allSatisfy { !$0.useProxy })
        #expect(try await t.library.launch(t.a).environment["HTTP_PROXY"] == nil)
        let row = try #require(configured.environments.first { $0.instanceID == t.a.id.rawValue })
        let enabled = try await t.library.change(.environmentPut, request: .with {
            $0.revision = configured.revision
            $0.environment = row
            $0.environment.useProxy = true
        }, records: records, command: "enable")
        let reloaded = try AgentLibrary(store: t.store, environment: t.environment, drivers: t.drivers, secrets: t.secrets)
        let launch = try await reloaded.launch(t.a)
        #expect(launch.configuration.environmentRevision == enabled.revision)
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] {
            #expect(launch.environment[key] == address)
        }
        #expect(launch.environment["NO_PROXY"] == "127.0.0.1,localhost,::1")
        #expect(launch.environment["no_proxy"] == launch.environment["NO_PROXY"])
        #expect(launch.environment["GIT_CONFIG_GLOBAL"] == "/git")
        #expect(try await reloaded.launch(other).environment["HTTP_PROXY"] == nil)
        let changed = try await reloaded.change(.agentProxyPut, request: .with {
            $0.revision = enabled.revision
            $0.proxyURL = "socks5://[::1]:1080"
        }, records: records, command: "replace")
        let next = try await reloaded.launch(t.a)
        #expect(next.configuration.environmentRevision == changed.revision)
        #expect(next.environment["ALL_PROXY"] == changed.proxyURL)
        #expect(next.environment["NODE_USE_ENV_PROXY"] == nil)
        #expect(await reloaded.revision(other.id) == 0)
        let cleared = try await reloaded.change(.agentProxyPut, request: .with {
            $0.revision = changed.revision
            $0.proxyURL = ""
        }, records: records, command: "clear")
        #expect(cleared.proxyURL.isEmpty && cleared.environments.allSatisfy { !$0.useProxy })
        #expect(try await reloaded.launch(t.a).environment["HTTPS_PROXY"] == nil)
        #expect(await reloaded.revision(t.a.id) == cleared.revision)
        #expect(await reloaded.revision(other.id) == 0)
    }

    @Test func proxyRejectsMissingAddressCredentialsAndInvalidOrigins() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let enable = VPLibraryRequest.with {
            $0.environment.instanceID = t.a.id.rawValue
            $0.environment.useProxy = true
        }
        await #expect(throws: DomainError.self) { try await t.change(.environmentPut, enable) }
        for value in ["http://user:password@example.com:8080", "http://example.com:80/path", "http://:80",
                      "http://example.com:0", "http://example.com:65536", "https://example.com", "ftp://example.com:80",
                      "http://example.com:80?key=value", "http://example.com:80#fragment", "http://bad host:80"] {
            await #expect(throws: DomainError.self) { try await t.change(.agentProxyPut, .with { $0.proxyURL = value }) }
        }
        #expect(await t.library.catalog.revision == 0)
    }

    @Test func grantsDefaultOnAndOptOutSurvivesReload() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let request = VPLibraryRequest.with { $0.environment.instanceID = t.a.id.rawValue }
        let saved = try await t.change(.environmentPut, request)
        #expect(saved.revision == 1)
        await #expect(throws: DomainError.self) { try await t.change(.environmentPut, request) }
        let reloaded = try AgentLibrary(store: t.store, environment: t.environment, drivers: t.drivers, secrets: t.secrets)
        let a = try await reloaded.variables(t.a)
        #expect(a["GIT_CONFIG_GLOBAL"] == nil && a["SSH_AUTH_SOCK"] == nil && a["NPM_CONFIG_USERCONFIG"] == nil)
        let b = try await reloaded.variables(t.b)
        #expect(b["GIT_CONFIG_GLOBAL"] == "/git" && b["SSH_AUTH_SOCK"] == "/socket" && b["NPM_CONFIG_USERCONFIG"] == "/npm")
        #expect(await reloaded.revision(t.a.id) == 1)
        #expect(await reloaded.revision(t.b.id) == 0)
    }

    @Test(arguments: AgentIsolation.profiles.keys.sorted())
    func grantsReachEachAdapterAndRevokeOnNextLaunch(driver: String) async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let host = t.root.appendingPathComponent("login")
        let config = host.appendingPathComponent(".config")
        try FileManager.default.createDirectory(at: config.appendingPathComponent("gh"), withIntermediateDirectories: true)
        // Use Git itself to invoke a local helper. No network or real account data.
        let gitConfig = #"""
        [credential "https://example.invalid"]
            helper = "!f() { test -f \"$GH_CONFIG_DIR/fixture\" && test -f \"$HOME/.gitconfig\" && echo username=fixture && echo password=fixture; }; f"
        """#
        try gitConfig.write(to: host.appendingPathComponent(".gitconfig"), atomically: true, encoding: .utf8)
        try "".write(to: config.appendingPathComponent("gh/fixture"), atomically: true, encoding: .utf8)
        let gh = host.appendingPathComponent("gh")
        try "#!/bin/sh\ntest -f \"$HOME/.gitconfig\" && test -f \"$GH_CONFIG_DIR/fixture\"".write(
            to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gh.path)
        let environment = AgentEnvironment(data: t.root) {
            ["HOME": host.path, "PATH": host.path + ":/usr/bin:/bin", "GH_TOKEN": "external", "GITHUB_TOKEN": "external",
             "SSH_AUTH_SOCK": "/socket", "NPM_CONFIG_USERCONFIG": "/npm"]
        }
        let library = try AgentLibrary(store: t.store, environment: environment, drivers: t.drivers, secrets: t.secrets)
        let record = InstanceRecord(id: .make(), driver: driver, authMode: .vendorCLI, state: .ready,
                                    capabilities: .init(), models: [], version: AgentIsolation.profiles[driver]?.version)
        defer { environment.remove(record.id) }
        for enabled in [true, false] {
            let request = VPLibraryRequest.with {
                $0.revision = enabled ? 0 : 1
                $0.environment.instanceID = record.id.rawValue
                $0.environment.gitConfig = enabled
                $0.environment.sshAgent = enabled
                $0.environment.npmConfig = enabled
            }
            _ = try await library.change(.environmentPut, request: request, records: [record, t.b], command: UUID().uuidString)
            let launch = try await library.launch(record)
            #expect(launch.revision == request.revision + 1)
            let shell = try await library.shellVariables(for: record)
            let setup = try await library.variables(record)
            for env in [launch.environment, shell, setup] {
                #expect(env["HOME"] == environment.home(record.id).path)
                #expect(env["XDG_CONFIG_HOME"] != config.path)
                #expect(env["GH_TOKEN"] == nil && env["GITHUB_TOKEN"] == nil)
                #expect(env["SSH_AUTH_SOCK"] == (enabled ? "/socket" : nil))
                #expect(env["NPM_CONFIG_USERCONFIG"] == (enabled ? "/npm" : nil))
                #expect(env["GH_CONFIG_DIR"] == (enabled ? config.path + "/gh" : nil))
                #expect(env["GIT_CONFIG_GLOBAL"] == (enabled ? host.path + "/.gitconfig" : nil))
            }
            let other = try await library.variables(t.b)
            #expect(other["GH_CONFIG_DIR"] == config.path + "/gh" && other["GIT_CONFIG_GLOBAL"] == host.path + "/.gitconfig")
            #expect(other["SSH_AUTH_SOCK"] == "/socket" && other["NPM_CONFIG_USERCONFIG"] == "/npm")
            if enabled {
                let check = try await CommandRunner.run("/usr/bin/env", ["gh"], environment: launch.environment)
                #expect(check.succeeded)
                let verify = #"""
                test "$HOME" != "$VEIL_GIT_HOME" &&
                test "$(command -v git)" = "$VEIL_GIT_BIN/git" &&
                test "$(command -v gh)" = "$VEIL_GIT_BIN/gh" && gh
                """#
                for executable in ["/bin/zsh", "/bin/bash"] {
                    let login = try await CommandRunner.run(executable, ["-lc", verify], environment: launch.environment)
                    #expect(login.succeeded)
                }
                var env = launch.environment
                env["GIT_TERMINAL_PROMPT"] = "0"
                env["GIT_CONFIG_NOSYSTEM"] = "1"
                let output = try await CommandRunner.run("/usr/bin/env", ["git", "credential", "fill"], environment: env,
                    standardInput: Data("protocol=https\nhost=example.invalid\n\n".utf8))
                #expect(output.succeeded)
                #expect(output.stdout.contains("username=fixture"))
            } else {
                #expect(launch.environment["VEIL_GIT_HOME"] == nil)
                #expect(launch.environment["PATH"]?.contains("git-bin") == false)
                #expect(launch.environment["BASH_ENV"] == nil)
                #expect(launch.environment["ZDOTDIR"] == launch.environment["HOME"])
            }
        }
    }

    @Test func sshAndNpmGrantsAreIndependent() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let configured = await AgentEnvironment.sshSocket("/custom/socket") { "/launchd/socket" }
        #expect(configured == "/custom/socket")
        #expect(await AgentEnvironment.sshSocket(nil) { "/launchd/socket" } == "/launchd/socket")
        #expect(await AgentEnvironment.sshSocket("") { "relative" } == nil)
        let environment = AgentEnvironment(data: t.root) {
            ["HOME": "/host", "SSH_AUTH_SOCK": "/custom/socket", "npm_config_userconfig": "~/custom npmrc",
             "npm_config_globalconfig": "/global/npmrc", "GH_CONFIG_DIR": "/host/gh", "NODE_OPTIONS": "external"]
        }
        for ssh in [true, false] {
            for npm in [true, false] {
                let env = try environment.make(t.a, grants: .with { $0.sshAgent = ssh; $0.npmConfig = npm })
                #expect(env["SSH_AUTH_SOCK"] == (ssh ? "/custom/socket" : nil))
                #expect(env["NPM_CONFIG_USERCONFIG"] == (npm ? "/host/custom npmrc" : nil))
                #expect(env["NPM_CONFIG_GLOBALCONFIG"] == (npm ? "/global/npmrc" : nil))
                #expect(env["GH_CONFIG_DIR"] == nil && env["VEIL_GIT_HOME"] == nil)
                #expect(env["HOME"] == environment.home(t.a.id).path && env["NODE_OPTIONS"] == nil)
            }
        }
    }

    @Test func skillCopiesAreDetachedAndScoped() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let dir = try t.skillFolder()
        try "script".write(to: dir.appendingPathComponent("run"), atomically: false, encoding: .utf8)
        let saved = try await t.change(.skillPut, .with { $0.importPath = dir.path })
        let skill = try #require(saved.skills.first)
        #expect(skill.summary == "Example skill")
        try FileManager.default.removeItem(at: dir)
        #expect(try await t.library.preview(skill.id).markdown.contains("Hello"))
        _ = try await t.library.launch(t.a)
        _ = try await t.library.launch(t.b)
        let a = t.environment.home(t.a.id).appendingPathComponent(".agents/skills/demo/run")
        let b = t.environment.home(t.b.id).appendingPathComponent(".claude/skills/demo/run")
        #expect(try String(contentsOf: a, encoding: .utf8) == "script")
        #expect(try String(contentsOf: b, encoding: .utf8) == "script")
        try await t.change(.skillPut, .with {
            $0.revision = 1; $0.id = skill.id; $0.skill = skill; $0.skill.excludedInstances = [t.a.id.rawValue]
        })
        _ = try await t.library.launch(t.a)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(FileManager.default.fileExists(atPath: b.path))
        #expect(await t.library.revision(t.b.id) == 1)
        try await t.change(.skillDelete, .with { $0.revision = 2; $0.id = skill.id })
        _ = try await t.library.launch(t.b)
        #expect(!FileManager.default.fileExists(atPath: b.path))
    }

    @Test func rejectsSymlinksAndEmptyPackages() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let dir = try t.skillFolder()
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("ref"), withDestinationURL: t.root)
        await #expect(throws: DomainError.self) { try await t.change(.skillPut, .with { $0.importPath = dir.path }) }
        #expect(await t.library.list([t.a]).skills.isEmpty)
    }

    @Test func secretLifecycleAndDestinationBinding() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let token = "dummy-mcp-test-secret"
        var request = VPLibraryRequest.with {
            $0.server = .with { $0.name = "demo"; $0.enabled = true; $0.url = "https://example.test/mcp"; $0.secretKeys = ["Authorization"] }
            $0.secrets = ["Authorization": token]
        }
        let saved = try await t.change(.mcpPut, request)
        let server = try #require(saved.servers.first)
        let state = try #require(try t.store.setting(AgentLibrary.key, as: AgentLibrary.State.self))
        #expect(state.catalog.range(of: Data(token.utf8)) == nil)
        #expect(try saved.serializedData().range(of: Data(token.utf8)) == nil)
        #expect(try await t.library.launch(t.a).servers.first?.transport == .http(url: server.url, headers: ["Authorization": token]))
        request.id = server.id; request.revision = 1; request.secrets = [:]; request.server = server
        request.server.url = "https://attacker.test/mcp"
        await #expect(throws: DomainError.self) { try await t.change(.mcpPut, request) }
        request.server = server; request.server.excludedInstances = [t.b.id.rawValue]
        try await t.change(.mcpPut, request)
        #expect(try await t.library.launch(t.b).servers.isEmpty)
        #expect(try await t.library.launch(t.a).servers.count == 1)
        try await t.change(.mcpDelete, .with { $0.id = server.id; $0.revision = 2 })
        #expect(t.secrets.entries.withLock { $0.isEmpty })
        await #expect(throws: DomainError.self) {
            try await t.change(.mcpPut, .with { $0.revision = 3; $0.server.name = "Veil"; $0.server.command = "node" })
        }
    }

    @Test func unsupportedTransportsDoNotRecycleUnrelatedSessions() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        var kiro = t.b
        kiro.driver = "kiro"; kiro.version = "3.10.0"
        let request = VPLibraryRequest.with {
            $0.server.name = "local"; $0.server.enabled = true; $0.server.url = "http://127.0.0.1:4521/mcp"
        }
        let saved = try await t.library.change(.mcpPut, request: request, records: [t.a, kiro], command: "save-once")
        let retry = try await t.library.change(.mcpPut, request: request, records: [t.a, kiro], command: "save-once")
        #expect(saved == retry)
        #expect(await t.library.revision(t.a.id) == 1)
        #expect(await t.library.revision(kiro.id) == 0)
        #expect(try await t.library.launch(kiro).servers.isEmpty)
    }

    @Test func stdioDiscoversWithoutCallingTools() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let script = #"""
        while IFS= read -r line; do
          case "$line" in
          *notifications/initialized*) ;;
          *initialize*) echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}' ;;
          *tools/list*) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"hello"}]}}' ;;
          *) exit 3 ;;
          esac
        done
        """#
        let result = try await t.change(.mcpPut, .with {
            $0.server.name = "demo"; $0.server.command = "/bin/sh"; $0.server.arguments = ["-c", script]
        })
        let test = try await t.library.test(result.servers[0].id, observer: NullCatalogObserver())
        #expect(test.tools == ["hello"])
    }

    @Test func streamableHTTPHandlesSessionsAndPages() async throws {
        let server = try LoopbackHTTPServer { req in
            guard req.headers["x-test"] == "fixture" else { return .init(status: 403) }
            if req.method == "DELETE" { return .init(status: 204) }
            guard let json = try? JSONValue.parse(req.body) else { return .init(status: 400) }
            let result: JSONValue
            switch json["method"]?.string {
            case "initialize": result = ["protocolVersion": "2025-06-18"]
            case "notifications/initialized": return .init(status: 202)
            case "tools/list" where req.headers["mcp-session-id"] == "abc":
                result = json["params"]?["cursor"]?.string == "next" ? ["tools": [["name": "two"]]] :
                    ["tools": [["name": "one"]], "nextCursor": "next"]
            default: return .init(status: 404)
            }
            let msg: JSONValue = ["jsonrpc": "2.0", "id": json["id"] ?? .null, "result": result]
            return .init(status: 200, headers: ["Content-Type": "application/json", "Mcp-Session-Id": "abc"],
                         body: (try? msg.serialized()) ?? Data())
        }
        defer { server.stop() }
        let mcp = SessionMCPServer(name: "test", transport: .http(url: "http://127.0.0.1:\(server.port)", headers: ["X-Test": "fixture"]))
        #expect(try await MCPConnectionTest.tools(mcp, environment: [:], observer: NullCatalogObserver()) == ["one", "two"])
    }

    @Test func mattPocockCollection() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let source = MattPocock.source
        let existing = try t.skillFolder("code-review")
        let original = try await t.change(.skillPut, .with { $0.importPath = existing.path })
        try await t.library.installBundledSkills(source: source, records: [t.a])
        let initial = await t.library.list([t.a])
        let matt = initial.skills.filter { $0.source == source }
        #expect(matt.count == 26)
        #expect(matt.allSatisfy { !$0.enabled && $0.builtinVersion == MattPocock.bundledVersion })
        #expect(initial.skills.filter { $0.name == "code-review" } == original.skills)
        var tdd = try #require(matt.first { $0.name == "tdd" })
        #expect(try await t.library.preview(tdd.id).markdown.contains("Test-Driven Development"))
        tdd.enabled = true
        tdd.projectOverrides = ["example": false]
        tdd.excludedInstances = [t.b.id.rawValue]
        let enabled = try await t.change(.skillPut, .with {
            $0.revision = initial.revision; $0.id = tdd.id; $0.skill = tdd
        })
        let request = VPLibraryRequest.with {
            $0.id = tdd.id; $0.revision = enabled.revision; $0.refreshFromSource = true
        }
        let broken = try await MattPocock.bundled()
        defer { broken.discard() }
        let last = try #require(broken.folders.last)
        try FileManager.default.removeItem(at: last.appendingPathComponent("SKILL.md"))
        await #expect(throws: DomainError.self) {
            try await t.library.change(.skillPut, request: request, records: [t.a, t.b],
                                       command: UUID().uuidString, package: broken)
        }
        #expect(await t.library.list([t.a]).skills == enabled.skills)
        let package = try await MattPocock.bundled()
        defer { package.discard() }
        let updated = try await t.library.change(.skillPut, request: request, records: [t.a, t.b],
                                                 command: UUID().uuidString, package: package)
        let updatedTDD = try #require(updated.skills.first { $0.name == "tdd" })
        #expect(updatedTDD.id != tdd.id && updatedTDD.enabled)
        #expect(updatedTDD.projectOverrides == tdd.projectOverrides)
        #expect(updatedTDD.excludedInstances == tdd.excludedInstances)
        #expect(updated.skills.filter { $0.source == source && $0.enabled }.count == 1)
        #expect(updated.skills.filter { $0.name == "code-review" } == original.skills)
        let reopened = try AgentLibrary(store: t.store, environment: t.environment)
        try await reopened.installBundledSkills(source: source, records: [t.a])
        #expect(await reopened.list([t.a]).skills == updated.skills)
    }

    @Test func creatorIsAvailableOfflineAndRespectsUserSettings() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        await t.library.prepareBundledSkills(records: [t.a, t.b])
        let initial = await t.library.list([t.a, t.b])
        let creator = try #require(initial.skills.first { $0.name == "veil-skill-creator" })
        #expect(creator.enabled && creator.builtinVersion == VeilSkillCreator.bundledVersion)
        #expect(initial.skills.filter(\.enabled) == [creator])
        let preview = try await t.library.preview(creator.id)
        #expect(SkillPackages.parseFrontmatter(preview.markdown)?.name == creator.name)
        #expect(try await t.library.checkSkillUpdate(id: creator.id).latestVersion == creator.builtinVersion)
        _ = try await t.library.launch(t.a)
        let projected = t.environment.home(t.a.id).appendingPathComponent(".agents/skills/veil-skill-creator/SKILL.md")
        #expect(try String(contentsOf: projected, encoding: .utf8) == preview.markdown)
        let disabled = try await t.change(.skillPut, .with {
            $0.revision = initial.revision; $0.id = creator.id; $0.skill.enabled = false
        })
        let reopened = try AgentLibrary(store: t.store, environment: t.environment, drivers: t.drivers)
        try await reopened.installBundledSkills(source: VeilSkillCreator.source, records: [t.a])
        #expect(await reopened.list([t.a]).skills == disabled.skills)
        _ = try await reopened.launch(t.a)
        #expect(!FileManager.default.fileExists(atPath: projected.path))
    }

    @Test func creatorPreservesSameNameUserImport() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let folder = try t.skillFolder("veil-skill-creator")
        let manual = try await t.change(.skillPut, .with { $0.importPath = folder.path })
        try await t.library.installBundledSkills(source: VeilSkillCreator.source, records: [t.a])
        #expect(await t.library.list([t.a]).skills == manual.skills)
    }

    @Test func isolatedSkillsAreCandidatesUntilImported() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let home = t.environment.home(t.a.id)
        let fm = FileManager.default
        func write(_ relative: String, _ name: String) throws {
            let folder = home.appendingPathComponent(relative)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try "---\nname: \(name)\ndescription: Example\n---\nBody".write(
                to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        }
        try write(".codex/skills/apple-hig-layout", "apple-hig-layout")
        try write(".codex/skills/.system", "system")
        try write(".agents/skills/external", "external")
        try write(".veil/skills/draft", "draft")
        try write(".veil/skills/invalid", "invalid name")
        try fm.createSymbolicLink(at: home.appendingPathComponent(".veil/skills/link"),
                                  withDestinationURL: home.appendingPathComponent(".agents/skills/external"))
        let initial = await t.library.list([t.a, t.b])
        let candidates = try #require(initial.environments.first { $0.instanceID == t.a.id.rawValue }).importableSkills
        #expect(candidates.map(\.name) == ["draft", "apple-hig-layout"])
        #expect(initial.environments.first { $0.instanceID == t.b.id.rawValue }?.importableSkills.isEmpty == true)
        #expect(initial.skills.isEmpty && initial.revision == 0)
        let folder = home.appendingPathComponent(try #require(candidates.last).relativePath)
        let imported = try await t.change(.skillPut, .with { $0.importPath = folder.path })
        #expect(imported.skills.map(\.name) == ["apple-hig-layout"])
        #expect(imported.environments.flatMap(\.importableSkills).map(\.name) == ["draft"])
        _ = try await t.library.launch(t.a)
        #expect(fm.fileExists(atPath: home.appendingPathComponent(".agents/skills/apple-hig-layout/SKILL.md").path))
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("SKILL.md").path))
    }

    @Test func impeccableLifecycle() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        try await t.library.installBundledSkills(source: Impeccable.source, records: [t.a])
        let initial = await t.library.list([t.a])
        var item = try #require(initial.skills.first)
        #expect(item.builtinVersion == Impeccable.bundledVersion && !item.enabled)
        #expect(item.sourcePath.isEmpty && item.projectOverrides.isEmpty)
        #expect(try await t.library.preview(item.id).markdown.contains("name: impeccable"))
        await #expect(throws: DomainError.self) {
            try await t.change(.skillDelete, .with { $0.id = item.id })
        }
        let dir = try t.skillFolder()
        await #expect(throws: DomainError.self) {
            try await t.change(.skillPut, .with { $0.id = item.id; $0.importPath = dir.path })
        }
        item.enabled = true
        item.excludedInstances = [t.b.id.rawValue]
        item.projectOverrides = ["example": false]
        let enabled = try await t.change(.skillPut, .with { $0.id = item.id; $0.skill = item })
        let package = try await Impeccable.bundled()
        defer { package.discard() }
        let updated = try await t.library.change(.skillPut, request: .with {
            $0.id = item.id; $0.revision = enabled.revision; $0.refreshFromSource = true
        }, records: [t.a, t.b], command: UUID().uuidString, package: package)
        let replacement = try #require(updated.skills.first)
        #expect(replacement.id != item.id && replacement.enabled)
        #expect(replacement.excludedInstances == item.excludedInstances)
        #expect(replacement.projectOverrides == item.projectOverrides)
        let reopened = try AgentLibrary(store: t.store, environment: t.environment)
        try await reopened.installBundledSkills(source: Impeccable.source, records: [t.a])
        #expect(await reopened.list([t.a]).skills == [replacement])
    }

    @Test func failedImpeccableUpdateKeepsDisabledCopy() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        try await t.library.installBundledSkills(source: Impeccable.source, records: [t.a])
        let initial = await t.library.list([t.a])
        let item = try #require(initial.skills.first)
        let request = VPLibraryRequest.with {
            $0.revision = initial.revision; $0.id = item.id; $0.refreshFromSource = true
        }
        let broken = try await Impeccable.bundled()
        defer { broken.discard() }
        try FileManager.default.removeItem(at: broken.folders[0].appendingPathComponent("SKILL.md"))
        await #expect(throws: DomainError.self) {
            try await t.library.change(.skillPut, request: request, records: [t.a],
                                       command: UUID().uuidString, package: broken)
        }
        #expect(await t.library.list([t.a]).skills == [item])
        #expect(try await t.library.preview(item.id).markdown.contains("name: impeccable"))
        let valid = try await Impeccable.bundled()
        defer { valid.discard() }
        let updated = try await t.library.change(.skillPut, request: request, records: [t.a],
                                                 command: UUID().uuidString, package: valid)
        #expect(updated.skills.first?.enabled == false)
    }

    @Test func existingImpeccableImportWins() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let dir = try t.skillFolder("Impeccable")
        let imported = try await t.change(.skillPut, .with { $0.importPath = dir.path })
        try await t.library.installBundledSkills(source: Impeccable.source, records: [t.a])
        #expect(await t.library.list([t.a]).skills == imported.skills)
    }

    @Test func impeccableReleaseFilter() throws {
        let releases = """
        [{"tag_name":"cli-v10.0.0","draft":false,"prerelease":false},
         {"tag_name":"skill-v5.0.0","draft":false,"prerelease":true},
         {"tag_name":"skill-v6.0.0","draft":true,"prerelease":false},
         {"tag_name":"skill-v4.9.0","draft":false,"prerelease":false},
         {"tag_name":"skill-v4.11.0","draft":false,"prerelease":false}]
        """
        #expect(try Impeccable.latestVersion(Data(releases.utf8)) == "4.11.0")
    }

    @Test func anthropicDocumentsLifecycle() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        try await t.library.installBundledSkills(source: AnthropicDocuments.source, records: [t.a])
        let initial = await t.library.list([t.a])
        let docs = initial.skills.filter { $0.source == AnthropicDocuments.source }
        #expect(Set(docs.map(\.name)) == ["docx", "pdf", "pptx", "xlsx"])
        #expect(docs.allSatisfy { !$0.enabled && $0.builtinVersion == AnthropicDocuments.bundledVersion })
        var pdf = try #require(docs.first { $0.name == "pdf" })
        #expect(try await t.library.preview(pdf.id).markdown.contains("name: pdf"))
        pdf.enabled = true
        pdf.projectOverrides = ["example": false]
        let enabled = try await t.change(.skillPut, .with {
            $0.revision = initial.revision; $0.id = pdf.id; $0.skill = pdf
        })
        let package = try await AnthropicDocuments.bundled()
        defer { package.discard() }
        let updated = try await t.library.change(.skillPut, request: .with {
            $0.id = pdf.id; $0.revision = enabled.revision; $0.refreshFromSource = true
        }, records: [t.a], command: UUID().uuidString, package: package)
        let updatedPDF = try #require(updated.skills.first { $0.name == "pdf" })
        #expect(updatedPDF.id != pdf.id && updatedPDF.enabled && updatedPDF.projectOverrides == pdf.projectOverrides)
        #expect(updated.skills.filter { $0.source == AnthropicDocuments.source && $0.enabled }.count == 1)
    }

    @Test func unslopLifecycle() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        try await t.library.installBundledSkills(source: Unslop.source, records: [t.a])
        let initial = await t.library.list([t.a])
        let item = try #require(initial.skills.first)
        #expect(item.name == "unslop" && item.builtinVersion == Unslop.bundledVersion && !item.enabled)
        #expect(try await t.library.preview(item.id).markdown.contains("name: unslop"))
        let t2 = try TestLibrary()
        defer { t2.clean() }
        let dir = try t2.skillFolder("unslop")
        let imported = try await t2.change(.skillPut, .with { $0.importPath = dir.path })
        try await t2.library.installBundledSkills(source: Unslop.source, records: [t2.a])
        #expect(await t2.library.list([t2.a]).skills == imported.skills)
    }

    @Test func managementOverVP() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let host = try await VeilHost.start(.init(dataDirectory: t.root.appendingPathComponent("host").path, socketPath: nil,
                                                 worktreesRoot: t.root.path, scratchRoot: t.root.path, drivers: [ReplayDriver()],
                                                 resolveLoginShell: false, appVersion: "test", probeOnStart: false))
        let (a, b) = InMemoryTransport.pair()
        host.serve(a)
        let client = VPClient(transport: b)
        _ = try await client.handshake(kind: .macApp, appVersion: "test")
        let empty: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
        #expect(empty.skills.contains { $0.name == "impeccable" })
        #expect(empty.skills.contains { $0.name == "unslop" && $0.source == Unslop.source })
        #expect(empty.skills.filter { $0.source == MattPocock.source }.count == 27)
        #expect(empty.skills.filter { $0.source == AnthropicDocuments.source }.count == 4)
        #expect(empty.skills.filter(\.enabled).map(\.name) == [VeilSkillCreator.name])
        #expect(empty.servers.isEmpty)
        let dir = try t.skillFolder()
        let saved: VPAgentLibrary = try await client.call(.skillPut, VPLibraryRequest.with { $0.importPath = dir.path })
        let imported = try #require(saved.skills.first { $0.name == "demo" })
        await #expect(throws: VPRemoteError.self) {
            let _: VPSkillUpdateInfo = try await client.call(.skillUpdateCheck, VPLibraryRequest.with { $0.id = imported.id })
        }
        let unchanged: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
        #expect(unchanged.revision == saved.revision && unchanged.skills == saved.skills)
        let proxy: VPAgentLibrary = try await client.call(.agentProxyPut, VPLibraryRequest.with {
            $0.revision = saved.revision
            $0.proxyURL = "https://proxy.example.com:8080"
        })
        #expect(proxy.proxyURL == "https://proxy.example.com:8080")
        client.close()
        await host.shutdown()
    }

    @Test func standaloneSkillImportAndReactivation() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let dir = try t.skillFolder()
        let file = dir.appendingPathComponent("SKILL.md")
        try "\u{feff}---\r\nname: 示例\r\ndescription: Test\r\nmetadata:\r\n  version: \"2.3\"\r\n---\r\nUse me".write(to: file, atomically: true, encoding: .utf8)
        try "unrelated".write(to: dir.appendingPathComponent("other"), atomically: true, encoding: .utf8)
        var catalog = try await t.change(.skillPut, .with { $0.importPath = file.path })
        var skill = try #require(catalog.skills.first)
        #expect(skill.declaredVersion == "2.3")
        #expect(skill.name == "示例")
        let dst = t.environment.home(t.a.id).appendingPathComponent(".agents/skills/示例/SKILL.md")
        for active in [true, false, true] {
            skill.enabled = active
            catalog = try await t.change(.skillPut, .with {
                $0.revision = catalog.revision; $0.id = skill.id; $0.skill = skill
            })
            _ = try await t.library.launch(t.a)
            #expect(FileManager.default.fileExists(atPath: dst.path) == active)
            #expect(!FileManager.default.fileExists(atPath: dst.deletingLastPathComponent().appendingPathComponent("other").path))
        }
        try FileManager.default.removeItem(at: dst)
        _ = try await t.library.launch(t.a)
        #expect(try String(contentsOf: dst, encoding: .utf8).hasPrefix("---\n"))
    }

    @Test func gitHubSkillAddresses() throws {
        let base = "https://github.com/example/skills"
        #expect(try GitHubSkillSource(base + ".git").address == base)
        let source = try GitHubSkillSource(base + "/blob/main/skills/my%20example/SKILL.md?plain=1")
        #expect(source.ref == "main")
        #expect(source.folder == "skills/my example")
        #expect(try GitHubSkillSource(source.address).folder == source.folder)
        #expect(try GitHubSkillSource(base + "/releases/tag/v2.0").address == base)
        for bad in ["http://github.com/example/skills", "https://github.com.example.test/a/b",
                    "https://name@github.com/example/skills", base + "/tree/main/%2e%2e/foo",
                    base + "/blob/main/another.md", base + "/tree/main/.git"] {
            #expect(throws: DomainError.self) { try GitHubSkillSource(bad) }
        }
    }

    @Test func gitHubInstallIsDetachedAndCannotBeRetargetedByToggle() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let source = try GitHubSkillSource("https://github.com/example/skills")
        let revision = String(repeating: "a", count: 40)
        let package = GitHubSkillSource.Package(source: source, snapshot: .init(revision: revision, version: "v1.2.3"),
                                               folder: "skills/demo", directory: try t.skillFolder())
        let initial = try await t.library.change(.skillPut, request: .with {
            $0.githubURL = source.address; $0.githubFolder = package.folder; $0.expectedVersion = revision
        }, records: [t.a], command: UUID().uuidString, github: package)
        package.discard()
        let skill = try #require(initial.skills.first)
        #expect(skill.enabled && skill.sourcePath.isEmpty && skill.builtinVersion.isEmpty)
        #expect(skill.declaredVersion == "v1.2.3" && skill.githubRevision == revision)
        #expect(try await t.library.preview(skill.id).markdown.contains("Hello"))
        let changed = try await t.change(.skillPut, .with {
            $0.revision = initial.revision; $0.id = skill.id; $0.skill = skill; $0.skill.enabled = false
            $0.skill.githubURL = "https://github.com/example/other"
        })
        let saved = try #require(changed.skills.first)
        #expect(!saved.enabled && saved.githubURL == source.address && saved.githubFolder == package.folder)
        try await t.change(.skillDelete, .with { $0.revision = changed.revision; $0.id = saved.id })
        #expect(await t.library.list([t.a]).skills.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_GITHUB_SKILLS"] == "1"))
    func gitHubCommitPinnedBuiltinUpdates() async throws {
        let version = try await AnthropicDocuments.latestVersion()
        #expect(version.wholeMatch(of: /[0-9a-f]{40}/) != nil)
        let docs = try await AnthropicDocuments.download(version: version)
        defer { docs.discard() }
        #expect(docs.version == version)
        #expect(Set(docs.folders.map(\.lastPathComponent)) == ["docx", "pdf", "pptx", "xlsx"])
        for folder in docs.folders {
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("SKILL.md").path))
        }
        let unslopVersion = try await Unslop.latestVersion()
        #expect(unslopVersion.wholeMatch(of: /[0-9a-f]{40}/) != nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_GITHUB_SKILLS"] == "1"))
    func gitHubPonytailReleaseUpgrade() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let repo = "https://github.com/DietrichGebert/ponytail"
        let old = repo + "/releases/tag/v5.3.3"
        let first = try await GitHubSkillSource(old).discover()
        #expect(first.githubFolders.first == "skills/ponytail")
        #expect(!first.githubFolders.contains(where: { $0.hasPrefix(".openclaw/") }))
        func install(_ request: VPLibraryRequest) async throws -> VPAgentLibrary {
            try await t.library.refreshSkill(request, records: [t.a, t.b], knownProjects: [], command: UUID().uuidString)
        }
        var catalog = try await install(.with {
            $0.githubURL = old; $0.githubFolder = "skills/ponytail"; $0.expectedVersion = first.latestVersion
        })
        var skill = try #require(catalog.skills.first)
        #expect(skill.declaredVersion == "v5.3.3" && skill.githubURL == repo)
        #expect(skill.name == "ponytail" && skill.enabled)
        let file = t.environment.home(t.a.id).appendingPathComponent(".agents/skills/ponytail/SKILL.md")
        _ = try await t.library.launch(t.a)
        #expect(FileManager.default.fileExists(atPath: file.path))
        skill.enabled = false
        skill.excludedInstances = [t.b.id.rawValue]
        catalog = try await t.change(.skillPut, .with {
            $0.revision = catalog.revision; $0.id = skill.id; $0.skill = skill
        })
        _ = try await t.library.launch(t.a)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let current = try await GitHubSkillSource(repo).discover()
        let update = try await t.library.checkSkillUpdate(id: skill.id)
        #expect(update.latestVersion == current.latestVersion && update.latestVersion != skill.githubRevision)
        print("Ponytail", skill.declaredVersion, "->", update.declaredVersion, current.githubFolders)
        var request = VPLibraryRequest.with {
            $0.revision = catalog.revision; $0.id = skill.id; $0.refreshFromSource = true; $0.expectedVersion = first.latestVersion
        }
        await #expect(throws: DomainError.self) { try await install(request) }
        #expect(try await t.library.preview(skill.id).markdown.contains("ponytail"))
        request.expectedVersion = update.latestVersion
        catalog = try await install(request)
        let refreshed = try #require(catalog.skills.first)
        #expect(refreshed.declaredVersion == current.declaredVersion && refreshed.githubRevision == update.latestVersion)
        #expect(!refreshed.enabled && refreshed.excludedInstances == skill.excludedInstances)
        #expect(try await t.library.checkSkillUpdate(id: refreshed.id).latestVersion == refreshed.githubRevision)
        _ = try await t.change(.skillPut, .with {
            $0.revision = catalog.revision; $0.id = refreshed.id; $0.skill = refreshed; $0.skill.enabled = true
        })
        _ = try await t.library.launch(t.a)
        let preview = try await t.library.preview(refreshed.id)
        #expect(try String(contentsOf: file, encoding: .utf8) == preview.markdown)
        _ = try await t.library.launch(t.b)
        #expect(!FileManager.default.fileExists(atPath: t.environment.home(t.b.id).appendingPathComponent(".claude/skills/ponytail").path))
    }
}
