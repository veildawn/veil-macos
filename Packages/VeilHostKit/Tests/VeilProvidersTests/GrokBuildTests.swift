import Foundation
import Testing
import VeilEngine
import VeilSystem
@testable import VeilProviders

struct GrokBuildTests {
    /// Exercise the real unified CLI against a local model list, with no user
    /// credentials or inference. VEIL_TEST_GROK=/path/to/grok swift test --filter GrokBuildTests
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_GROK"] != nil))
    func unifiedCLIAdvertisesAccountModelsOverACP() async throws {
        let executable = try #require(ProcessInfo.processInfo.environment["VEIL_TEST_GROK"])
        let server = try LoopbackHTTPServer { request in
            switch (request.method, request.path) {
            case ("GET", "/v1/api-key"):
                return .text(200, "{}", type: "application/json")
            case ("GET", "/v1/models"):
                return .text(200, #"""
                {"object":"list","data":[
                    {"id":"fixture-primary","object":"model","created":0,"owned_by":"local"},
                    {"id":"fixture-other","object":"model","created":0,"owned_by":"local"}
                ]}
                """#, type: "application/json")
            default:
                return .text(404, "")
            }
        }
        defer { server.stop() }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("home")
        let workspace = root.appendingPathComponent("workspace")
        try fm.createDirectory(at: home.appendingPathComponent(".grok"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        let id = InstanceID.make()
        let base = "http://127.0.0.1:\(server.port)/v1"
        var env = ["HOME": home.path, "PATH": "/usr/bin:/bin", "TMPDIR": root.path + "/",
                   "VEIL_AGENT_INSTANCE": id.rawValue, "GROK_HOME": home.path + "/.grok",
                   "GROK_AUTH_PATH": home.path + "/.grok/auth.json",
                   "GROK_XAI_API_BASE_URL": base, "GROK_MODELS_BASE_URL": base, "GROK_MODELS_LIST_URL": base + "/models"]
        let driver = ACPDriver(.grok)
        let signedOut = await driver.probe(.init(instanceID: id, environment: env, executablePath: executable))
        #expect(signedOut.state == .notLoggedIn)
        env["XAI_API_KEY"] = "local-fixture-only"
        let probe = await driver.probe(.init(instanceID: id, environment: env, executablePath: executable))
        try #require(probe.state == .ready)
        let result = await driver.harvestCatalog(.init(instanceID: id, environment: env, executablePath: executable,
                                                       workspacePath: workspace.path))
        #expect(result.error == nil)
        #expect(Set(result.models.map(\.id)) == ["fixture-primary", "fixture-other"])
        #expect(result.models.filter(\.isDefault).count == 1)
    }
}
