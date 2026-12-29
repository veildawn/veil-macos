import Foundation
import VeilEngine

/// ACP supplies model choices and prices. The CLI stores membership rules,
/// free/paid routing pairs and load support in its product configuration.
enum WorkBuddyCatalog {
    /// ACP has used both "x0.29 credits" and "0.29x". Reject descriptions,
    /// ranges and prices with currency units instead of extracting a number.
    static func creditMultiplier(_ credits: JSONValue?) -> Double? {
        if let number = UsageMapping.number(credits) { return number }
        guard let text = credits?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              let match = text.wholeMatch(of: /([xX×])?([0-9]+(?:\.[0-9]+)?)([xX×])?(?: credits?)?/),
              match.1 == nil || match.3 == nil,
              let value = Double(match.2), value.isFinite else { return nil }
        return value
    }

    enum Membership: Int {
        case free = 1, standard, advanced, flagship

        init?(_ value: String?) {
            switch value?.lowercased() {
            case "free", "youth", "trial", "free plan": self = .free
            case "standard", "standard-tier", "pro", "pro plan", "pro plan subscription": self = .standard
            case "advanced": self = .advanced
            case "flagship": self = .flagship
            default: return nil
            }
        }
    }

    // A tier applies to all of its model IDs. Only the highest-priority
    // rule for each ID wins, with the first rule breaking ties.
    static func eligible(_ models: [ModelInfo], rules: JSONValue?, membership: Membership) -> [ModelInfo] {
        var tiers: [String: JSONValue] = [:]
        for rule in rules?.array ?? [] where rule["id"]?.string != nil {
            for id in rule["modelIds"]?.array?.compactMap(\.string) ?? [] {
                if let prior = tiers[id], (prior["priority"]?.int ?? 0) >= (rule["priority"]?.int ?? 0) { continue }
                tiers[id] = rule
            }
        }
        var result = models.filter { model in
            guard !model.id.hasPrefix("custom-"), let rule = tiers[model.id],
                  rule["enabled"] != false, rule["accessMode"] == "paywall",
                  let required = Membership(rule["requiredUserType"]?.string) ?? Membership(rule["tier"]?.string) else { return true }
            return membership.rawValue >= required.rawValue
        }
        if !result.isEmpty, models.contains(where: \.isDefault), !result.contains(where: \.isDefault) {
            result[0].isDefault = true
        }
        return result
    }

