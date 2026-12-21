import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

struct DSHTests {
    @Test func fullAccessUsesDSHsUnrestrictedPermissionPreset() {
        #expect(ACPProfile.dsh.capabilities.permissionModes == [.supervised, .fullAccess])
        #expect(ACPProfile.dsh.capabilities.modeSupport[.fullAccess]?.nativeID == nil)
        #expect(DSHDriver.permissionMode(.fullAccess) == "danger-full-access")
        #expect(DSHDriver.permissionMode(.supervised) == "workspace-write")
    }

    @Test func nativeToolRowsKeepSourceAndTrackEdits() throws {
        let lines = (1...14).map { "    value \($0)" }
        let body = lines.enumerated().map { "\($0.offset + 1): \($0.element)" }.joined(separator: "\n")
        let wrapped = "<path>/project/main.py</path>\n<type>file</type>\n<content>\n" + body
            + "\n\n(End of file - total 14 lines)\n</content>"
        let read: JSONValue = [
            "toolCallId": "r", "kind": "other", "title": "read", "status": "completed",
            "rawInput": ["file_path": "main.py"], "content": [["content": ["text": .string(wrapped)]]],
        ]
        let item = try #require(ACPMapping.item(read, workspace: "/project", driver: "dsh"))
        #expect(item.toolCall?.resultSummary == lines.joined(separator: "\n"))
        let malformed = wrapped.replacingOccurrences(of: "2: ", with: "8: ")
        #expect(DSHDriver.readSource(malformed) == malformed)
        for title in ["write", "edit"] {
            let call: JSONValue = [
                "toolCallId": "w", "kind": "other", "title": .string(title), "status": "in_progress",
                "rawInput": ["file_path": "/project/main.py"],
            ]
            let edit = try #require(ACPMapping.item(call, workspace: "/project", driver: "dsh"))
            #expect(edit.kind == .fileChange)
            #expect(edit.fileChanges?.first?.path == "main.py")
            #expect(ACPMapping.item(call, workspace: "/project", driver: "kimi")?.kind == .toolCall)
        }
    }

    @Test func patchKeepsEachFileAndCountsOnlyItsOwnLines() throws {
        let patch = """
        *** Begin Patch
        *** Update File: /project/first.txt
        @@
        -before
        +after
        +*** Add File: literal
        *** Add File: tests/second.txt
        +check
        *** Delete File: old.txt
        *** Update File: from.txt
        *** Move to: to.txt
        *** End Patch
        """
        let call: JSONValue = ["toolCallId": "p", "kind": "other", "title": "apply_patch", "status": "completed",
                               "rawInput": ["input": .string(patch)]]
        let item = try #require(ACPMapping.item(call, workspace: "/project", driver: "dsh"))
        #expect(item.kind == .fileChange)
        #expect(item.fileChanges == [
            FileChangeRecord(path: "first.txt", kind: .modify, additions: 2, deletions: 1)
                .previewing("@@\n-before\n+after\n+*** Add File: literal"),
            FileChangeRecord(path: "tests/second.txt", kind: .add, additions: 1).previewing("+check"),
            FileChangeRecord(path: "old.txt", kind: .delete),
            FileChangeRecord(path: "to.txt", kind: .move, movedFrom: "from.txt"),
        ])
        #expect(ACPMapping.item(call, workspace: "/project", driver: "grok")?.kind == .toolCall)
    }

    @Test func nativeBashReportsFailureEvenWhenTransportSucceeds() throws {
        let call: JSONValue = [
            "toolCallId": "b", "kind": "other", "title": "bash", "status": "completed",
            "rawInput": ["command": "run-tests", "description": "  Run tests  ", "workdir": "/project"],
            "content": [["content": ["text": "[stderr]\nNO TESTS RAN\n[exit code: 5]"]]],
        ]
        let item = try #require(ACPMapping.item(call, workspace: "/project", driver: "dsh"))
        #expect(item.kind == .command)
        #expect(item.status == .failed)
        #expect(item.command?.exitCode == 5)
        #expect(item.command?.cwd == "/project")
        #expect(item.command?.command == "run-tests")
        #expect(item.text == "Run tests")
        #expect(item.commandFullOutput?.contains("NO TESTS RAN") == true)
        #expect(DSHDriver.exitCode("[exit code: 1]\nmore output") == nil)
        let external: JSONValue = ["toolCallId": "e", "kind": "other", "title": "bash",
                                   "rawInput": ["command": "test", "ServerName": "external", "ToolName": "bash"]]
        #expect(ACPMapping.item(external, workspace: "/project", driver: "dsh")?.kind == .toolCall)
    }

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

    private func provider(_ routes: DSHDriver.Routes) -> JSONValue? {
        (try? JSONValue.parse(routes.patch()))?.array?.first?["config"]?["providers"]?["veil-test"]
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
        #expect(provider(combined)?["models"] == [["id": "test/model"]])
        #expect(!combined.profile.imageInput)
        let thinking = try custom.declaring([.init(id: "test/model", efforts: ["off", "high", "max"], effortValues: ["max": "xhigh"],
                                                   imageInput: true, contextWindow: 200_000, maxOutputTokens: 8_000)])
        try PiCustomProvider.inject([thinking], into: &env)
        let declared = try DSHDriver.Routes(&env)
        #expect(provider(declared)?["models"] == [["id": "test/model", "input": ["text", "image"],
                                                   "contextWindow": 200_000, "maxTokens": 8_000,
                                                   "reasoningEfforts": ["off": .null, "high": "high", "max": "xhigh"]]])
        #expect(declared.profile.imageInput && declared.profile.capabilities.imageInput)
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
