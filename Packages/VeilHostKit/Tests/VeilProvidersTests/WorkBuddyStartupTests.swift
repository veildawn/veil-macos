import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct WorkBuddyStartupTests {
    /// Model discovery can finish before the CLI persists its startup refresh.
    /// This peer exits on EOF, so extending only the SIGTERM grace cannot pass.
    @Test(arguments: ["success", "transient", "unauthorized", "revoked", "signedOut", "concurrent"])
    func catalogWaitsForCredentialWrite(scenario: String) async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let config = home.appendingPathComponent(".codebuddy")
        let file = config.appendingPathComponent("auth/session.info")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let session: JSONValue = ["account": ["uid": "example"], "auth": ["domain": "www.codebuddy.cn",
            "accessToken": "example", "refreshToken": "fixture", "lastRefreshTime": 1]]
        try session.serialized().write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let cli = home.appendingPathComponent("codebuddy")
        try #"""
        #!/usr/bin/python3
        import json, os, sys, threading, time
        path = os.environ["CODEBUDDY_AUTH_FILE_PATH"]
        with open(path) as f: previous = json.load(f)["auth"]["lastRefreshTime"]
        with open("launches", "a") as f: print(previous, file=f)
        def refresh():
            time.sleep(0.7)
            with open(path) as f: session = json.load(f)
            session["auth"]["lastRefreshTime"] = int(time.time() * 1000)
            with open(path + ".tmp", "w") as f: json.dump(session, f)
            os.chmod(path + ".tmp", 0o600)
            os.replace(path + ".tmp", path)
        for line in sys.stdin:
            req = json.loads(line)
            if "id" not in req: continue
            reply = dict(jsonrpc="2.0", id=req["id"])
            if req["method"] == "initialize":
                reply["result"] = dict(protocolVersion=1)
            else:
                threading.Thread(target=refresh, daemon=True).start()
                if os.getenv("SCENARIO") == "transient":
                    reply["error"] = dict(code=-32000, message="Failed to refresh token (session site mismatch)")
                elif os.getenv("SCENARIO") == "unauthorized":
                    reply["error"] = dict(code=-32000, message="Request failed with status code 401")
                elif os.getenv("SCENARIO") == "revoked":
                    reply["error"] = dict(code=-32000, message="Request failed with status code 401",
                                          data=dict(details="Session has been revoked, please login again"))
                elif os.getenv("SCENARIO") == "signedOut":
                    reply["error"] = dict(code=-32000, message="Authentication required")
                else:
                    reply["result"] = dict(sessionId="w", models=dict(currentModelId="a", availableModels=[dict(modelId="a", name="A")]))
                    update = dict(sessionUpdate="available_commands_update", availableCommands=[dict(name="compact")])
                    print(json.dumps(dict(jsonrpc="2.0", method="session/update", params=dict(sessionId="w", update=update))))
            print(json.dumps(reply), flush=True)
        """#.write(to: cli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let id = InstanceID.make()
        let env = ["HOME": home.path, "VEIL_AGENT_INSTANCE": id.rawValue, "CODEBUDDY_CONFIG_DIR": config.path,
                   "CODEBUDDY_AUTH_FILE_PATH": file.path, "SCENARIO": scenario]
        let driver = ACPDriver(.workbuddy)
        let context = HarvestContext(instanceID: id, environment: env, executablePath: cli.path, workspacePath: home.path)
        async let first = driver.harvestCatalog(context)
        if scenario == "concurrent" {
            let chat = try await driver.openSession(.init(threadID: .make(), sessionID: .make(), instanceID: id,
                workspacePath: home.path, selection: .init(instance: id), runtimeMode: .supervised,
                environment: env, executablePath: cli.path))
            await chat.close()
        }
        let result = await first
        switch scenario {
        case "transient", "unauthorized":
            #expect(result.error?.code == "provider.probe_failed")
        case "signedOut", "revoked":
            #expect(result.error?.code == VPErrorCode.providerNotLoggedIn)
        case "concurrent":
            let launches = try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8)
            let stamps = launches.split(separator: "\n")
            #expect(stamps.count == 2)
            #expect(stamps.first == "1")
            #expect(stamps.last != "1")
            #expect(result.models.map(\.id) == ["a"])
        default:
            #expect(result.models.map(\.id) == ["a"])
        }
        let saved = try JSONValue.parse(Data(contentsOf: file))
        let timestamp = try #require(saved["auth"]?["lastRefreshTime"]?.int)
        #expect(timestamp > 1)
    }

    @Test func missingCommandsAloneDoNotTriggerWorkBuddyLaunch() {
        #expect(!ACPDriver(.workbuddy).descriptor.harvestsSlashCommands)
        #expect(ACPDriver(.kimi).descriptor.harvestsSlashCommands)
    }
}
