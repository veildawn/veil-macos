import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct WorkBuddyAccountUsageTests {
    private static func personal(_ rows: [JSONValue]) -> JSONValue {
        ["code": 0, "data": ["Response": ["Data": ["Accounts": .array(rows)]]]]
    }

    @Test func precisePersonalCreditsCombineAllBalancesButNeverDoubleCountThem() throws {
        let account = try UsageMapping.workBuddy(Self.personal([
            ["PackageCode": "TCACA_code_001_month", "CapacityType": 2,
             "CycleCapacitySize": 100, "CycleCapacityRemain": 90, "CycleCapacityRemainPrecise": "0",
             "CycleEndTime": "2026-12-31 23:59:59"],
            ["PackageCode": "TCACA_code_026_month", "CapacityType": 2,
             "CycleCapacitySizePrecise": "30.50", "CycleCapacityRemainPrecise": .double(20.25),
             "CycleEndTime": "2026-12-31 23:59:59"],
            ["PackageCode": "TCACA_code_028_gift", "CapacityType": 1,
             "CycleCapacitySize": 15, "CycleCapacityRemain": 12, "CycleEndTime": "2026-12-30T16:00:00Z"],
            ["CapacityType": 4, "CycleCapacitySizePrecise": .double(4.5), "CycleCapacityRemainPrecise": "2.25"],
            ["CycleCapacitySizePrecise": "0", "CycleCapacitySize": 1000, "CycleCapacityRemain": 1000]
        ]))
        #expect(account.kind == "workbuddy" && account.plan == "advanced")
        #expect(account.layout == .creditVault && account.credits?.amount == "34.5")
        #expect(account.credits?.hasCredits == true && account.usage.count == 1)
        let window = try #require(account.usage.first)
        #expect(window.limitAmount == "150" && window.usedAmount == "115.5")
        #expect(window.remainingAmount == "34.5" && window.usedPercent == 77)
        #expect(window.resetsAt == nil)
        #expect(window.details == [.init(label: "plan_credits", value: "20.25 / 130.5"),
                                   .init(label: "bonus_credits", value: "14.25 / 19.5")])
    }

    @Test func spentPlanStillAllowsBonusAndFreeModelsSkipPaidLimits() throws {
        let account = try UsageMapping.workBuddy(Self.personal([
            ["CapacityType": 2, "CycleCapacitySize": 50, "CycleCapacityRemain": -3, "CycleEndTime": "2027-01-01 00:00:00"],
            ["CapacityType": 1, "CycleCapacitySize": 50, "CycleCapacityRemain": 50, "CycleEndTime": "2026-12-31T16:00:00Z"]
        ]))
        #expect(account.usage.first?.resetsAt == UsageMapping.date("2026-12-31T16:00:00Z"))
        #expect(account.remaining(at: .distantPast) == 50)
        let record = InstanceRecord(id: .make(), driver: "workbuddy", authMode: .vendorCLI, state: .ready,
                                    capabilities: ACPProfile.workbuddy.capabilities, models: [])
        var model = ModelInfo(id: "example")
        #expect(record.canCheckQuota(for: model))
        #expect(account.quotaForModel(driver: record.driver, model: model).usage == account.usage)
        for free in [ModelInfo.FreeAccess.free, .limited] {
            model.freeAccess = free
            #expect(!record.canCheckQuota(for: model))
            #expect(account.quotaForModel(driver: record.driver, model: model).usage.isEmpty)
        }
    }

    @Test func smallPositiveCreditsAndInternationalMembership() throws {
        let rows: [JSONValue] = [
            ["PackageName": "Plan Bonus", "CapacityType": 1, "CycleCapacitySize": 5, "CycleCapacityRemain": 0],
            ["PackageName": "Free Plan Subscription", "CapacityType": 2, "CycleCapacitySize": 5,
             "CycleCapacityRemainPrecise": "0.001"]
        ]
        let account = try UsageMapping.workBuddy(Self.personal(rows), international: true)
        #expect(account.plan == "Free Plan")
        #expect(account.credits?.amount == "0.001" && account.credits?.hasCredits == true)
        #expect(try #require(account.usage.first).usedPercent < 100)
    }

    @Test func enterpriseCreditIsConsumptionAndZeroDiffersFromUnlimited() throws {
        let info = try UsageMapping.workBuddy(["data": ["data": ["limitNum": 200, "credit": "12.5",
                                                                 "cycleResetTime": "2026-12-31 23:59:59"]]])
        #expect(info.plan == "enterprise" && info.credits?.amount == "187.5")
        let window = try #require(info.usage.first)
        #expect(window.usedAmount == "12.5" && window.usedPercent == 6.25)
        #expect(window.resetsAt == UsageMapping.date("2026-12-31T15:59:59Z"))
        let zero = try UsageMapping.workBuddy(["data": ["response": ["data": ["limitNum": 0]]]])
        #expect(zero.credits?.amount == "0" && zero.credits?.hasCredits == false)
        #expect(zero.usage.first?.usedPercent == 100)
        let unlimited = try UsageMapping.workBuddy(["limitNum": -1, "credit": 10])
        #expect(unlimited.credits?.unlimited == true && unlimited.usage.isEmpty)
        let over = try UsageMapping.workBuddy(["data": ["limitNum": 50, "credit": 200]])
        #expect(over.credits?.amount == "0" && over.usage.first?.usedPercent == 100)
    }

    @Test func unusableResponsesDoNotInventAnExhaustedBalance() {
        for body in [Self.personal([]), Self.personal([["CycleCapacitySize": "12x"]]),
                     ["code": 403, "data": ["limitNum": 0]], ["data": .null]] {
            #expect(throws: UsageMapping.Failure.unavailable) { try UsageMapping.workBuddy(body) }
        }
    }

    private func fixture(domain: String = "www.codebuddy.cn", token: String = "test-token") throws -> (URL, ProbeContext) {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let config = home.appendingPathComponent(".codebuddy")
        let file = config.appendingPathComponent("auth/session.info")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let session: JSONValue = ["account": ["uid": 123, "nickname": "Example", "type": "personal"],
                                  "auth": ["domain": .string(domain), "accessToken": .string(token)]]
        try session.serialized().write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let id = InstanceID.make()
        return (home, ProbeContext(instanceID: id, environment: [
            "HOME": home.path, "VEIL_AGENT_INSTANCE": id.rawValue,
            "CODEBUDDY_CONFIG_DIR": config.path, "CODEBUDDY_AUTH_FILE_PATH": file.path
        ]))
    }

    @Test func usesOnlyCurrentInstanceForPersonalBilling() async throws {
        let (home, context) = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let info = try await WorkBuddyAccountUsage.fetch(context) { request in
            #expect(request.url?.absoluteString == "https://copilot.tencent.com/v2/billing/meter/get-user-resource")
            #expect(request.httpMethod == "POST" && request.httpBody == Data("{}".utf8))
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            #expect(request.value(forHTTPHeaderField: "X-Domain") == "www.codebuddy.cn")
            #expect(request.value(forHTTPHeaderField: "X-User-Id") == "123")
            #expect(request.value(forHTTPHeaderField: "X-Enterprise-Id") == nil)
            let body = Self.personal([["CapacityType": 2, "PackageCode": "TCACA_code_027_one",
                                       "CycleCapacitySize": 100, "CycleCapacityRemain": 75]])
            return (200, try body.serialized())
        }
        #expect(info?.accountName == "Example" && info?.plan == "flagship")
        #expect(info?.credits?.amount == "75")
        let promotional = try await WorkBuddyAccountUsage.fetch(context) { _ in
            (200, try Self.personal([["CapacityType": 1, "CycleCapacitySize": 15, "CycleCapacityRemain": 8]]).serialized())
        }
        #expect(promotional?.plan == "personal")
        #expect(promotional?.usage.first?.details == [.init(label: "bonus_credits", value: "8 / 15")])
        await #expect(throws: ProviderFailure(VPErrorCode.providerNotLoggedIn)) {
            try await WorkBuddyAccountUsage.fetch(context) { _ in (401, Data()) }
        }
    }

    @Test func internationalEnterpriseUsesTenantAndOfficialOrigin() async throws {
        let claims: JSONValue = ["iss": "https://www.workbuddy.ai/sso-example"]
        let token = "header.\(try claims.serialized().base64EncodedString()).signature"
        let (home, context) = try fixture(domain: "www.codebuddy.ai", token: token)
        defer { try? FileManager.default.removeItem(at: home) }
        let info = try await WorkBuddyAccountUsage.fetch(context) { request in
            #expect(request.url?.absoluteString == "https://www.workbuddy.ai/v2/billing/meter/get-enterprise-user-usage")
            #expect(request.value(forHTTPHeaderField: "X-Enterprise-Id") == "example")
            #expect(request.value(forHTTPHeaderField: "X-Tenant-Id") == "example")
            return (200, Data(#"{"data":{"limitNum":100,"credit":20}}"#.utf8))
        }
        #expect(info?.credits?.amount == "80")
    }

    @Test func refusesForeignSessionsAndSkipsCustomEndpointsOrAPIKeys() async throws {
        let (home, context) = try fixture(domain: "www.codebuddy.cn.invalid")
        defer { try? FileManager.default.removeItem(at: home) }
        let offline: UsageHTTPFetch = { _ in
            Issue.record("Unexpected billing request")
            return (500, Data())
        }
        await #expect(throws: UsageMapping.Failure.unavailable) {
            try await WorkBuddyAccountUsage.fetch(context, httpFetch: offline)
        }
        for key in ["CODEBUDDY_API_KEY", "CODEBUDDY_BASE_URL", "ACC_PRODUCT_CONFIG_PATH"] {
            var custom = context
            custom.environment[key] = "custom"
            #expect(try await WorkBuddyAccountUsage.fetch(custom, httpFetch: offline) == nil)
        }
        var other = context
        other.instanceID = .make()
        await #expect(throws: ProviderFailure(VPErrorCode.isolationFailed)) {
            try await WorkBuddyAccountUsage.fetch(other, httpFetch: offline)
        }
        let file = home.appendingPathComponent(".codebuddy/auth/session.info")
        let target = home.appendingPathComponent("elsewhere")
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        await #expect(throws: ProviderFailure(VPErrorCode.isolationFailed)) {
            try await WorkBuddyAccountUsage.fetch(context, httpFetch: offline)
        }
    }
}
