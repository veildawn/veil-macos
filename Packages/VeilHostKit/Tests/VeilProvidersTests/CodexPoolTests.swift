import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

/// ONB-06: servers are keyed by instance and the executable's stamp, so an
/// updated CLI serves new sessions from the new binary while sessions on the
/// old one finish undisturbed.
@Suite(.serialized) struct CodexPoolTests {
    /// A python executable speaking just enough newline-delimited JSON-RPC to
    /// survive initialize: every request gets an empty result.
    private func makeFakeCodex(at path: String) throws {
        let script = """
        #!/usr/bin/env python3
        import sys, json
        if len(sys.argv) > 1 and sys.argv[1] == "app-server":
            for line in sys.stdin:
                line = line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except Exception:
                    continue
                if "id" in msg and "method" in msg:
                    sys.stdout.write(json.dumps({"id": msg["id"], "result": {}}) + "\\n")
                    sys.stdout.flush()
        """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    private func request(_ executable: String, instance: String = "pin_x") -> SessionRequest {
        SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: InstanceID(instance),
                       workspacePath: "/tmp", selection: ModelSelection(instance: InstanceID(instance)), runtimeMode: .supervised,
                       environment: ["PATH": "/usr/bin:/bin"], executablePath: executable)
    }

    @Test func customLaunchUsesOnlyTheBoundCatalogAndKeepsSecretsOffArguments() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let ids = ["team/model", "other"]
        let config = CustomModelProvider(baseURL: "http://127.0.0.1:1234/v1", api: "openai-responses", manualModelIDs: ids)
        let provider = try await PiCustomProvider.prepare(id: "veil-test", config: config, key: "fixture-secret", manualOnly: true)
        var env = ["VEIL_AGENT_INSTANCE": "pin_test", "CODEX_HOME": home.path, provider.variable: "fixture-secret"]
        try PiCustomProvider.inject([provider], into: &env, driver: "codex")
        let launch = try CodexLaunch(env)
        #expect(launch.environment[PiCustomProvider.catalogVariable] == nil)
        #expect(launch.environment[provider.variable] == "fixture-secret")
        #expect(!launch.arguments.joined().contains("fixture-secret"))
        #expect(launch.arguments.joined().contains(provider.variable))
        #expect(launch.models.map(\.id) == ids)
        #expect(launch.models.filter(\.isDefault).map(\.id) == ["team/model"])
        let local = try await PiCustomProvider.prepare(id: "veil-local", config: config, key: "", manualOnly: true)
        try await local.verifyConnection(key: "") { request in
            #expect(request.url?.path == "/v1/responses")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (200, Data(#"{"object":"response","status":"completed","output":[]}"#.utf8))
        }
        await #expect(throws: DomainError.self) {
            try await local.verifyConnection(key: "") { _ in (200, Data(#"{"data":[]}"#.utf8)) }
        }
        try PiCustomProvider.inject([local], into: &env, driver: "codex")
        let keyless = try CodexLaunch(env)
        #expect(!keyless.arguments.joined().contains("env_key"))
        #expect(keyless.arguments.joined().contains("requires_openai_auth=false"))
        #expect(keyless.environment[local.variable] == nil)
        try Data("{}".utf8).write(to: home.appendingPathComponent("auth.json"))
        #expect(throws: ProviderFailure.self) { try CodexLaunch(env) }
    }

    @Test func anUpdateInPlaceSpawnsAFreshServerWhileTheOldOneLivesOn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pool-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let executable = "\(directory)/codex"
        try makeFakeCodex(at: executable)
        let pool = CodexServerPool()

        let first = try await pool.server(for: request(executable))
        // An untouched binary keeps serving the same connection.
        let same = try await pool.server(for: request(executable))
        #expect(same === first)

        var updated = request(executable)
        updated.environmentRevision = 1
        let reconfigured = try await pool.server(for: updated)
        #expect(reconfigured !== first)
        #expect(try await pool.server(for: updated) === reconfigured)
        #expect(!first.isClosed)

        // The update replaces the binary in place: the stamp changes and the
        // next session gets a server running the new one.
        try makeFakeCodex(at: executable)
        let fresh = try await pool.server(for: request(executable))
        #expect(fresh !== first)
        // The old server is left alone: its sessions finish on the old version.
        #expect(!first.isClosed)
    }

    @Test func distinctWorkspacesShareOnlyCompatibleLaunches() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pool-\(UUID())").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let executable = "\(directory)/codex"
        try makeFakeCodex(at: executable)
        let pool = CodexServerPool()
        var first = request(executable)
        first.workspacePath = "/example/one"
        first.environment["HOME"] = directory
        first.environment["VEIL_THREAD_ID"] = first.threadID.rawValue
        first.environment["VEIL_MODEL"] = "model-a"
        var second = first
        second.workspacePath = "/example/two"
        second.threadID = .make()
        second.sessionID = .make()
        second.environment["VEIL_THREAD_ID"] = second.threadID.rawValue
        second.environment["VEIL_MODEL"] = "model-b"
        let settings = AppServerLaunch(first)
        #expect(settings.directory == directory)
        #expect(settings.environment["VEIL_THREAD_ID"] == nil)
        #expect(settings.environment["VEIL_MODEL"] == nil)
        let left = first, right = second
        async let a = pool.server(for: left)
        async let b = pool.server(for: right)
        let (one, two) = try await (a, b)
        #expect(one === two)
        // The shared pool also serves agents that read skills only on startup.
        second.startupSkillIDs = ["demo"]
        let withSkill = try await pool.server(for: second)
        #expect(withSkill !== one)
        #expect(try await pool.server(for: second) === withSkill)
        #expect(!one.isClosed)
        second.startupSkillIDs = []
        second.traceDirectory = directory
        #expect(try await pool.server(for: second) !== one)
        second.traceDirectory = nil
        second.environment["HTTPS_PROXY"] = "https://proxy.example.com"
        #expect(try await pool.server(for: second) !== one)
        await pool.close(instance: first.instanceID)
    }

    @Test func instancesNeverShareServers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pool-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let executable = "\(directory)/codex"
        try makeFakeCodex(at: executable)
        let pool = CodexServerPool()
        let one = try await pool.server(for: request(executable, instance: "pin_one"))
        let other = try await pool.server(for: request(executable, instance: "pin_two"))
        #expect(one !== other)
        #expect(try await pool.server(for: request(executable, instance: "pin_one")) === one)
    }

    @Test func closeInstanceClosesOnlyMatchingInstanceServers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pool-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let executable = "\(directory)/codex"
        try makeFakeCodex(at: executable)
        let pool = CodexServerPool()
        let first = try await pool.server(for: request(executable, instance: "pin_one"))
        let second = try await pool.server(for: request(executable, instance: "pin_two"))
        #expect(!first.isClosed)
        #expect(!second.isClosed)

        await pool.close(instance: InstanceID("pin_one"))
        #expect(first.isClosed)
        #expect(!second.isClosed)

        let reopened = try await pool.server(for: request(executable, instance: "pin_one"))
        #expect(reopened !== first)
        #expect(!reopened.isClosed)
        #expect(try await pool.server(for: request(executable, instance: "pin_two")) === second)

        await pool.close(instance: InstanceID("pin_one"))
        await pool.close(instance: InstanceID("pin_two"))
    }
}