    static func snapshot(environment: [String: String], membership: Membership? = nil) -> ACPExtensions.CatalogSnapshot {
        let home = try? IsolatedStorage.verifiedHome(in: environment)
        guard let home, environment["VEIL_AGENT_INSTANCE"] != nil,
              environment["CODEBUDDY_CONFIG_DIR"] == home.appendingPathComponent(".codebuddy").path else {
            return { normalize($0, features: nil) }
        }
        let region = environment["CODEBUDDY_INTERNET_ENVIRONMENT"]
        let standardEndpoint = environment["CODEBUDDY_BASE_URL"] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("ACC_PRODUCT_CONFIG") })
        return { models in
            // CodeBuddy Code 2.x local_storage keys for the resolved feature
            // switches and cloud_product_config_cache_v2, respectively.
            let features = read("4348632e75ae0692960c04ccaf0a17df", home: home)
            guard standardEndpoint, features != nil || membership != nil,
                  let entries = read("21caf7919e993ca71d2c4f280574d575", home: home)?.array,
                  let product = entries.max(by: { ($0["storedAt"]?.int ?? 0) < ($1["storedAt"]?.int ?? 0) })?["data"],
                  let agent = product["agents"]?.array?.first(where: { $0["name"] == "cli" }),
                  let ids = agent["models"]?.array?.compactMap(\.string) else {
                return normalize(models, features: features)
            }
            // The international CLI can publish a selector before it has
            // written the resolved line table. Use the cloud table in that gap.
            let hasLines = features?["productFeaturesConfig"]?["ModelRateLimitCap"]?["lines"]?.array != nil
            var result = normalize(models, features: membership != nil && !hasLines ? product : features)
            if let membership {
                result = eligible(result, rules: product["modelTiers"], membership: membership)
            }
            let offPeak = offPeakModels(product["modelPromotions"], at: .now)
            let mainland = region == "internal" || (region == nil &&
                product["links"]?["helpLink"]?.string.flatMap { URL(string: $0)?.host } == "copilot.tencent.com")
            let localBusy = features?["productFeatures"]?["ModelBusyStatus"]
            let cloudBusy = product["productFeatures"]?["ModelBusyStatus"]
            // International catalogs omit this switch even when /chat/busy
            // is available. Respect an explicit opt-out on either side.
            let reportsLoad = membership != nil
                ? localBusy != false && cloudBusy != false
                : mainland && localBusy == true && cloudBusy == true
            // Never send a workspace model, a custom provider, or the contents
            // of the CLI's general model registry to the public load endpoint.
            let published = Set(ids)
            for i in result.indices where published.contains(result[i].id) && !result[i].id.hasPrefix("custom-") {
                if reportsLoad {
                    result[i].reportsLoad = true
                    if membership != nil { result[i].loadRegion = .international }
                }
                if offPeak.contains(result[i].id) { result[i].offPeakDiscount = true }
            }
            return result
        }
    }

    private static func read(_ key: String, home: URL) -> JSONValue? {
        let file = home.appendingPathComponent(".codebuddy/local_storage/entry_\(key).info")
        do {
            try IsolatedStorage.verifyAncestors(file, inside: home, isolated: true)
            guard let data = try IsolatedStorage.readRegularFile(file, maxBytes: 4 << 20) else { return nil }
            return try JSONValue.parse(data)
        } catch { return nil }
    }

    static func normalize(_ models: [ModelInfo], features: JSONValue?) -> [ModelInfo] {
        var result = models
        let lines = features?["productFeaturesConfig"]?["ModelRateLimitCap"]?["lines"]?.array ?? []
        for line in lines {
            guard let free = line["freeId"]?.string, let paid = line["paidId"]?.string, free != paid,
                  let index = result.firstIndex(where: { $0.id == free && !$0.id.hasPrefix("custom-") }) else { continue }
            if let name = line["displayName"]?.string, !name.isEmpty { result[index].displayName = name }
            if features?["productFeatures"]?["ModelFreeQuota"] == true {
                result[index].freeAccess = .limited
                result[index].creditMultiplier = 0
            }
            if let other = result.firstIndex(where: { $0.id == paid && !$0.id.hasPrefix("custom-") }) {
                if result[other].isDefault { result[index].isDefault = true }
                result.remove(at: other)
            }
        }
        // Some CLI versions omit the line table. A same-name "-paid"
        // sibling identifies a route, but isn't evidence of free access.
        // The older "-x" suffix is only meaningful beside a zero price.
        for model in models where !model.id.hasPrefix("custom-") {
            guard let name = model.displayName, !name.isEmpty,
                  result.contains(where: { $0.id == model.id }),
                  let paid = result.firstIndex(where: {
                      $0.displayName == name && ($0.id == model.id + "-paid" || (model.freeAccess == .free && $0.id == model.id + "-x"))
                  }) else { continue }
            if result.remove(at: paid).isDefault, let index = result.firstIndex(where: { $0.id == model.id }) {
                result[index].isDefault = true
            }
        }
        return result
    }

    /// The badge advertises a pricing window, not a discount on every turn.
    /// The selector continues to quote the regular multiplier during the campaign.
    static func offPeakModels(_ promotions: JSONValue?, at now: Date) -> Set<String> {
        var ids = Set<String>()
        for row in promotions?.array ?? [] {
            guard row["enabled"] == true, row["kind"] == "discount",
                  let badge = row["badge"], badge["label"] == "错峰使用" || badge["label"] == "错峰优惠",
                  row["matchers"]?.array?.isEmpty != false,
                  let models = row["modelIds"]?.array else { continue }
            if let schedule = row["schedule"], !active(schedule, at: now) { continue }
            ids.formUnion(models.compactMap(\.string))
        }
        return ids
    }

    private static func active(_ schedule: JSONValue, at now: Date) -> Bool {
        if let from = schedule["validFrom"] {
            guard let start = UsageMapping.date(from), now >= start else { return false }
        }
        if let until = schedule["validUntil"] {
            guard let end = UsageMapping.date(until), now < end else { return false }
        }
        guard let daily = schedule["daily"] else { return true }
        guard let zone = schedule["timezone"]?.string.flatMap(TimeZone.init(identifier:)) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let current = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        func minute(_ value: JSONValue?) -> Int? {
            guard let time = value?.string?.wholeMatch(of: /([0-9]{1,2}):([0-9]{2})/),
                  let hour = Int(time.1), hour < 24, let minute = Int(time.2), minute < 60 else { return nil }
            return hour * 60 + minute
        }
        return daily.array?.contains { window in
            guard let start = minute(window["start"]), let end = minute(window["end"]) else { return false }
            return start <= end ? (start...end).contains(current) : current >= start || current <= end
        } == true
    }

    static func load(_ ids: [String], region: ModelInfo.LoadRegion = .mainland, fetch: UsageHTTPFetch = UsageHTTP.live) async -> [String: String] {
        let origin = region == .international ? "www.workbuddy.ai" : "copilot.tencent.com"
        var levels: [String: String] = [:]
        for start in stride(from: 0, to: ids.count, by: 50) {
            guard !Task.isCancelled else { return [:] }
            let batch = Array(ids[start..<min(start + 50, ids.count)])
            var request = URLRequest(url: URL(string: "https://\(origin)/v2/chat/busy")!, timeoutInterval: 5)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(["models": batch])
            guard let response = try? await fetch(request), response.statusCode == 200,
                  let body = try? JSONValue.parse(response.data), body["code"] == 0,
                  let rows = body["data"]?.array else { continue }
            for row in rows {
                guard let id = row["model"]?.string, batch.contains(id),
                      let level = row["busy_level"]?.string else { continue }
                switch level {
                case "busy", "congested", "unavailable": levels[id] = level
                case "queued", "queueing": levels[id] = "queued"
                default: break
                }
            }
        }
        return levels
    }
}
