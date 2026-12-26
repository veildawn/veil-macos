import Foundation
import VeilEngine
import VeilProtocol

/// Queries built-in model providers' subscription Plan quota and/or prepaid
/// API balance using the configured inference API key. Endpoints are fixed
/// official HTTPS hosts so credentials are never sent to arbitrary URLs.
///
/// Returns `nil` when the key is valid for the vendor but the account does not
/// subscribe to the queried Plan (so non-Plan users do not see error cards).
public enum ModelProviderQuota {
    public static func fetch(kind: ModelProviderQuotaKind, apiKey: String) async throws -> AccountInfo? {
        try await fetch(kind: kind, apiKey: apiKey, httpFetch: UsageHTTP.live)
    }

    static func fetch(kind: ModelProviderQuotaKind, apiKey: String,
                      httpFetch: UsageHTTPFetch) async throws -> AccountInfo? {
        switch kind {
        case .deepseekAPI:
            let root = try await getJSON("https://api.deepseek.com/user/balance", key: apiKey, bearer: true, kind: kind, httpFetch: httpFetch)
            return deepseekAccount(root)
        case .moonshotAPICN, .moonshotAPIGlobal:
            let host = kind == .moonshotAPICN ? "api.moonshot.cn" : "api.moonshot.ai"
            let root = try await getJSON("https://\(host)/v1/users/me/balance", key: apiKey, bearer: true, kind: kind, httpFetch: httpFetch)
            guard let amount = decimalString(root["data"]?["available_balance"]) else { return nil }
            let currency = kind == .moonshotAPICN ? "CNY" : "USD"
            return balanceAccount(amount: amount, currency: currency)
        case .siliconflowCN, .siliconflowGlobal:
            let host = kind == .siliconflowCN ? "api.siliconflow.cn" : "api.siliconflow.com"
            let root = try await getJSON("https://\(host)/v1/user/info", key: apiKey, bearer: true, kind: kind, httpFetch: httpFetch)
            guard let data = root["data"], data.object != nil else { return nil }
            for field in ["totalBalance", "balance", "chargeBalance"] {
                if let amount = decimalString(data[field]) {
                    return balanceAccount(amount: amount, currency: kind == .siliconflowCN ? "CNY" : "USD")
                }
            }
            return nil
        case .openrouterAPI:
            let root = try await getJSON("https://openrouter.ai/api/v1/credits", key: apiKey, bearer: true, kind: kind, httpFetch: httpFetch)
            guard let credits = number(root["data"]?["total_credits"]),
                  let used = number(root["data"]?["total_usage"]) else { return nil }
            let remaining = credits - used
            return balanceAccount(amount: String(format: "%.4f", remaining), currency: "USD")
        case .stepfunAPI:
            let root = try await getJSON("https://api.stepfun.com/v1/accounts", key: apiKey, bearer: true, kind: kind, httpFetch: httpFetch)
            guard let amount = decimalString(root["balance"]) else { return nil }
            return balanceAccount(amount: amount, currency: "CNY")
        case .mimoAPI:
            let root = try await getJSON("https://api.xiaomimimo.com/v1/platform/balance", key: apiKey, bearer: true, kind: kind, httpFetch: httpFetch)
            for info in root["balance_infos"]?.array ?? [] {
                if let total = number(info["total_available"]) {
                    let frozen = number(info["frozen_balance"]) ?? 0
                    let currency = info["currency"]?.string ?? "CNY"
                    return balanceAccount(amount: String(format: "%.2f", total - frozen), currency: currency)
                }
            }
            return nil
        case .openCodeGoPlan:
            // Official docs: 401 = invalid key, 403 = valid key without a Go subscription.
            let url = URL(string: "https://opencode.ai/inference/go/v1/usage")!
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            let response: (statusCode: Int, data: Data)
            do {
                response = try await httpFetch(request)
            } catch {
                throw DomainError(VPErrorCode.providerUsageNetwork, ["driver": kind.rawValue])
            }
            if response.statusCode == 403 { return nil }
            if response.statusCode == 401 {
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": kind.rawValue])
            }
            guard response.statusCode == 200, let root = try? JSONValue.parse(response.data) else {
                throw DomainError(VPErrorCode.providerUsageNetwork, ["driver": kind.rawValue])
            }
            return openCodeGoAccount(root)
        case .mimoTokenPlan:
            let root = try await getJSON("https://token-plan-cn.xiaomimimo.com/v1/platform/token_plan",
                                         key: apiKey, bearer: true, kind: kind, httpFetch: httpFetch)
            guard let quota = root["quota"], let total = number(quota["total_credits"]), total > 0 else { return nil }
            let used = number(quota["used_credits"]) ?? (number(quota["remaining_credits"]).map { total - $0 })
            guard let used else { return nil }
            let start = resetDate(root["period"]?["start_at"])
            let end = resetDate(root["period"]?["end_at"])
            let minutes: Int? = if let start, let end, end > start { Int(end.timeIntervalSince(start) / 60) } else { nil }
            let window = AccountInfo.UsageWindow(
                usedPercent: min(100, max(0, used / total * 100)),
                windowMinutes: minutes, resetsAt: end)
            return AccountInfo(kind: "provider_plan", plan: planName(root, quota),
                               usage: [window], layout: .structuredStack)
        case .minimaxPlanCN, .minimaxPlanGlobal:
            let host = kind == .minimaxPlanCN ? "api.minimaxi.com" : "api.minimax.io"
            let root: JSONValue
            do {
                root = try await getJSON("https://\(host)/v1/api/openplatform/coding_plan/remains",
                                         key: apiKey, bearer: true, kind: kind, httpFetch: httpFetch)
            } catch let failure as ProviderFailure where failure.error.code == VPErrorCode.providerNotLoggedIn {
                return nil // Key valid or invalid outside Coding Plan: do not show a plan card.
            }
            return minimaxPlanAccount(root)
        case .kimiCodingPlanCN, .kimiCodingPlanGlobal:
            let host = kind == .kimiCodingPlanCN ? "api.kimi.com" : "api.kimi.ai"
            let root = try await getJSON("https://\(host)/coding/v1/usages", key: apiKey, bearer: true, kind: kind, httpFetch: httpFetch)
            return try kimiPlanAccount(root, currency: kind == .kimiCodingPlanCN ? "CNY" : "USD")
        case .zhipuCN, .zhipuGlobal:
            return try await zhipuAccount(isCN: kind == .zhipuCN, apiKey: apiKey, httpFetch: httpFetch)
        }
    }

