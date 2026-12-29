import Foundation
import VeilEngine

/// The selector is the authority on eligibility, ordering and names. The CLI
/// stores pricing lines and load support separately from its ACP response.
enum WorkBuddyCatalog {
    static func isZeroPrice(_ credits: JSONValue?) -> Bool {
        if credits?.int == 0 { return true }
        guard let text = credits?.string?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return text.wholeMatch(of: /[xX×]?0+(?:\.0+)?[xX×]?(?: credits?)?/) != nil
    }

    static func snapshot(environment: [String: String]) -> ACPExtensions.CatalogSnapshot {
        let home = try? IsolatedStorage.verifiedHome(in: environment)
        guard let home, environment["VEIL_AGENT_INSTANCE"] != nil,
              environment["CODEBUDDY_CONFIG_DIR"] == home.appendingPathComponent(".codebuddy").path else {
            return { normalize($0, features: nil) }
        }
        let region = environment["CODEBUDDY_INTERNET_ENVIRONMENT"]
        let standardEndpoint = environment["CODEBUDDY_BASE_URL"] == nil && environment["ACC_PRODUCT_CONFIG_PATH"] == nil
        return { models in
            // CodeBuddy Code 2.x local_storage keys for the resolved feature
            // switches and cloud_product_config_cache_v2, respectively.
            let features = read("4348632e75ae0692960c04ccaf0a17df", home: home)
            var result = normalize(models, features: features)
            guard standardEndpoint, region == nil || region == "internal",
                  features?["productFeatures"]?["ModelBusyStatus"] == true,
                  let entries = read("21caf7919e993ca71d2c4f280574d575", home: home)?.array,
                  let product = entries.max(by: { ($0["storedAt"]?.int ?? 0) < ($1["storedAt"]?.int ?? 0) })?["data"],
                  product["productFeatures"]?["ModelBusyStatus"] == true,
                  region == "internal" || product["links"]?["helpLink"]?.string.flatMap({ URL(string: $0)?.host }) == "copilot.tencent.com",
                  let agent = product["agents"]?.array?.first(where: { $0["name"] == "cli" }),
                  let ids = agent["models"]?.array?.compactMap(\.string) else { return result }
            // Never send a workspace model, a custom provider, or the contents
            // of the CLI's general model registry to the public load endpoint.
            let published = Set(ids)
            for i in result.indices where published.contains(result[i].id) && !result[i].id.hasPrefix("custom-") {
                result[i].reportsLoad = true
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
            if features?["productFeatures"]?["ModelFreeQuota"] == true { result[index].freeAccess = .limited }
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

    static func load(_ ids: [String], fetch: UsageHTTPFetch = UsageHTTP.live) async -> [String: String] {
        var levels: [String: String] = [:]
        for start in stride(from: 0, to: ids.count, by: 50) {
            guard !Task.isCancelled else { return [:] }
            let batch = Array(ids[start..<min(start + 50, ids.count)])
            var request = URLRequest(url: URL(string: "https://copilot.tencent.com/v2/chat/busy")!, timeoutInterval: 5)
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
