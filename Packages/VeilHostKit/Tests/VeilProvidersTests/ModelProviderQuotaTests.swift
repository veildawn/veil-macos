import Foundation
import os
import Testing
import VeilProtocol
@testable import VeilProviders

@Suite struct ModelProviderQuotaTests {
    private final class MockHTTP: @unchecked Sendable {
        private let handler: OSAllocatedUnfairLock<@Sendable (URLRequest) -> (Int, Data)>

        init(_ handler: @escaping @Sendable (URLRequest) -> (Int, Data)) { self.handler = .init(initialState: handler) }

        func call(_ request: URLRequest) async throws -> (Int, Data) {
            let fn = handler.withLock { $0 }; return fn(request)
        }
    }

    private func json(_ string: String) -> Data { Data(string.utf8) }

    @Test func matchesPlanAPIAndDualProducts() {
        // Plan-only / coding subscription built-ins
        #expect(ModelProviderQuotaKind(builtInProviderID: "kimi-coding") == .kimiCodingPlanCN)
        #expect(ModelProviderQuotaKind(builtInProviderID: "minimax") == .minimaxPlanGlobal)
        #expect(ModelProviderQuotaKind(builtInProviderID: "minimax-cn") == .minimaxPlanCN)
        // API pay-as-you-go built-ins
        #expect(ModelProviderQuotaKind(builtInProviderID: "deepseek") == .deepseekAPI)
        #expect(ModelProviderQuotaKind(builtInProviderID: "moonshotai") == .moonshotAPIGlobal)
        #expect(ModelProviderQuotaKind(builtInProviderID: "moonshotai-cn") == .moonshotAPICN)
        // Dual vendors
        #expect(ModelProviderQuotaKind(builtInProviderID: "zai") == .zhipuGlobal)
        #expect(ModelProviderQuotaKind(builtInProviderID: "zai-coding-cn") == .zhipuCN)
        // Custom base URLs resolve product type
        #expect(ModelProviderQuotaKind(baseURL: "https://api.kimi.com/coding/v1") == .kimiCodingPlanCN)
        #expect(ModelProviderQuotaKind(baseURL: "https://api.moonshot.cn/v1") == .moonshotAPICN)
        #expect(ModelProviderQuotaKind(baseURL: "https://open.bigmodel.cn/api/paas/v4") == .zhipuCN)
        #expect(ModelProviderQuotaKind(baseURL: "https://open.bigmodel.cn/api/coding/paas/v4") == .zhipuCN)
        #expect(ModelProviderQuotaKind(baseURL: "https://api.z.ai/api/coding/paas/v4") == .zhipuGlobal)
        #expect(ModelProviderQuotaKind(baseURL: "https://api.xiaomimimo.com/v1") == .mimoAPI)
        #expect(ModelProviderQuotaKind(baseURL: "https://token-plan-cn.xiaomimimo.com/v1") == .mimoTokenPlan)
        #expect(ModelProviderQuotaKind(baseURL: "https://api.moonshot.cn.evil.com/v1") == nil)
    }

    @Test func deepSeekBalanceAndWalletFiltering() async throws {
        let mock = MockHTTP { req in
            #expect(req.url?.absoluteString == "https://api.deepseek.com/user/balance")
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
            return (200, Data("{\"balance_infos\":[{\"currency\":\"USD\",\"total_balance\":\"0.00\"},{\"currency\":\"CNY\",\"total_balance\":\"88.50\"}]}".utf8))
        }
        let account = try #require(try await ModelProviderQuota.fetch(kind: .deepseekAPI, apiKey: "sk-test", httpFetch: mock.call))
        #expect(account.workspaceName == "CNY")
        #expect(account.credits?.amount == "88.50")
        #expect(account.usage.isEmpty)

        var authCode: String?
        let bad = MockHTTP { _ in (401, Data()) }
        do {
            _ = try await ModelProviderQuota.fetch(kind: .deepseekAPI, apiKey: "bad", httpFetch: bad.call)
        } catch let failure as ProviderFailure {
            authCode = failure.error.code
        }
        #expect(authCode == VPErrorCode.providerNotLoggedIn)
    }

