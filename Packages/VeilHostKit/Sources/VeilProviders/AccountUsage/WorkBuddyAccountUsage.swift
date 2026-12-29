import Foundation
import VeilEngine
import VeilProtocol

/// Billing is independent of the ACP turn's token counts. The CLI owns login
/// and renewal. A quota query only reads the current instance's session.
enum WorkBuddyAccountUsage {
    private struct Session {
        let origin: String
        let domain: String?
        let account: JSONValue
        let token: String
        let uid: String
    }

    static func isInternational(_ instance: InstanceID, environment: [String: String]) -> Bool {
        (try? session(instance, environment: environment))?.origin == "www.workbuddy.ai"
    }

    /// The selector carries the tier rules but not the user's subscription.
    /// Use only the signed-in instance, and keep the tier for this ACP process.
    static func internationalMembership(_ instance: InstanceID, environment: [String: String],
                                        httpFetch: UsageHTTPFetch = UsageHTTP.live) async -> WorkBuddyCatalog.Membership? {
        guard let login = try? session(instance, environment: environment), login.origin == "www.workbuddy.ai" else { return nil }
        if let tier = WorkBuddyCatalog.Membership(login.account["user_type"]?.string ?? login.account["userType"]?.string) {
            return tier
        }
        guard let root = try? await meter(login, timeout: 4, httpFetch: httpFetch),
              let rows = root["data"]?["Response"]?["Data"]?["Accounts"]?.array else { return .free }
        // Prefer the subscription SKU to a localized package name. Neither
        // bonus credits nor the current balance determine model eligibility.
        let plan = WorkBuddyCredits.subscriptionTier(rows) ?? WorkBuddyCredits.plan(rows, international: true)
        return WorkBuddyCatalog.Membership(plan) ?? .free
    }

