import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

struct DSHTests {
    @Test func passiveProbeRequiresConfiguredRoute() async throws {
        let driver = DSHDriver()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("dsh")
        try "#!/bin/sh\n[ \"$*\" = --version ] || exit 1\necho 0.3.0-rc.2\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        var context = ProbeContext(instanceID: .make(), environment: ["VEIL_AGENT_INSTANCE": "example"], executablePath: tool.path)
        let missing = await driver.probe(context)
        #expect(missing.state == .notLoggedIn)
        #expect(missing.capabilities.loginTargetKind == .modelProvider)
        #expect(missing.capabilities.modelProviders.first?.apiKeyEnvVar == "DEEPSEEK_API_KEY")
        context.environment["DEEPSEEK_API_KEY"] = "example"
        let ready = await driver.probe(context)
        #expect(ready.state == .ready)
        #expect(driver.descriptor.isolation?.homePathVariables["DSH_HOME"] == ".dsh")
    }

    @Test func customRoutesUseReferencesAndCleanUpAfterLaunch() async throws {
        let custom = try await PiCustomProvider.prepare(id: "veil-test", config: .init(
            baseURL: "https://gateway.example.com/v1", api: "openai-responses", manualModelIDs: ["test/model"]),
            key: "fixture-token", manualOnly: true)
        var env = ["VEIL_AGENT_INSTANCE": "example", custom.variable: "fixture-token"]
        try PiCustomProvider.inject([custom], into: &env)
        let routes = try DSHDriver.Routes(&env)
        let path = try await routes.launch { driver in
            let file = try #require(driver.profile.arguments.last)
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            #expect(!String(decoding: data, as: UTF8.self).contains("fixture-token"))
            let patch = try #require(try JSONValue.parse(data).array)
            let provider = patch.first?["config"]?["providers"]?["veil-test"]
            #expect(provider?["apiKeyEnv"]?.string == custom.variable)
            #expect(provider?["api"]?.string == "openai-responses")
            #expect(patch[1]["config"]?["model"]?.string == "test/model")
            return file
        }
        #expect(!FileManager.default.fileExists(atPath: path))
        env["DEEPSEEK_API_KEY"] = "example"
        try PiCustomProvider.inject([custom], into: &env)
        let combined = try DSHDriver.Routes(&env)
        #expect(try JSONValue.parse(combined.patch()).array?.count == 1)
    }

    @Test func duplicateModelNamesKeepTheirProviderAndOpaqueSelection() {
        let options: JSONValue = ["id": "model", "category": "model", "type": "select", "options": [
            ["group": "veil-one", "name": "First", "options": [["value": "a", "name": "shared"]]],
            ["group": "veil-two", "name": "Second", "options": [["value": "b", "name": "shared"]]],
        ]]
        let models = ACPMapping.catalog(models: nil, configOptions: ["model": options], profile: .dsh)
        #expect(models.map(\.id) == ["a", "b"])
        #expect(models.compactMap(\.providerID) == ["veil-one", "veil-two"])
    }
}