    @Test func zhipuDualFallsBackToAPIBalanceWithoutBearerPrefix() async throws {
        let seenAuth = LockedStrings()
        let mock = MockHTTP { req in
            seenAuth.append(req.value(forHTTPHeaderField: "Authorization") ?? "")
            if req.url?.path == "/api/monitor/usage/quota/limit" {
                return (200, self.json(#"{"code":500,"msg":"当前用户不存在coding plan","success":false}"#))
            }
            if req.url?.path == "/api/biz/account/query-customer-account-report" {
                return (200, self.json(#"{"code":200,"success":true,"data":{"availableBalance":42.8}}"#))
            }
            return (404, Data())
        }
        let account = try #require(try await ModelProviderQuota.fetch(kind: .zhipuCN, apiKey: "glm-key", httpFetch: mock.call))
        #expect(seenAuth.all == ["glm-key", "glm-key"]) // no Bearer prefix on either call
        #expect(account.usage.isEmpty)
        #expect(account.credits?.amount == "42.80")
        #expect(account.workspaceName == "CNY")
    }

    @Test func zhipuPlanWithWalletBalanceCombinesWindowsAndCredits() async throws {
        let planBody = #"{"code":200,"success":true,"data":{"level":"PRO","limits":[{"type":"TOKENS_LIMIT","percentage":35,"number":5,"unit":3,"nextResetTime":1780000000000}]}}"#
        let mock = MockHTTP { req in
            if req.url?.path == "/api/monitor/usage/quota/limit" {
                return (200, self.json(planBody))
            }
            return (200, self.json(#"{"success":true,"data":{"availableBalance":"19.50"}}"#))
        }
        let account = try #require(try await ModelProviderQuota.fetch(kind: .zhipuGlobal, apiKey: "k", httpFetch: mock.call))
        #expect(account.kind == "provider_plan")
        #expect(account.plan == "pro")
        #expect(account.usage.count == 1)
        #expect(account.usage.first?.windowMinutes == 300)
        #expect(account.credits?.amount == "19.50")
        #expect(account.workspaceName == "USD")
    }

    @Test func kimiCodingPlanWindowsAndBoosterWallet() async throws {
        let body = #"{"usages":{"limit_5h":{"used_ratio":0.25,"reset_time":"2027-01-01T00:00:00Z"},"limit_7d":{"used_ratio":0.6}},"boosterWallet":{"balance":{"type":"BOOSTER","amount":2000,"amountLeft":500000000}}}"#
        let mock = MockHTTP { req in
            #expect(req.url?.absoluteString == "https://api.kimi.com/coding/v1/usages")
            return (200, self.json(body))
        }
        let account = try #require(try await ModelProviderQuota.fetch(kind: .kimiCodingPlanCN, apiKey: "k", httpFetch: mock.call))
        #expect(account.usage.map(\.windowMinutes) == [300, 10080])
        #expect(abs((account.usage.first?.usedPercent ?? 0) - 25) < 0.01)
        #expect(account.credits?.amount == "5")
    }

    @Test func readsMembershipNamesWithoutGuessingFromWindowSizes() async throws {
        let examples: [(ModelProviderQuotaKind, String, String)] = [
            (.minimaxPlanCN, #"{"current_subscribe_title":" Max Plus ","model_remains":[{"model_name":"general","current_interval_remaining_percent":100}]}"#, "Max Plus"),
            (.minimaxPlanGlobal, #"{"data":{"plan_name":"Pro","model_remains":[{"model_name":"general","current_interval_remaining_percent":100}]}}"#, "Pro"),
            (.minimaxPlanCN, #"{"plan_name":" ","model_remains":[{"model_name":"general","tier":"Ultra","current_interval_remaining_percent":100}]}"#, "Ultra"),
            (.kimiCodingPlanCN, #"{"user":{"membership":{"level":"LEVEL_INTERMEDIATE"}},"usage":{"limit":100,"remaining":10}}"#, "Allegretto"),
            (.kimiCodingPlanGlobal, #"{"user_level_name":"Vivace","usages":{"limit_5h":{"used_ratio":0.25}}}"#, "Vivace"),
            (.mimoTokenPlan, #"{"plan":{"name":"Pro"},"quota":{"total_credits":100,"used_credits":10}}"#, "Pro")
        ]
        for (kind, body, expected) in examples {
            let mock = MockHTTP { _ in (200, self.json(body)) }
            let account = try #require(try await ModelProviderQuota.fetch(kind: kind, apiKey: "k", httpFetch: mock.call))
            #expect(account.plan == expected)
            #expect(!account.usage.isEmpty)
        }
    }

    @Test func minimaxPlanWindowsAndNonPlanKeyHidden() async throws {
        let plan = #"{"base_resp":{"status_code":0},"model_remains":[{"model_name":"general","current_interval_remaining_percent":80,"end_time":1780000000000,"current_weekly_status":1,"current_weekly_remaining_percent":40,"weekly_end_time":1781000000000},{"model_name":"video"}]}"#
        let mock = MockHTTP { req in
            #expect(req.url?.absoluteString == "https://api.minimaxi.com/v1/api/openplatform/coding_plan/remains")
            return (200, self.json(plan))
        }
        let account = try #require(try await ModelProviderQuota.fetch(kind: .minimaxPlanCN, apiKey: "k", httpFetch: mock.call))
        #expect(account.plan == nil)
        #expect(account.usage.count == 2)
        #expect(account.usage.first?.usedPercent == 20)
        #expect(account.usage.last?.usedPercent == 60)

        let noPlan = MockHTTP { _ in (200, self.json(#"{"base_resp":{"status_code":2061,"status_msg":"no plan"}}"#)) }
        #expect(try await ModelProviderQuota.fetch(kind: .minimaxPlanCN, apiKey: "k", httpFetch: noPlan.call) == nil)
        let unauthorized = MockHTTP { _ in (401, Data()) }
        #expect(try await ModelProviderQuota.fetch(kind: .minimaxPlanCN, apiKey: "k", httpFetch: unauthorized.call) == nil)
    }

    @Test func moonshotAPIAndMimoBothModesAndStepFunAndOpenRouter() async throws {
        let moon = MockHTTP { _ in (200, self.json(#"{"code":0,"data":{"available_balance":12.5}}"#)) }
        let mAcc = try #require(try await ModelProviderQuota.fetch(kind: .moonshotAPICN, apiKey: "k", httpFetch: moon.call))
        #expect(mAcc.credits?.amount == "12.50" && mAcc.workspaceName == "CNY")

        let mimoAPI = MockHTTP { _ in (200, self.json(#"{"balance_infos":[{"currency":"CNY","total_available":"50.00","frozen_balance":"5.00"}]}"#)) }
        let miAcc = try #require(try await ModelProviderQuota.fetch(kind: .mimoAPI, apiKey: "k", httpFetch: mimoAPI.call))
        #expect(miAcc.credits?.amount == "45.00")

        let mimoPlan = MockHTTP { _ in (200, self.json(#"{"quota":{"total_credits":1000,"used_credits":250},"period":{"start_at":"2027-01-01 00:00:00","end_at":"2027-02-01 00:00:00"}}"#)) }
        let mpAcc = try #require(try await ModelProviderQuota.fetch(kind: .mimoTokenPlan, apiKey: "tp-k", httpFetch: mimoPlan.call))
        #expect(abs((mpAcc.usage.first?.usedPercent ?? 0) - 25) < 0.01)

        let step = MockHTTP { _ in (200, self.json(#"{"balance":"77.30"}"#)) }
        #expect(try await ModelProviderQuota.fetch(kind: .stepfunAPI, apiKey: "k", httpFetch: step.call)?.credits?.amount == "77.30")

        let sfEn = MockHTTP { _ in (200, self.json(#"{"data":{"totalBalance":"9.99"}}"#)) }
        let sf = try #require(try await ModelProviderQuota.fetch(kind: .siliconflowGlobal, apiKey: "k", httpFetch: sfEn.call))
        #expect(sf.workspaceName == "USD" && sf.credits?.amount == "9.99")

        let or = MockHTTP { _ in (200, self.json(#"{"data":{"total_credits":20,"total_usage":5.5}}"#)) }
        #expect(try await ModelProviderQuota.fetch(kind: .openrouterAPI, apiKey: "k", httpFetch: or.call)?.credits?.amount == "14.5000")
    }
    @Test func openCodeGoPlanUsageAndZenKeyWithoutGoAreDistinguished() async throws {
        #expect(ModelProviderQuotaKind(builtInProviderID: "opencode-go") == .openCodeGoPlan)
        #expect(ModelProviderQuotaKind(baseURL: "https://opencode.ai/inference/go/openai/v1") == .openCodeGoPlan)
        #expect(ModelProviderQuotaKind(baseURL: "https://opencode.ai/inference/openai/v1") == nil)

        let body = #"{"usage":{"rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},"weekly":{"status":"rate-limited","percent":100,"resetsAt":"2026-11-23T00:00:00.000Z"},"monthly":{"status":"ok","percent":12,"resetsAt":"2026-12-01T00:00:00.000Z"}}}"#
        let mock = MockHTTP { req in
            #expect(req.url?.absoluteString == "https://opencode.ai/inference/go/v1/usage")
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer oc_sk_test")
            return (200, self.json(body))
        }
        let account = try #require(try await ModelProviderQuota.fetch(kind: .openCodeGoPlan, apiKey: "oc_sk_test", httpFetch: mock.call))
        #expect(account.usage.count == 3)
        #expect(account.usage[0].windowMinutes == 300 && account.usage[0].usedPercent == 30)
        #expect(account.usage[1].usedPercent == 100)
        #expect(account.usage[2].kind == .monthly)
        #expect(account.usage[2].resetsAt != nil)

        let noGo = MockHTTP { _ in (403, self.json(#"{"error":"not subscribed"}"#)) }
        #expect(try await ModelProviderQuota.fetch(kind: .openCodeGoPlan, apiKey: "zen-key", httpFetch: noGo.call) == nil)

        var code: String?
        let badKey = MockHTTP { _ in (401, Data()) }
        do {
            _ = try await ModelProviderQuota.fetch(kind: .openCodeGoPlan, apiKey: "bad", httpFetch: badKey.call)
        } catch let failure as ProviderFailure {
            code = failure.error.code
        }
        #expect(code == VPErrorCode.providerNotLoggedIn)
    }

}

private final class LockedStrings: @unchecked Sendable {
    private let items = OSAllocatedUnfairLock(initialState: [String]())
    var all: [String] { items.withLock { $0 } }
    func append(_ s: String) { items.withLock { $0.append(s) } }
}