    // MARK: - Parsers

    /// Only take explicit membership metadata. Quota sizes can be shared by
    /// different plans and can change independently of a subscription.
    private static func planName(_ sources: JSONValue?...) -> String? {
        for case let source? in sources {
            let fields = [source["current_subscribe_title"], source["user_level_name"],
                          source["plan_name"], source["planName"], source["plan"]?["name"],
                          source["plan"], source["tier"]]
            for field in fields {
                guard let name = field?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty, name.count <= 128, name.lowercased() != "unknown" else { continue }
                return name
            }
        }
        return nil
    }

    private static func openCodeGoAccount(_ root: JSONValue) -> AccountInfo? {
        guard let usage = root["usage"], usage.object != nil else { return nil }
        var windows: [AccountInfo.UsageWindow] = []
        if let entry = usage["rolling"], let pct = UsageMapping.usedPercent(entry["percent"]) {
            windows.append(.init(usedPercent: min(100, max(0, pct)), windowMinutes: 300,
                                 resetsAt: UsageMapping.date(entry["resetsAt"])))
        }
        if let entry = usage["weekly"], let pct = UsageMapping.usedPercent(entry["percent"]) {
            windows.append(.init(usedPercent: min(100, max(0, pct)), windowMinutes: 10080,
                                 resetsAt: UsageMapping.date(entry["resetsAt"])))
        }
        if let entry = usage["monthly"], let pct = UsageMapping.usedPercent(entry["percent"]) {
            windows.append(.init(usedPercent: min(100, max(0, pct)), resetsAt: UsageMapping.date(entry["resetsAt"]),
                                 kind: .monthly))
        }
        guard !windows.isEmpty else { return nil }
        return AccountInfo(kind: "provider_plan", plan: planName(root, usage) ?? "Go", usage: windows, layout: .structuredStack)
    }

