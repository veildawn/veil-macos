import CryptoKit
import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// MiniMax Code subscription quota and API-key region helpers. All reads stay
/// inside the verified instance boundary; outbound requests only target fixed
/// MiniMax origins and never follow redirects (via `UsageHTTP`).
enum MinimaxAccountUsage {
    private static let clientID = "mcode-public"
    private static let apiKeyEnv = "MCODE_PROVIDER_API_KEY"

    private enum AuthFailure: Error { case unauthorized }

    private struct OAuthContext {
        var accessToken: String
        var realUserID: String?
        var userEmail: String?
        var userName: String?
        var subUserName: String?
    }

    private struct PersonalWorkspace {
        var id: JSONValue
        var hasTokenPlan: Bool?
        var groupId: String?
        var tier: String?
        var subscriptionType: String?
    }

    // MARK: - Region & data directory

    static func dataDirectory(in environment: [String: String]) throws -> (data: URL, home: URL, isolated: Bool) {
        let home = try IsolatedStorage.verifiedHome(in: environment)
        let isolated = environment["VEIL_AGENT_INSTANCE"] != nil
        let raw = [environment["MINIMAX_DATA_DIR"], environment["MAVIS_DATA_DIR"]]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let data: URL
        if let raw {
            data = try IsolatedStorage.resolvePath(raw, inside: home, isolated: isolated)
        } else {
            data = home.appendingPathComponent(".minimax", isDirectory: true)
        }
        try IsolatedStorage.verifyAncestors(data, inside: home, isolated: isolated)
        return (data, home, isolated)
    }

    /// `regions.prod` uses mcode's own codes: `"cn"` or `"en"`.
    static func preferredRegionCode(environment: [String: String]) -> String {
        if let dir = try? dataDirectory(in: environment) {
            let file = dir.data.appendingPathComponent("preferences/mcode-region.json")
            if (try? IsolatedStorage.verifyAncestors(file, inside: dir.home, isolated: dir.isolated)) != nil,
               let data = try? IsolatedStorage.readRegularFile(file),
               let json = try? JSONValue.parse(data), json["version"]?.int == 1,
               let region = json["regions"]?["prod"]?.string, region == "cn" || region == "en" {
                return region
            }
        }
        if environment["MAVIS_REGION"] == "en" { return "en" }
        return "cn"
    }

    static func savePreferredRegion(_ code: String, environment: [String: String]) throws {
        guard code == "cn" || code == "en" else { return }
        let dir = try dataDirectory(in: environment)
        let prefsDir = dir.data.appendingPathComponent("preferences", isDirectory: true)
        try IsolatedStorage.verifyAncestors(prefsDir, inside: dir.home, isolated: dir.isolated)
        try FileManager.default.createDirectory(at: prefsDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try IsolatedStorage.verifyAncestors(prefsDir, inside: dir.home, isolated: dir.isolated)
        let file = prefsDir.appendingPathComponent("mcode-region.json")
        try IsolatedStorage.verifyAncestors(file, inside: dir.home, isolated: dir.isolated)
        var regions: [String: JSONValue] = [:]
        if let data = try IsolatedStorage.readRegularFile(file),
           let parsed = try? JSONValue.parse(data), let existing = parsed["regions"]?.object {
            regions = existing
        }
        regions["prod"] = .string(code)
        let payload: JSONValue = [
            "version": 1,
            "regions": .object(regions),
            "updatedAtMs": .int(Int64(Date().timeIntervalSince1970 * 1000)),
        ]
        try IsolatedStorage.writePrivateFile(try payload.serialized(), to: file)
    }

    static func resolveAPIKeyAuthMethod(environment: [String: String], methods: [String]) -> String? {
        guard environment[apiKeyEnv]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return nil }
        let global = preferredRegionCode(environment: environment) == "en"
        let candidate = global ? "minimax-code-api-key-global" : "minimax-code-api-key"
        return methods.isEmpty || methods.contains(candidate) ? candidate : nil
    }

    // MARK: - API key verification (save-time)

    private enum KeyProbe { case valid, rejected, unreachable }