    private static func session(_ instance: InstanceID, environment env: [String: String]) throws -> Session? {
        guard env["CODEBUDDY_API_KEY", default: ""].isEmpty,
              env["CODEBUDDY_BASE_URL"] == nil,
              !env.keys.contains(where: { $0.hasPrefix("ACC_PRODUCT_CONFIG") }) else { return nil }
        let home = try IsolatedStorage.verifiedHome(in: env)
        let config = home.appendingPathComponent(".codebuddy")
        let file = config.appendingPathComponent("auth/session.info")
        guard env["VEIL_AGENT_INSTANCE"] == instance.rawValue, env["CODEBUDDY_CONFIG_DIR"] == config.path,
              env["CODEBUDDY_AUTH_FILE_PATH"] == file.path else { throw ProviderFailure(VPErrorCode.isolationFailed) }
        try IsolatedStorage.verifyAncestors(file, inside: home, isolated: true)
        guard let data = try IsolatedStorage.readRegularFile(file, requirePrivateMode: true),
              let session = try? JSONValue.parse(data), let auth = session["auth"], let account = session["account"],
              let token = field(auth["accessToken"]), let uid = field(account["uid"]) else {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
        let domain = field(auth["domain"])?.lowercased()
        let origin: String
        switch domain {
        case "www.codebuddy.cn", "codebuddy.cn", "copilot.tencent.com", "www.workbuddy.cn", "workbuddy.cn":
            origin = "copilot.tencent.com"
        case "www.codebuddy.ai", "codebuddy.ai", "www.workbuddy.ai", "workbuddy.ai":
            origin = "www.workbuddy.ai"
        case nil:
            switch env["CODEBUDDY_INTERNET_ENVIRONMENT"] {
            case "internal": origin = "copilot.tencent.com"
            case "external": origin = "www.workbuddy.ai"
            default: throw UsageMapping.Failure.unavailable
            }
        default: throw UsageMapping.Failure.unavailable
        }
        return Session(origin: origin, domain: domain, account: account, token: token, uid: uid)
    }

    static func fetch(_ context: ProbeContext, httpFetch: UsageHTTPFetch = UsageHTTP.live) async throws -> AccountInfo? {
        guard let session = try session(context.instanceID, environment: context.environment) else { return nil }
        let root = try await meter(session, timeout: 15, httpFetch: httpFetch)
        let account = session.account
        var info = try UsageMapping.workBuddy(root, international: session.origin == "www.workbuddy.ai")
        // The current login also supplies the account type if billing only
        // returned promotional packages with no subscription SKU.
        if info.plan == nil {
            for key in ["type", "accountType"] {
                switch field(account[key])?.lowercased() {
                case "personal": info.plan = "personal"
                case "ultimate": info.plan = "enterprise"
                case "exclusive": info.plan = "exclusive"
                default: continue
                }
                break
            }
        }
        AccountIdentity.apply(to: &info, email: account["email"]?.string, username: account["nickname"]?.string, id: session.uid)
        info.workspaceName = account["enterpriseName"]?.string
        return info
    }

    private static func meter(_ session: Session, timeout: TimeInterval, httpFetch: UsageHTTPFetch) async throws -> JSONValue {
        let account = session.account, origin = session.origin
        let enterprise = tenant(account, token: session.token)
        let meter = enterprise == nil ? "get-user-resource" : "get-enterprise-user-usage"
        var request = URLRequest(url: URL(string: "https://\(origin)/v2/billing/meter/\(meter)")!)
        request.timeoutInterval = timeout
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("CLI/2.0.0 WorkBuddy/5.5.6", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        request.setValue(session.uid, forHTTPHeaderField: "X-User-Id")
        request.setValue(session.domain ?? origin, forHTTPHeaderField: "X-Domain")
        if let enterprise {
            request.setValue(enterprise, forHTTPHeaderField: "X-Enterprise-Id")
            request.setValue(enterprise, forHTTPHeaderField: "X-Tenant-Id")
        }
        let response = try await httpFetch(request)
        if response.statusCode == 401 { throw ProviderFailure(VPErrorCode.providerNotLoggedIn) }
        guard response.statusCode == 200 else { throw UsageMapping.Failure.unavailable }
        let root = try JSONValue.parse(response.data)
        if let code = root["code"]?.idString, code != "0" && code != "200" { throw UsageMapping.Failure.unavailable }
        return root
    }

    private static func field(_ value: JSONValue?) -> String? {
        guard let text = value?.idString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, !text.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        return text
    }

    private static func tenant(_ account: JSONValue, token: String) -> String? {
        let claims = JWTClaims.decodePayload(from: token)
        for source in [account, claims] {
            for key in ["enterpriseId", "enterprise_id", "tenantId", "tenant_id"] {
                if let id = field(source?[key]) { return id }
            }
        }
        guard let last = claims?["iss"]?.string?.split(separator: "/").last, last.hasPrefix("sso-") else { return nil }
        return field(.string(String(last.dropFirst(4))))
    }
}

extension UsageMapping {
    /// One spendable balance. A depleted bonus or subscription package must
    /// never make the menu bar or the account switcher report an empty account.
    static func workBuddy(_ root: JSONValue, international: Bool = false) throws -> AccountInfo {
        if let code = root["code"]?.idString, code != "0" && code != "200" { throw Failure.unavailable }
        let data = root["data"]
        for node in [data?["data"], data, data?["response"]?["data"], data?["Response"]?["Data"], root] {
            guard let limit = WorkBuddyCredits.decimal(node?["limitNum"]) else { continue }
            if limit < 0 {
                return AccountInfo(kind: "workbuddy", plan: "enterprise", credits: .init(amount: nil, unlimited: true, hasCredits: true),
                                   layout: .creditVault, accent: .violet)
            }
            let used = max(0, WorkBuddyCredits.decimal(node?["credit"]) ?? 0)
            var meter = WorkBuddyCredits()
            meter.add(limit: limit, remaining: max(0, limit - used), expiry: WorkBuddyCredits.date(node?["cycleResetTime"]))
            return meter.account(plan: "enterprise")
        }

        guard let rows = data?["Response"]?["Data"]?["Accounts"]?.array else { throw Failure.unavailable }
        var total = WorkBuddyCredits(), subscription = WorkBuddyCredits(), activity = WorkBuddyCredits()
        for row in rows {
            guard let size = WorkBuddyCredits.decimal(row["CycleCapacitySizePrecise"]) ?? WorkBuddyCredits.decimal(row["CycleCapacitySize"]),
                  size > 0 else { continue }
            let remaining = max(0, WorkBuddyCredits.decimal(row["CycleCapacityRemainPrecise"]) ??
                                WorkBuddyCredits.decimal(row["CycleCapacityRemain"]) ?? 0)
            let expiry = WorkBuddyCredits.date(row["CycleEndTime"])
            total.add(limit: size, remaining: remaining, expiry: expiry)
            if row["CapacityType"]?.idString == "2" {
                subscription.add(limit: size, remaining: remaining, expiry: expiry)
            } else {
                activity.add(limit: size, remaining: remaining, expiry: expiry)
            }
        }
        guard total.limit > 0 else { throw Failure.unavailable }
        let details = [subscription.detail("plan_credits"), activity.detail("bonus_credits")].compactMap { $0 }
        return total.account(plan: WorkBuddyCredits.plan(rows, international: international), details: details)
    }
}

private struct WorkBuddyCredits {
    var limit: Decimal = 0
    var used: Decimal = 0
    var remaining: Decimal = 0
    var expiries = Set<Date>()

    mutating func add(limit: Decimal, remaining: Decimal, expiry: Date?) {
        self.limit += limit
        self.remaining += remaining
        used += max(0, limit - remaining)
        if let expiry { expiries.insert(expiry) }
    }

    // Sum the precise package amounts before rounding for display. A small
    // positive balance must never appear as zero.
    private func amount(_ value: Decimal) -> String {
        guard value >= 0.01 else { return value.description }
        var raw = value, rounded = Decimal()
        NSDecimalRound(&rounded, &raw, 2, .plain)
        return rounded.description
    }

    func account(plan: String?, details: [AccountInfo.UsageWindow.Detail] = []) -> AccountInfo {
        let percent = limit > 0 ? NSDecimalNumber(decimal: used / limit * 100).doubleValue : 100
        // There is no single rollover when packages expire on different days.
        let reset = expiries.count == 1 ? expiries.first : nil
        let balance = amount(remaining)
        let window = AccountInfo.UsageWindow(usedPercent: min(100, percent), resetsAt: reset,
                                             usedAmount: amount(used), limitAmount: amount(limit),
                                             remainingAmount: balance, details: details)
        return AccountInfo(kind: "workbuddy", plan: plan, usage: [window],
                           credits: .init(amount: balance, unlimited: false, hasCredits: remaining > 0),
                           layout: .creditVault, accent: .violet)
    }

    func detail(_ label: String) -> AccountInfo.UsageWindow.Detail? {
        guard limit > 0 else { return nil }
        return .init(label: label, value: "\(amount(remaining)) / \(amount(limit))")
    }

    static func decimal(_ value: JSONValue?) -> Decimal? {
        let text: String
        switch value {
        case .int(let amount): return Decimal(amount)
        case .double(let amount) where amount.isFinite: text = String(amount)
        case .string(let amount):
            text = amount.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil else { return nil }
        default: return nil
        }
        return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
    }

    static func date(_ value: JSONValue?) -> Date? {
        if let parsed = UsageMapping.date(value) { return parsed }
        guard let text = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}/) != nil else { return nil }
        return UsageMapping.date(.string(text.replacingOccurrences(of: " ", with: "T") + "+08:00"))
    }

    static func plan(_ rows: [JSONValue], international: Bool) -> String? {
        if international {
            for row in rows where row["CapacityType"]?.idString == "2" {
                guard let name = row["PackageName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty, name != "Plan Bonus" else { continue }
                return name == "Free Plan Subscription" ? "Free Plan" : name
            }
            return "Free Plan"
        }
        return subscriptionTier(rows)
    }

    static func subscriptionTier(_ rows: [JSONValue]) -> String? {
        // Package names change with campaigns. Rank the actual subscription SKUs.
        let tiers = [("027", "flagship"), ("026", "advanced"), ("023", "youth"),
                     ("002", "standard-tier"), ("003", "standard-tier"), ("005", "standard-tier"),
                     ("001", "trial"), ("006", "trial")]
        let codes = rows.compactMap { $0["PackageCode"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) }
        return tiers.first { sku, _ in codes.contains { $0.hasPrefix("TCACA_code_\(sku)_") } }?.1
    }
}