    private static func deepseekAccount(_ root: JSONValue) -> AccountInfo? {
        var entries: [(amount: String, value: Decimal, currency: String)] = []
        for info in root["balance_infos"]?.array ?? [] {
            guard let amount = decimalString(info["total_balance"]),
                  let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")) else { continue }
            let currency = info["currency"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            entries.append((amount, value, currency?.isEmpty == false ? currency! : "CNY"))
        }
        // Accounts may list CNY and USD wallets together: hide empty ones when another holds funds.
        if entries.contains(where: { $0.value > 0 }) {
            entries = entries.filter { $0.value > 0 }
        }
        guard let first = entries.first else { return nil }
        return balanceAccount(amount: first.amount, currency: first.currency)
    }

    private static func minimaxPlanAccount(_ root: JSONValue) -> AccountInfo? {
        if let base = root["base_resp"], let status = base["status_code"]?.int, status != 0 { return nil }
        let rows = root["model_remains"]?.array ?? root["data"]?["model_remains"]?.array
        guard let general = rows?.first(where: { $0["model_name"]?.string == "general" }) else {
            return nil
        }
        var windows: [AccountInfo.UsageWindow] = []
        if let remaining = number(general["current_interval_remaining_percent"]) {
            windows.append(.init(usedPercent: min(100, max(0, 100 - remaining)), windowMinutes: 300,
                                 resetsAt: UsageMapping.epochMillis(general["end_time"])))
        }
        let weeklyStatus = general["current_weekly_status"]?.int
        if weeklyStatus == 1 || weeklyStatus == 2,
           let remaining = number(general["current_weekly_remaining_percent"]) {
            windows.append(.init(usedPercent: min(100, max(0, 100 - remaining)), windowMinutes: 10080,
                                 resetsAt: UsageMapping.epochMillis(general["weekly_end_time"])))
        }
        guard !windows.isEmpty else { return nil }
        return AccountInfo(kind: "provider_plan", plan: planName(root, root["data"], general),
                           usage: windows, layout: .structuredStack)
    }

    private static func kimiPlanAccount(_ root: JSONValue, currency: String) throws -> AccountInfo? {
        var windows: [AccountInfo.UsageWindow] = []
        var hasFiveHour = false
        var hasWeekly = false

        for item in root["limits"]?.array ?? [] {
            guard let detail = item["detail"], let pct = countUsagePercent(limit: detail["limit"], remaining: detail["remaining"]) else { continue }
            windows.append(.init(usedPercent: pct, windowMinutes: 300, resetsAt: resetDate(detail["resetTime"])))
            hasFiveHour = true
        }
        if let usage = root["usage"], let pct = countUsagePercent(limit: usage["limit"], remaining: usage["remaining"]) {
            windows.append(.init(usedPercent: pct, windowMinutes: 10080, resetsAt: resetDate(usage["resetTime"])))
            hasWeekly = true
        }

        var credits: AccountInfo.CreditBalance?
        let user = root["user"]
        let membership = user?["membership"]
        let levelName: String? = switch membership?["level"]?.string {
        case "LEVEL_BASIC": "Adagio"
        case "LEVEL_STANDARD": "Moderato"
        case "LEVEL_INTERMEDIATE": "Allegretto"
        case "LEVEL_ADVANCED": "Allegro"
        case "LEVEL_PREMIUM": "Vivace"
        case "LEVEL_FREE": "free"
        default: nil
        }
        var plan = planName(user, membership, root) ?? levelName
        if let rich = try? UsageMapping.kimi(root) {
            for window in rich.usage {
                if window.windowMinutes == 300 && hasFiveHour { continue }
                if window.windowMinutes == 10080 && hasWeekly { continue }
                windows.append(window)
            }
            credits = rich.credits
            plan = rich.plan ?? plan
        }
        guard !windows.isEmpty || credits != nil else { return nil }
        return AccountInfo(kind: "provider_plan", plan: plan, usage: windows, credits: credits,
                           workspaceName: credits != nil ? currency : nil, layout: .structuredStack)
    }

    private static func countUsagePercent(limit: JSONValue?, remaining: JSONValue?) -> Double? {
        guard let limit = number(limit), limit > 0, let remaining = number(remaining) else { return nil }
        return min(100, max(0, (limit - remaining) / limit * 100))
    }

    // MARK: - Zhipu dual mode (Coding Plan quota + API balance)

    private static func zhipuAccount(isCN: Bool, apiKey: String,
                                     httpFetch: UsageHTTPFetch) async throws -> AccountInfo? {
        let host = isCN ? "https://open.bigmodel.cn" : "https://api.z.ai"
        let currency = isCN ? "CNY" : "USD"
        let planRoot = try await getJSON("\(host)/api/monitor/usage/quota/limit", key: apiKey, bearer: false,
                                         kind: isCN ? .zhipuCN : .zhipuGlobal, extraHeaders: [
            "Content-Type": "application/json", "Accept-Language": "en-US,en",
         ], httpFetch: httpFetch)
        let businessSuccess = planRoot["code"]?.int == 200 || planRoot["success"]?.bool == true

        if businessSuccess, let rich = try? UsageMapping.zcode(planRoot, family: "provider_plan"),
           !rich.usage.isEmpty {
            // Zhipu accounts can hold both a Coding Plan and wallet balance: attach balance best-effort.
            var result = AccountInfo(kind: "provider_plan", plan: rich.plan ?? planName(planRoot["data"], planRoot),
                                     usage: rich.usage, workspaceName: currency, layout: .structuredStack)
            if let wallet = try? await zhipuBalance(host: host, apiKey: apiKey, kind: isCN ? .zhipuCN : .zhipuGlobal, httpFetch: httpFetch) {
                result.credits = wallet
            }
            return result
        }

        // Pay-as-you-go account without a Coding Plan: query API wallet balance.
        if let wallet = try await zhipuBalance(host: host, apiKey: apiKey, kind: isCN ? .zhipuCN : .zhipuGlobal, httpFetch: httpFetch) {
            return balanceAccount(amount: wallet.amount ?? "0", currency: currency)
        }
        return nil
    }

    private static func zhipuBalance(host: String, apiKey: String,
                                     kind: ModelProviderQuotaKind,
                                     httpFetch: UsageHTTPFetch) async throws -> AccountInfo.CreditBalance? {
        let root = try await getJSON("\(host)/api/biz/account/query-customer-account-report",
                                     key: apiKey, bearer: false, kind: kind,
                                     extraHeaders: ["Accept-Language": "en-US,en"], httpFetch: httpFetch)
        if root["success"]?.bool == false { return nil }
        let data = (root["data"]?.object != nil ? root["data"] : root)
        guard let amount = decimalString(data?["availableBalance"]) ?? decimalString(data?["balance"]) else { return nil }
        return AccountInfo.CreditBalance(amount: amount, unlimited: false, hasCredits: true)
    }

    private static func zhipuHasNoPlan(_ body: JSONValue) -> Bool {
        guard body["success"]?.bool == false else { return false }
        let msg = body["msg"]?.string?.lowercased() ?? ""
        let compact = msg.filter { !$0.isWhitespace && $0 != "_" && $0 != "-" }
        guard compact.contains("codingplan") else { return false }
        let negatives = ["不存在", "没有", "未开通", "not exist", "not found", "not have", "doesn't have", "no coding plan", "not subscribed"]
        return negatives.contains { msg.contains($0) }
    }

    // MARK: - Shared HTTP & formatting

    private static func getJSON(_ urlString: String, key: String, bearer: Bool,
                                kind: ModelProviderQuotaKind,
                                extraHeaders: [String: String] = [:],
                                httpFetch: UsageHTTPFetch) async throws -> JSONValue {
        guard let url = URL(string: urlString) else { throw DomainError(VPErrorCode.providerUsageNetwork) }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(bearer ? "Bearer \(key)" : key, forHTTPHeaderField: "Authorization")
        for (field, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: field) }

        let response: (statusCode: Int, data: Data)
        do {
            response = try await httpFetch(request)
        } catch {
            throw DomainError(VPErrorCode.providerUsageNetwork, ["driver": kind.rawValue])
        }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": kind.rawValue])
        }
        guard response.statusCode == 200, response.data.count <= 1 << 20,
              let root = try? JSONValue.parse(response.data), root.object != nil else {
            throw DomainError(VPErrorCode.providerUsageNetwork, ["driver": kind.rawValue])
        }
        return root
    }

    private static func balanceAccount(amount: String, currency: String) -> AccountInfo {
        AccountInfo(kind: "provider_balance", plan: currency, usage: [],
                    credits: AccountInfo.CreditBalance(amount: amount, unlimited: false, hasCredits: true),
                    workspaceName: currency)
    }

    private static func number(_ value: JSONValue?) -> Double? {
        switch value {
        case let .int(n): return Double(n)
        case let .double(n) where n.isFinite: return n
        case let .string(s): return Double(s)
        default: return nil
        }
    }

    private static func decimalString(_ value: JSONValue?) -> String? {
        if let text = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
           Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) != nil {
            return text
        }
        if let n = number(value) {
            return String(format: "%.2f", n)
        }
        return nil
    }

    private static func resetDate(_ value: JSONValue?) -> Date? {
        if let n = number(value) {
            if n > 100_000_000_000 { return Date(timeIntervalSince1970: n / 1000) }
            if n > 1_000_000_000 { return Date(timeIntervalSince1970: n) }
        }
        if let text = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            if let date = UsageMapping.date(.string(text)) { return date }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.date(from: text)
        }
        return nil
    }

    /// Collects keys from the instance environment or a harness-local OpenCode
    /// credential store (auth.json / SQLite) when one exists inside its boundary.
    public static func builtInKeys(kind: ModelProviderQuotaKind, environment: [String: String]) -> [String] {
        var keys: [String] = []
        func append(_ raw: String?) {
            let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !key.isEmpty && !keys.contains(key) { keys.append(key) }
        }
        for name in kind.builtInEnvVars { append(environment[name]) }
        for key in openCodeKeys(kind: kind, environment: environment) { append(key) }
        return keys
    }

    private static func openCodeKeys(kind: ModelProviderQuotaKind, environment: [String: String]) -> [String] {
        let ids = kind.openCodeIntegrationIDs
        var keys: [String] = []
        func append(_ key: String?) {
            guard let key, !key.isEmpty, !keys.contains(key) else { return }
            keys.append(key)
        }
        if let envInline = environment["OPENCODE_AUTH_CONTENT"], !envInline.isEmpty,
           let root = try? JSONValue.parse(Data(envInline.utf8)) {
            for id in ids { append(apiKeyValue(root[id])) }
        }
        if let (dataURL, boundaryURL, isolated) = try? IsolatedStorage.verifiedDataHome(in: environment) {
            let opencodeDir = dataURL.appendingPathComponent("opencode", isDirectory: true)
            let authURL = opencodeDir.appendingPathComponent("auth.json")
            if (try? IsolatedStorage.verifyAncestors(authURL, inside: boundaryURL, isolated: isolated)) != nil,
               let data = try? IsolatedStorage.readRegularFile(authURL), !data.isEmpty,
               let root = try? JSONValue.parse(data) {
                for id in ids { append(apiKeyValue(root[id])) }
            }
            let dbFile = environment["OPENCODE_DB"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let dbName = (dbFile?.isEmpty == false ? dbFile! : "opencode.db")
            if dbName != ":memory:" {
                let dbURL = opencodeDir.appendingPathComponent(dbName)
                if (try? IsolatedStorage.verifyAncestors(dbURL, inside: boundaryURL, isolated: isolated)) != nil {
                    for id in ids {
                        append(OpenCodeAccountUsage.readStoredKey(at: dbURL, integrationID: id))
                    }
                }
            }
        }
        return keys
    }

    private static func apiKeyValue(_ entry: JSONValue?) -> String? {
        guard entry?["type"]?.string == "api", let key = entry?["key"]?.string?
            .trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return key
    }
}