    static func prepareAPIKey(_ key: String, context: ProbeContext,
                              httpFetch: UsageHTTPFetch = UsageHTTP.live) async throws {
        guard !key.isEmpty, key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "api_key"])
        }
        let first = preferredRegionCode(environment: context.environment)
        let order = [first, first == "en" ? "cn" : "en"]
        var sawUnreachable = false
        for code in order {
            switch await probeKey(key, code: code, httpFetch: httpFetch) {
            case .valid:
                try savePreferredRegion(code, environment: context.environment)
                return
            case .rejected: continue
            case .unreachable: sawUnreachable = true
            }
        }
        if !sawUnreachable {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "api_key"])
        }
        throw DomainError(VPErrorCode.providerUsageNetwork, ["driver": "minimax"])
    }

    private static func probeKey(_ key: String, code: String, httpFetch: UsageHTTPFetch) async -> KeyProbe {
        let host = code == "en" ? "api.minimax.io" : "api.minimaxi.com"
        let urls = ["https://\(host)/anthropic/v1/models", "https://\(host)/v1/models"]
        for (index, urlString) in urls.enumerated() {
            guard let url = URL(string: urlString) else { continue }
            var request = URLRequest(url: url, timeoutInterval: 12)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("MiniMaxCode", forHTTPHeaderField: "User-Agent")
            guard let response = try? await httpFetch(request) else {
                if index == 0 { continue }
                return .unreachable
            }
            if response.statusCode == 200, response.data.count <= 1 << 20,
               let root = try? JSONValue.parse(response.data) {
                if let error = root["error"], !error.isNull { return .rejected }
                if let base = root["base_resp"], base["status_code"]?.int != 0 { return .rejected }
                if root["data"]?.array?.contains(where: { clean($0["id"]?.string) != nil }) == true {
                    return .valid
                }
            }
            if response.statusCode == 401 || response.statusCode == 403 { return .rejected }
            if index == 0 { continue }
        }
        return .unreachable
    }

    // MARK: - Subscription quota

    static func fetch(_ context: ProbeContext, httpFetch: UsageHTTPFetch = UsageHTTP.live,
                      now: @escaping @Sendable () -> Date = { Date() }) async throws -> AccountInfo? {
        if context.environment[apiKeyEnv]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            let global = preferredRegionCode(environment: context.environment) == "en"
            do {
                var info = try await ModelProviderQuota.fetch(
                    kind: global ? .minimaxPlanGlobal : .minimaxPlanCN,
                    apiKey: context.environment[apiKeyEnv]!, httpFetch: httpFetch)
                info?.kind = "minimax"
                return info
            } catch is ProviderFailure {
                return nil
            } catch {
                throw UsageMapping.Failure.unavailable
            }
        }

        let code = preferredRegionCode(environment: context.environment)
        let dir = try dataDirectory(in: context.environment)
        guard var auth = try readOAuth(dir: dir, code: code) else {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": "minimax"])
        }
        do {
            return try await fetchTokenPlan(code: code, auth: &auth, httpFetch: httpFetch, now: now)
        } catch AuthFailure.unauthorized {
            // accountUsage is a read-only contract: rotating mcode's refresh token here
            // would desync auth.json from mcode's auth-state.json and revoke the live session.
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": "minimax"])
        } catch let error as ProviderFailure {
            throw error
        } catch {
            throw UsageMapping.Failure.unavailable
        }
    }

    /// Only the regional store binds a credential to a login generation.
    /// local-runtime.auth.json has neither region nor generation and may outlive logout.
    private static func readOAuth(dir: (data: URL, home: URL, isolated: Bool), code: String) throws -> OAuthContext? {
        let authHome = dir.data.appendingPathComponent("auth", isDirectory: true)
        let namespace = authHome.appendingPathComponent("prod/\(code)/\(clientID)", isDirectory: true)
        func read(_ name: String) throws -> JSONValue? {
            let url = namespace.appendingPathComponent(name)
            try IsolatedStorage.verifyAncestors(url, inside: dir.home, isolated: dir.isolated)
            guard let data = try IsolatedStorage.readRegularFile(url) else { return nil }
            return try? JSONValue.parse(data)
        }
        let account = sha256Base64URL("\(authHome.path)\0\(clientID)")
        let key = "com.minimax.mcode.oauth.prod.\(code)\0\(account)"
        guard let state = try read("auth-state.json"),
              state["schemaVersion"]?.int == 1 || state["schemaVersion"]?.int == 2,
              state["status"]?.string == "authenticated", state["storeKind"]?.string == "file",
              state["clientId"]?.string == clientID,
              state["region"] == nil || state["region"]?.string == code,
              state["buildEnv"] == nil || state["buildEnv"]?.string == "prod",
              let generation = state["generation"]?.int, generation >= 0,
              let payload = try read("auth.json"), payload["schemaVersion"]?.int == 1,
              let record = payload["records"]?[key], record["clientId"]?.string == clientID,
              record["generation"]?.int == generation,
              let token = clean(record["accessToken"]?.string) else { return nil }

        let claims = JWTClaims.decodePayload(from: token)
        return OAuthContext(accessToken: token,
                            realUserID: clean(claims?["sub"]?.string ?? claims?["user_id"]?.string),
                            userEmail: clean(claims?["email"]?.string))
    }

    private static func fetchTokenPlan(code: String, auth: inout OAuthContext,
                                       httpFetch: UsageHTTPFetch, now: () -> Date) async throws -> AccountInfo? {
        if auth.realUserID == nil || (auth.userEmail == nil && auth.userName == nil && auth.subUserName == nil) {
            let identity = try await matrix(code: code, path: "/v1/api/user/info", payload: nil,
                                            auth: &auth, httpFetch: httpFetch, now: now)
            let data = identity["data"] ?? identity
            let user = data["userInfo"] ?? data["user_info"]
            auth.realUserID = clean(user?["realUserID"]?.string ?? user?["real_user_id"]?.string) ?? auth.realUserID
            auth.userEmail = auth.userEmail ?? firstField(user, ["userEmail", "email", "userMail", "user_email"])
            auth.userName = auth.userName ?? firstField(user, ["userName", "name", "user_name"])
            auth.subUserName = auth.subUserName ?? firstField(user, ["subUserName", "sub_user_name"])
        }
        guard auth.realUserID != nil else { throw UsageMapping.Failure.unavailable }

        let extra = try await matrix(code: code, path: "/matrix/api/v1/user/get_user_extra_info", payload: [:],
                                     auth: &auth, httpFetch: httpFetch, now: now)
        guard let personal = personalWorkspace(extra) else { return nil }
        let scopedBody = try await matrix(code: code, path: "/matrix/api/v1/commerce/get_membership_info",
                                          payload: ["workspace_id": personal.id],
                                          auth: &auth, httpFetch: httpFetch, now: now)
        let scoped = membership(scopedBody)

        // Mirrors mcode: any true wins over false; unknown stays unknown.
        var hasTokenPlan: Bool?
        if personal.hasTokenPlan == false || scoped.hasTokenPlan == false { hasTokenPlan = false }
        if personal.hasTokenPlan == true || scoped.hasTokenPlan == true { hasTokenPlan = true }
        let groupId = personal.groupId ?? scoped.groupId
        let plan = scoped.tier ?? personal.tier ?? scoped.subscriptionType ?? personal.subscriptionType
        guard hasTokenPlan == true, let groupId, !groupId.isEmpty else { return nil }

        let root = try await remains(code: code, token: auth.accessToken, groupId: groupId,
                                     httpFetch: httpFetch)
        let windows = quotaWindows(root, now: now())
        var info = AccountInfo(kind: "minimax", plan: bounded(plan), usage: windows, layout: .structuredStack)
        AccountIdentity.apply(to: &info, email: auth.userEmail, username: auth.subUserName ?? auth.userName, id: auth.realUserID)
        return info
    }

    // MARK: - Matrix & open platform HTTP

    private static func matrix(code: String, path: String, payload: [String: JSONValue]?,
                               auth: inout OAuthContext, httpFetch: UsageHTTPFetch,
                               now: () -> Date, timeZone: TimeZone = .current) async throws -> JSONValue {
        let origin = code == "en" ? "https://code.minimax.io" : "https://code.minimax.cn"
        let language = code == "en" ? "en" : "zh"
        let nowMs = Int64(now().timeIntervalSince1970 * 1000)
        let tzOffset = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000))
        let queryItems: [(String, String)] = [
            ("device_platform", "mcode"), ("biz_id", "3"), ("app_id", "3001"), ("version_code", "22201"),
            ("unix", String(nowMs)), ("timezone_offset", String(tzOffset)),
            ("sys_language", language), ("lang", language), ("device_id", "0"),
            ("os_name", "darwin"), ("browser_name", "mcode"),
            ("user_id", auth.realUserID ?? "0"), ("client", "mcode"),
        ]
        let query = queryItems.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        guard let url = URL(string: "\(origin)\(path)?\(query)") else { throw UsageMapping.Failure.unavailable }

        let bodyData: Data
        let bodyString: String
        if let payload {
            let data = try JSONValue.object(payload).serialized()
            bodyData = data
            bodyString = String(decoding: data, as: UTF8.self)
        } else {
            bodyData = Data()
            bodyString = ""
        }
        let second = nowMs / 1000
        let signBody = bodyString.isEmpty ? "{}" : bodyString
        let encodedPath = encodeURIComponent("\(url.path)?\(query)")
        let yy = md5("\(encodedPath)_\(signBody)\(md5(String(nowMs)))ooui")
        let signature = md5("\(second)I*7Cf%WZ#S&%1RlZJ&C2\(bodyString)")

        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = payload == nil ? "GET" : "POST"
        if payload != nil { request.httpBody = bodyData }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("MiniMaxCode", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(yy, forHTTPHeaderField: "yy")
        request.setValue(String(second), forHTTPHeaderField: "x-timestamp")
        request.setValue(signature, forHTTPHeaderField: "x-signature")

        let response: (statusCode: Int, data: Data)
        do { response = try await httpFetch(request) }
        catch { throw UsageMapping.Failure.unavailable }
        if response.statusCode == 401 || response.statusCode == 403 { throw AuthFailure.unauthorized }
        guard response.statusCode == 200, response.data.count <= 2 << 20,
              let root = try? JSONValue.parse(response.data), root.object != nil else {
            throw UsageMapping.Failure.unavailable
        }
        if let code = root["statusInfo"]?["code"]?.int, code != 0 {
            if code == 1_000_048 { throw AuthFailure.unauthorized }
            throw UsageMapping.Failure.unavailable
        }
        if let code = root["base_resp"]?["status_code"]?.int, code != 0 {
            if code == 1_000_048 { throw AuthFailure.unauthorized }
            throw UsageMapping.Failure.unavailable
        }
        return root
    }

    private static func remains(code: String, token: String, groupId: String,
                                httpFetch: UsageHTTPFetch) async throws -> JSONValue {
        let origin = code == "en" ? "https://platform.minimax.io" : "https://www.minimaxi.com"
        guard let url = URL(string: "\(origin)/v1/api/openplatform/coding_plan/remains?business=Agent&device_platform=mcode") else {
            throw UsageMapping.Failure.unavailable
        }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(groupId, forHTTPHeaderField: "X-Group-Id")
        request.setValue("MiniMaxCode", forHTTPHeaderField: "User-Agent")
        let response: (statusCode: Int, data: Data)
        do { response = try await httpFetch(request) }
        catch { throw UsageMapping.Failure.unavailable }
        if response.statusCode == 401 || response.statusCode == 403 { throw AuthFailure.unauthorized }
        guard response.statusCode == 200, response.data.count <= 2 << 20,
              let root = try? JSONValue.parse(response.data), root.object != nil else {
            throw UsageMapping.Failure.unavailable
        }
        if let code = root["base_resp"]?["status_code"]?.int, code != 0 {
            if code == 1_000_048 { throw AuthFailure.unauthorized }
            throw UsageMapping.Failure.unavailable
        }
        return root
    }

    // MARK: - Response projection

    private static func personalWorkspace(_ body: JSONValue) -> PersonalWorkspace? {
        let data = body["data"]
        let rows = body["workspaces"]?.array ?? data?["workspaces"]?.array ?? []
        for item in rows where item["workspace_type"]?.int == 0 {
            if let id = workspaceID(item["workspace_id"]) {
                let m = membership(item)
                return PersonalWorkspace(id: id, hasTokenPlan: m.hasTokenPlan, groupId: m.groupId,
                                         tier: m.tier, subscriptionType: m.subscriptionType)
            }
        }
        return nil
    }

    private static func workspaceID(_ value: JSONValue?) -> JSONValue? {
        switch value {
        case .int(let n) where n >= 0: return value
        case .double(let n) where n.isFinite && n >= 0: return value
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : .string(trimmed)
        default: return nil
        }
    }

    private static func membership(_ value: JSONValue) -> (hasTokenPlan: Bool?, groupId: String?, tier: String?, subscriptionType: String?) {
        let data = value["data"] ?? value
        return (value["has_token_plan"]?.bool ?? data["has_token_plan"]?.bool,
                clean(value["op_group_id"]?.idString ?? data["op_group_id"]?.idString),
                clean(value["token_plan_tier"]?.string ?? data["token_plan_tier"]?.string),
                clean(value["subscription_type"]?.string ?? data["subscription_type"]?.string))
    }

    private static func quotaWindows(_ root: JSONValue, now: Date) -> [AccountInfo.UsageWindow] {
        let data = root["data"] ?? root
        guard let rows = data["model_remains"]?.array,
              let general = rows.first(where: { $0["model_name"]?.string?.lowercased() == "general" }) else {
            return []
        }
        var windows: [AccountInfo.UsageWindow] = []
        if general["current_interval_status"]?.int != 3,
           let remaining = remainingPercent(general, prefix: "current_interval") {
            let reset = durationReset(general["remains_time"], now: now) ?? epochDate(general["end_time"])
            windows.append(.init(usedPercent: min(100, max(0, 100 - remaining)), windowMinutes: 300, resetsAt: reset))
        }
        let weeklyStatus = general["current_weekly_status"]?.int
        if weeklyStatus != 3, weeklyStatus == nil || weeklyStatus == 1 || weeklyStatus == 2,
           let remaining = remainingPercent(general, prefix: "current_weekly") {
            let reset = durationReset(general["weekly_remains_time"], now: now) ?? epochDate(general["weekly_end_time"])
            windows.append(.init(usedPercent: min(100, max(0, 100 - remaining)), windowMinutes: 10080, resetsAt: reset))
        }
        return windows
    }

    private static func remainingPercent(_ row: JSONValue, prefix: String) -> Double? {
        if let explicit = number(row["\(prefix)_remaining_percent"]), explicit >= 0, explicit <= 100 {
            return explicit
        }
        // Legacy remains protocol: usage_count is the remaining count.
        let total = number(row["\(prefix)_total_count"])
        let remaining = number(row["\(prefix)_usage_count"])
        guard let total, total > 0, let remaining else { return nil }
        return min(100, max(0, remaining / total * 100))
    }

    private static func durationReset(_ value: JSONValue?, now: Date) -> Date? {
        guard let ms = number(value), ms >= 0 else { return nil }
        return now.addingTimeInterval(ms / 1000)
    }

    private static func epochDate(_ value: JSONValue?) -> Date? {
        if let date = UsageMapping.epochMillis(value) { return date }
        if let date = UsageMapping.date(value) { return date }
        return nil
    }

    private static func firstField(_ value: JSONValue?, _ keys: [String]) -> String? {
        for key in keys {
            if let found = clean(value?[key]?.string) { return found }
        }
        return nil
    }

    private static func clean(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func bounded(_ value: String?) -> String? {
        guard let value else { return nil }
        return String(value.prefix(128))
    }

    private static func number(_ value: JSONValue?) -> Double? {
        switch value {
        case .int(let n): return Double(n)
        case .double(let n) where n.isFinite: return n
        case .string(let s): return Double(s)
        default: return nil
        }
    }

    private static func md5(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Base64URL(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// JS `encodeURIComponent` leaves exactly these characters unescaped.
    private static func encodeURIComponent(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}
