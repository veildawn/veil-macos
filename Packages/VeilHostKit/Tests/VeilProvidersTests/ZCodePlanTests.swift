import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

struct ZCodePlanTests {
    @Test func editCountsAreDerivedOnlyForKnownReplacements() throws {
        func change(_ all: Bool) throws -> FileChangeRecord {
            let item = ZCodeMapping.toolItem(toolCallID: "edit", toolName: "Edit", input: [
                "file_path": "prices.py", "old_string": "same\nold", "new_string": "same\nnew\nextra",
                "replace_all": .bool(all)
            ], result: nil, error: nil, completed: true, durationMs: 10)
            return try #require(item?.fileChanges?.first)
        }
        let one = try change(false)
        #expect(one.additions == 2 && one.deletions == 1)
        #expect(one.preview == "-old\n+new\n+extra")
        let many = try change(true)
        #expect(many.additions == nil && many.deletions == nil)
    }

    private let model = "account:one/family/a"

    /// Public bundled data only. No login, session, or billable prompt.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ZCODE_CATALOG_LIVE"] == "1"))
    func installedPlanLevelsMatchTheVerifiedCLIRelease() throws {
        let installation = try #require(ZCodeDriver.locate(override: nil))
        let catalog = try #require(installation.standaloneCatalog)
        for family in ["bigmodel", "zai"] {
            for name in ["GLM-5.3", "GLM-5.3-Flash", "GLM-5.4"] {
                let row = try #require(catalog.models.first { $0.promptLoginTarget == family && $0.id.hasSuffix("/" + name) })
                #expect(row.efforts == ["low", "high", "max"])
                #expect(row.defaultEffort == "max")
            }
        }
    }

    private var manifest: JSONValue {
        let access: JSONValue = ["type": "zhipu-account", "mode": "individual-coding-plan", "accountType": "bigmodel"]
        let rules: [JSONValue] = [
            ["providerId": "account:one", "providerName": "BigModel Individual Coding Plan",
             "config": ["access": access, "builtinModelIds": ["family/a", "family/a", "disabled", ""]]],
            ["providerId": "account:two", "providerName": "Z.AI", "config": ["builtinModelIds": ["family/a"],
                "access": ["type": "zhipu-account", "mode": "individual-coding-plan", "accountType": "zai"]]],
            ["providerId": "team", "config": ["access": ["type": "zhipu-account", "mode": "team"], "builtinModelIds": ["team"]]],
            ["providerId": "hidden", "config": ["access": access, "visibility": "hidden", "builtinModelIds": ["hidden"]]],
            ["providerId": "internal", "config": ["access": access, "executionOnly": true, "builtinModelIds": ["internal"]]],
            ["providerId": "other", "config": ["access": ["type": "api-key"], "builtinModelIds": ["other"]]],
        ]
        return ["config": [
            "providerConfigRules": ["providerRules": .array(rules)],
            "modelConfigRules": ["builtinProviderModelRules": [
                ["providerId": "account:one", "modelId": "disabled", "config": ["enabled": false]],
            ]],
        ]]
    }

    @Test func loginManifestCannotSelectAModel() throws {
        let catalog = ZCodePlanCatalog(manifest)
        #expect(catalog.targets == ["bigmodel": "BigModel", "zai": "Z.AI"])
        #expect(catalog.models.map(\.id) == [model, "account:two/family/a"])
        let config = try #require(JSONValue.parse(ZCodePlanCatalog.loginConfiguration())["config"])
        #expect(config["defaultModelSelection"] == nil)
        #expect(config["modelConfigRules"]?["providerModelRules"]?.array == [])
    }

    @Test func accountPlansUseInteractiveModelCapabilities() throws {
        let value: JSONValue = ["ref": ["providerId": "account:one", "modelId": "family/a"],
                                "reasoning": ["levels": [["value": "high"]], "defaultLevel": "high"]]
        let entry = try #require(ZCodeMapping.model(value, currentID: model))
        #expect(entry.id == model && entry.isDefault)
        #expect(entry.supportsExternalMCP && entry.supportsInteractiveApproval)
        #expect(entry.sessionBinding == .shared && entry.promptLoginTarget == nil)
        #expect(entry.efforts == ["high"])
    }

    @Test func planEffortsFollowManifestLayers() throws {
        let providers: [JSONValue] = ["bigmodel", "zai"].map { family in
            ["providerId": .string("account:" + family),
             "config": ["builtinModelIds": ["GLM-5.4", "GLM-5.3", "GLM-5.3-Flash", "other"],
                        "api": ["type": "messages", "baseUrl": .string("https://" + family + ".example:443/api/")],
                        "access": ["type": "zhipu-account", "mode": "individual-coding-plan", "accountType": .string(family)]]]
        }
        func values(_ levels: JSONValue) -> JSONValue { ["optionSpecs": ["reasoningLevel": ["values": levels]]] }
        let rules: JSONValue = [
            "modelRules": [
                ["modelMatch": "glm-.*", "config": values(["low", "high", "max"])],
                ["modelMatch": "GLM-5\\.3", "config": values(["one", "two"])],
            ],
            "modelApiRules": [
                ["modelMatch": "glm-5\\.3", "apiTypeMatch": "messages", "config": values(["slow", "fast"])],
                ["modelMatch": "glm-.*", "apiTypeMatch": "other", "config": values(["wrong"])],
                ["modelMatch": "glm-.*", "apiTypeMatch": "messages", "config": ["optionSpecs": ["reasoningLevel": ["map": "opaque"]]]],
            ],
            "providerSiteRules": [
                ["modelMatch": "glm-5\\.3", "baseUrlMatch": "https://zai\\.example/api", "config": values(["on", "off"])],
            ],
            "builtinProviderModelRules": [
                ["providerId": "account:bigmodel", "modelId": "GLM-5.3", "config": values(["a", "b"])],
            ],
        ]
        let catalog = ZCodePlanCatalog(["config": ["providerConfigRules": ["providerRules": .array(providers)],
                                                   "modelConfigRules": rules]])
        #expect(catalog.models.count == 8)
        for row in catalog.models {
            let expected: [String]
            if row.id.hasSuffix("/other") { expected = [] }
            else if row.id.hasSuffix("/GLM-5.3") { expected = row.promptLoginTarget == "zai" ? ["on", "off"] : ["a", "b"] }
            else { expected = ["low", "high", "max"] }
            #expect(row.efforts == expected)
            #expect(row.defaultEffort == expected.last)
        }
    }
}
