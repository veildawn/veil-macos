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
    private static let scope = "agent.default"
    private static let audience = "agent-backend"
    private static let apiKeyEnv = "MCODE_PROVIDER_API_KEY"

    private enum AuthFailure: Error { case unauthorized }

    private struct OAuthContext {
        var accessToken: String
        var refreshToken: String?
        var realUserID: String?
        var userEmail: String?
        var userName: String?
        var subUserName: String?
    }

    private struct StoredFile {
        var url: URL
        var payload: JSONValue
        var key: String
        var record: JSONValue
        var localURL: URL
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
        try FileManager.default.createDirectory(at: prefsDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try IsolatedStorage.verifyAncestors(prefsDir, inside: dir.home, isolated: dir.isolated)
        let file = prefsDir.appendingPathComponent("mcode-region.json")
        var regions: [String: JSONValue] = [:]
        if let data = try IsolatedStorage.readRegularFile(file),
           let existing = try? JSONValue.parse(data)["regions"]?.object {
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

    // MARK: - API key verification (save-time, read-only)

    private enum KeyProbe { case valid, rejected, unreachable }

    static func prepareAPIKey(_ key: String, context: ProbeContext,
                              httpFetch: UsageHTTPFetch = UsageHTTP.live) async throws {
        guard !key.isEmpty, key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "api_key"])
        }
        let first = preferredRegionCode(environment: context.environment)
        let order = [first, first == "en" ? "cn" : "en"]
        var sawRejected = false
        var sawUnreachable = false
        for code in order {
            switch await probeKey(key, code: code, httpFetch: httpFetch) {
            case .valid:
                try savePreferredRegion(code, environment: context.environment)
                return
            case .rejected: sawRejected = true
            case .unreachable: sawUnreachable = true
            }
        }
        if sawRejected || !sawUnreachable {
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
            if response.statusCode == 200, response.data.count <= 1 << 20 {
                if let root = try? JSONValue.parse(response.data) {
                    if let code = root["base_resp"]?["status_code"]?.int, code != 0 { return .rejected }
                    if root["error"] != nil, root["error"] != .null { return .rejected }
                }
                return .valid
            }
            if response.statusCode == 401 || response.statusCode == 403 { return .rejected }
            if index == 0 { continue }
        }
        return .unreachable
    }

    // MARK: - Subscription quota

    static func fetch(_ context: ProbeContext, httpFetch: @escaping UsageHTTPFetch = UsageHTTP.live,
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
        let oauth = try readOAuth(dir: dir, code: code)
        guard let initialToken = oauth.accessToken, !initialToken.isEmpty else {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": "minimax"])
        }

        var auth = OAuthContext(accessToken: initialToken, refreshToken: oauth.refreshToken,
                                realUserID: oauth.realUserID, userEmail: oauth.userEmail,
                                userName: oauth.userName, subUserName: oauth.subUserName)
        do {
            return try await fetchTokenPlan(code: code, auth: &auth, environment: context.environment,
                                           httpFetch: httpFetch, now: now)
        } catch AuthFailure.unauthorized {
            guard let refreshToken = oauth.refreshToken, !refreshToken.isEmpty, let stored = oauth.stored else {
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": "minimax"])
            }
            do {
                let refreshed = try await Self.refreshToken(code: code, refreshToken: refreshToken,
                                                       stored: stored, staleToken: auth.accessToken,
                                                       httpFetch: httpFetch, now: now)
                auth.accessToken = refreshed
                return try await fetchTokenPlan(code: code, auth: &auth, environment: context.environment,
                                               httpFetch: httpFetch, now: now)
            } catch AuthFailure.unauthorized {
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": "minimax"])
            } catch is ProviderFailure {
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": "minimax"])
            } catch {
                throw UsageMapping.Failure.unavailable
            }
        } catch let error as ProviderFailure {
            throw error
        } catch {
            throw UsageMapping.Failure.unavailable
        }
    }

    private struct OAuthRead {
        var accessToken: String?
        var refreshToken: String?
        var realUserID: String?
        var userEmail: String?
        var userName: String?
        var subUserName: String?
        var stored: StoredFile?
    }

    private static func readOAuth(dir: (data: URL, home: URL, isolated: Bool), code: String) throws -> OAuthRead {
        var result = OAuthRead()
        let localURL = dir.data.appendingPathComponent("local-runtime.auth.json")
        try IsolatedStorage.verifyAncestors(localURL, inside: dir.home, isolated: dir.isolated)
        if let data = try IsolatedStorage.readRegularFile(localURL),
           let root = try? JSONValue.parse(data), root["version"]?.int == 1, let auth = root["auth"] {
            result.accessToken = clean(auth["accessToken"]?.string)
            result.realUserID = clean(auth["realUserID"]?.string)
            result.userEmail = clean(auth["userEmail"]?.string)
            result.userName = clean(auth["userName"]?.string)
            result.subUserName = clean(auth["subUserName"]?.string)
        }

        let fileURL = dir.data.appendingPathComponent("auth/prod/\(code)/\(clientID)/auth.json")
        try IsolatedStorage.verifyAncestors(fileURL, inside: dir.home, isolated: dir.isolated)
        guard let data = try IsolatedStorage.readRegularFile(fileURL),
              let payload = try? JSONValue.parse(data), payload["schemaVersion"]?.int == 1,
              let records = payload["records"]?.object, !records.isEmpty else {
            return result
        }
        let authHome = dir.data.appendingPathComponent("auth", isDirectory: true).path
        let accountHash = sha256Base64URL("\(authHome)\0\(clientID)")
        let service = "com.minimax.mcode.oauth.prod.\(code)"
        let exactKey = "\(service)\0\(accountHash)"
        let chosen: (String, JSONValue)?
        if let exact = records[exactKey], exact["clientId"]?.string == clientID {
            chosen = (exactKey, exact)
        } else {
            chosen = records.first { $0.value["clientId"]?.string == clientID }
        }
        guard let (key, record) = chosen, let fileAccess = clean(record["accessToken"]?.string) else { return result }
        result.stored = StoredFile(url: fileURL, payload: payload, key: key, record: record, localURL: localURL)
        if result.refreshToken == nil { result.refreshToken = clean(record["refreshToken"]?.string) }
        // Prefer the runtime's current lease; if the file store holds a strictly newer
        // unexpired lease than a known-expired snapshot, use the file store's token.
        let nowMs = Date().timeIntervalSince1970 * 1000
        let expiresAtMs = number(record["expiresAtMs"]) ?? 0
        if result.accessToken == nil || (result.accessToken == fileAccess && expiresAtMs <= nowMs + 60_000) {
            result.accessToken = fileAccess
        }
        if let claims = JWTClaims.decodePayload(from: fileAccess) {
            if result.userEmail == nil { result.userEmail = clean(claims["email"]?.string) }
            if result.realUserID == nil { result.realUserID = clean(claims["sub"]?.string ?? claims["user_id"]?.string) }
        }
        return result
    }

    private static func fetchTokenPlan(code: String, auth: inout OAuthContext,
                                       environment: [String: String],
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
        let origin = code == "en" ? "https://agent.minimax.io" : "https://agent.minimax.cn"
        let region = code == "en" ? "en" : "cn"
        let language = code == "en" ? "en" : "zh"
        let nowMs = Int64(now().timeIntervalSince1970 * 1000)
        let tzOffset = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000))
        let queryItems: [(String, String)] = [
            ("device_platform", "web"), ("biz_id", "3"), ("app_id", "3001"), ("version_code", "22201"),
            ("unix", String(nowMs)), ("timezone_offset", String(tzOffset)),
            ("sys_language", language), ("lang", language), ("device_id", "0"),
            ("user_id", auth.realUserID ?? "0"), ("client", "desktop"),
            ("region", region), ("is_desktop", "1"),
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
        guard let url = URL(string: "\(origin)/v1/api/openplatform/coding_plan/remains?business=Agent&device_platform=desktop") else {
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

    // MARK: - OAuth refresh (single-flight per credential file)

    private actor RefreshCoordinator {
        static let shared = RefreshCoordinator()
        private var inFlight: [String: Task<String, any Error>] = [:]

        func refresh(key: String, _ work: @escaping @Sendable () async throws -> String) async throws -> String {
            if let existing = inFlight[key] { return try await existing.value }
            let task = Task { try await work() }
            inFlight[key] = task
            defer { inFlight[key] = nil }
            return try await task.value
        }
    }

    private static func refreshToken(code: String, refreshToken: String, stored: StoredFile,
                                     staleToken: String, httpFetch: @escaping UsageHTTPFetch,
                                     now: @escaping @Sendable () -> Date) async throws -> String {
        let key = stored.url.standardizedFileURL.path + "|" + code
        return try await RefreshCoordinator.shared.refresh(key: key) {
            if let data = try? IsolatedStorage.readRegularFile(stored.url),
               let fresh = try? JSONValue.parse(data),
               let freshRecord = fresh["records"]?[stored.key],
               let diskToken = clean(freshRecord["accessToken"]?.string), diskToken != staleToken,
               (number(freshRecord["expiresAtMs"]) ?? 0) > now().timeIntervalSince1970 * 1000 + 60_000 {
                return diskToken
            }
            let host = code == "en" ? "account.minimax.io" : "account.minimax.cn"
            guard let url = URL(string: "https://\(host)/oauth2/token") else { throw UsageMapping.Failure.unavailable }
            let form = [
                "grant_type=refresh_token",
                "refresh_token=\(encodeForm(refreshToken))",
                "client_id=\(clientID)",
                "scope=\(encodeForm(scope))",
                "audience=\(audience)",
            ].joined(separator: "&")
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.httpMethod = "POST"
            request.httpBody = Data(form.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("MiniMaxCode", forHTTPHeaderField: "User-Agent")

            let response: (statusCode: Int, data: Data)
            do { response = try await httpFetch(request) }
            catch { throw UsageMapping.Failure.unavailable }
            guard response.statusCode == 200, response.data.count <= 512 << 10,
                  let body = try? JSONValue.parse(response.data), body["error"] == nil || body["error"] == .null else {
                if response.statusCode == 400 || response.statusCode == 401 || response.statusCode == 403 {
                    throw AuthFailure.unauthorized
                }
                throw UsageMapping.Failure.unavailable
            }
            guard let access = clean(body["access_token"]?.string),
                  let expiresIn = number(body["expires_in"]), expiresIn > 0 else {
                throw AuthFailure.unauthorized
            }
            if let tokenType = body["token_type"]?.string, tokenType.lowercased() != "bearer" {
                throw UsageMapping.Failure.unavailable
            }
            let nextRefresh = clean(body["refresh_token"]?.string) ?? refreshToken
            var record = stored.record.object ?? [:]
            record["accessToken"] = .string(access)
            record["refreshToken"] = .string(nextRefresh)
            record["tokenType"] = .string("Bearer")
            record["clientId"] = .string(clientID)
            record["scopes"] = record["scopes"] ?? .array([.string(scope)])
            record["audience"] = record["audience"] ?? .string(audience)
            record["schemaVersion"] = record["schemaVersion"] ?? 1
            record["expiresAtMs"] = .int(Int64(now().timeIntervalSince1970 * 1000 + expiresIn * 1000))
            record["generation"] = .int((record["generation"]?.int ?? 0) + 1)
            var records = stored.payload["records"]?.object ?? [:]
            records[stored.key] = .object(record)
            var payload = stored.payload.object ?? [:]
            payload["schemaVersion"] = 1
            payload["records"] = .object(records)
            try IsolatedStorage.writePrivateFile(try JSONValue.object(payload).serialized(), to: stored.url)

            if let data = try? IsolatedStorage.readRegularFile(stored.localURL),
               var local = try? JSONValue.parse(data).object,
               local["version"]?.int == 1, var inner = local["auth"]?.object {
                inner["accessToken"] = .string(access)
                local["auth"] = .object(inner)
                local["updatedAtMs"] = .int(Int64(now().timeIntervalSince1970 * 1000))
                try? IsolatedStorage.writePrivateFile(try JSONValue.object(local).serialized(), to: stored.localURL)
            }
            return access
        }
    }

    // MARK: - Response projection

    private static func personalWorkspace(_ body: JSONValue) -> PersonalWorkspace? {
        let data = body["data"] ?? body
        guard let rows = data["workspaces"]?.array else { return nil }
        for item in rows where item["workspace_type"]?.int == 0 {
            if let id = item["workspace_id"], !id.isNull {
                let m = membership(item)
                return PersonalWorkspace(id: id, hasTokenPlan: m.hasTokenPlan, groupId: m.groupId,
                                         tier: m.tier, subscriptionType: m.subscriptionType)
            }
        }
        return nil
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

    private static func encodeForm(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}
