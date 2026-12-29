import Foundation
import VeilEngine
import VeilProtocol

private typealias Route = CustomModelProvider.Route

private extension CustomModelProvider {
    /// Only the entered addresses and built-in, same-product paths can receive a key.
    /// Neither the model catalog nor client-supplied supported APIs add routes.
    func candidates(shared: Bool, preferBearer: Bool) throws -> [Route] {
        if explicitEndpoints { return routes }
        let baseURL = connectionBaseURL
        let plan = CodingPlanPreset.all.first {
            $0.completions == baseURL || $0.responses == baseURL ||
                $0.messages == baseURL || $0.messages.map { $0 + "/v1" } == baseURL
        }
        let messages = AnthropicEndpoint.presets.first {
            if let plan { return $0.slug == plan.slug }
            return $0.completions == baseURL || $0.baseURL == baseURL || $0.baseURL + "/v1" == baseURL
        }
        let chat = plan?.completions ?? messages?.completions ?? baseURL
        var routes: [Route] = []
        if messages == nil || messages?.completions != nil {
            routes.append(Route(api: VPCustomModelProvider.completionsAPI, baseURL: chat))
            if let responses = plan == nil ? chat : plan?.responses {
                routes.append(Route(api: VPCustomModelProvider.responsesAPI, baseURL: responses))
            }
            if api == VPCustomModelProvider.responsesAPI { routes.reverse() }
        }
        // Keep legacy private providers on OpenAI protocols. Only an opted-in
        // preset with a known Messages path may add it for a declared model.
        let declaredMessages = messages != nil && (modelAPIOverrides.values.contains(VPCustomModelProvider.messagesAPI) ||
            modelAPIs.contains { id, apis in modelAPIOverrides[id] == nil && apis.contains(VPCustomModelProvider.messagesAPI) })
        if (shared || declaredMessages) && !skipCertificateVerification && (plan == nil || plan?.messages != nil) {
            let base = try ModelProviderBinding.normalized(messages?.baseURL ?? baseURL, messages: true)
            routes.append(Route(api: VPCustomModelProvider.messagesAPI, baseURL: base.absoluteString,
                                anthropicBearer: messages?.bearer ?? preferBearer))
        }
        return routes
    }

    func using(_ route: Route) -> Self {
        var result = self
        result.api = route.api
        result.discoveryBaseURL = route.baseURL == connectionBaseURL ? nil : connectionBaseURL
        result.baseURL = route.baseURL
        result.anthropicBearer = route.anthropicBearer
        result.alternateRoutes = []
        return result
    }
}

private extension Route {
    var authenticationOptions: [Self] {
        guard api == VPCustomModelProvider.messagesAPI else { return [self] }
        return [self, Self(api: api, baseURL: baseURL, anthropicBearer: !anthropicBearer)]
    }
}

extension ModelProviderBinding {
    /// Manual entries are exhaustive. Do not expand them through the preset table,
    /// even when one of their URLs happens to match a preset.
    package static func explicitConfiguration(_ input: CustomModelProvider, addresses: [String: String],
                                              shared _: Bool) throws -> CustomModelProvider {
        let apis = VPCustomModelProvider.providerAPIs
        guard addresses.keys.allSatisfy(apis.contains) else { throw invalid("api") }
        var routes = try apis.compactMap { api -> Route? in
            guard let address = addresses[api]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !address.isEmpty else { return nil }
            let messages = api == VPCustomModelProvider.messagesAPI
            do {
                guard !messages || !input.skipCertificateVerification else { throw invalid("api") }
                let path = try normalized(address).path
                for (other, suffix) in zip(apis, ["/chat/completions", "/responses", "/messages"])
                    where other != api && path.hasSuffix(suffix) { throw invalid("base_url") }
                let url = try normalized(address, messages: messages, automatic: true)
                guard !input.skipCertificateVerification || url.scheme == "https" else { throw invalid("base_url") }
                let preset = messages ? AnthropicEndpoint.presets.first { $0.baseURL + "/v1" == url.absoluteString } : nil
                return Route(api: api, baseURL: url.absoluteString,
                             anthropicBearer: messages && (preset?.bearer ?? input.anthropicBearer))
            } catch var error as DomainError {
                error.args["api"] = api
                throw error
            }
        }
        guard !routes.isEmpty else { throw invalid("base_url") }
        if input.api == VPCustomModelProvider.responsesAPI,
           let index = routes.firstIndex(where: { $0.api == input.api }) { routes.swapAt(0, index) }
        let first = routes.removeFirst()
        var result = input
        result.api = first.api
        result.baseURL = first.baseURL
        result.anthropicBearer = first.anthropicBearer
        result.explicitEndpoints = true
        result.alternateRoutes = routes
        return result
    }

    /// Discovery is read-only. Chat and Responses normally share one GET.
    /// A successful catalog does not certify any inference protocol.
    package static func discoverCatalog(id: String, config: CustomModelProvider, key: String, driver: String?,
                                        shared: Bool, preferBearer: Bool, fetch: UsageHTTPFetch? = nil) async throws -> Self {
        var requested = Set<String>()
        var failure: DomainError?
        for route in try config.candidates(shared: shared, preferBearer: preferBearer) {
            if route.api != VPCustomModelProvider.messagesAPI, !requested.insert(route.baseURL).inserted { continue }
            for option in route.authenticationOptions {
                try Task.checkCancellation()
                do {
                    let result = try await prepare(id: id, config: config.using(option), key: key,
                                                   manualOnly: false, driver: driver, fetch: fetch)
                    var catalog = config
                    catalog.modelAPIs = result.config.modelAPIs
                    return Self(id: id, config: catalog, modelIDs: result.modelIDs, usesKey: result.usesKey)
                } catch let error as DomainError {
                    guard error.code == VPErrorCode.providerModelUnavailable else { throw error }
                    if error.args["reason"] == "network" {
                        if config.explicitEndpoints { failure = error; break }
                        throw error
                    }
                    if failure == nil || error.args["reason"] == "auth" { failure = error }
                }
            }
        }
        throw failure ?? invalid("api")
    }

    package static let maxProbeModels = 4

    /// Prefer explicit matches to models with no metadata. Do not try
    /// incompatible IDs or multiply paid probes by the size of the catalog.
    func probeModels(for api: String, limit: Int = Self.maxProbeModels) -> [String] {
        let explicit = modelIDs.filter { config.apis(for: $0)?.contains(api) == true }
        let unknown = modelIDs.filter { config.apis(for: $0) == nil }
        return Array((explicit + unknown).prefix(limit))
    }

    func probeModel(for api: String) -> String? {
        probeModels(for: api, limit: 1).first
    }

    private func verify(_ route: Route, key: String, driver: String?, fetch: UsageHTTPFetch?) async throws -> Route {
        var failure = Self.invalid("api")
        for option in route.authenticationOptions {
            try Task.checkCancellation()
            let candidate = Self(id: id, config: config.using(option), modelIDs: modelIDs, usesKey: usesKey)
            do {
                try await candidate.verifyConnection(key: key, driver: driver, probeLocal: true, fetch: fetch)
                return option
            } catch let error as DomainError {
                // Retry a different header only after rejection, never on
                // timeout or after a successful but incompatible stream.
                guard ["auth", "verification_failed"].contains(error.args["reason"]) else { throw error }
                failure = error
            }
        }
        throw failure
    }

    /// Keep one verified route per API in deterministic order, independent of
    /// which request finishes first. All routes share one key and reviewed catalog.
    package func detectingAPIs(key: String, shared: Bool, driver: String? = nil, required: String = "", preferBearer: Bool = false,
                               fetch: UsageHTTPFetch? = nil) async throws -> Self {
        let candidates = try config.candidates(shared: shared, preferBearer: preferBearer)
        let routes = candidates.filter { probeModel(for: $0.api) != nil }
        var mandatory = Set(config.modelAPIOverrides.values)
        if !required.isEmpty { mandatory.insert(required) }
        if config.explicitEndpoints { mandatory.formUnion(candidates.map(\.api)) }
        if let missing = mandatory.subtracting(routes.map(\.api)).sorted().first {
            var error = Self.incompatibleAPI
            error.args["api"] = missing
            throw error
        }
        guard !routes.isEmpty else { throw Self.incompatibleAPI }
        let results = try await withThrowingTaskGroup(of: (String, Result<Route, DomainError>).self) { group in
            for route in routes {
                group.addTask {
                    try Task.checkCancellation()
                    if route.api == VPCustomModelProvider.messagesAPI,
                       modelIDs.contains(where: { id in
                           (id == "default" || id.hasPrefix("-")) && (config.apis(for: id)?.contains(route.api) ?? true)
                       }) {
                        return (route.api, .failure(Self.invalid("manual_models")))
                    }
                    do {
                        return (route.api, .success(try await verify(route, key: key, driver: driver, fetch: fetch)))
                    } catch let error as DomainError {
                        return (route.api, .failure(error))
                    }
                }
            }
            var results: [String: Result<Route, DomainError>] = [:]
            for try await (api, result) in group { results[api] = result }
            try Task.checkCancellation()
            return results
        }
        // All probes have finished. Do not silently drop a failed manual endpoint
        // or change the saved provider when another address happened to succeed.
        for route in routes where mandatory.contains(route.api) {
            if case .failure(var error) = results[route.api] {
                error.args["api"] = route.api
                throw error
            }
        }
        let verified = routes.compactMap { try? results[$0.api]?.get() }
        guard let first = verified.first else {
            let errors = routes.compactMap { route -> DomainError? in
                if case .failure(let error) = results[route.api] { return error }
                return nil
            }
            throw errors.first { ["auth", "verification_limit", "verification_network"].contains($0.args["reason"]) }
                ?? errors.first ?? Self.invalid("api")
        }
        var selected = config.using(first)
        selected.automaticRoutes = !config.explicitEndpoints
        selected.alternateRoutes = Array(verified.dropFirst())
        return Self(id: id, config: selected, modelIDs: modelIDs, usesKey: usesKey)
    }

    /// A native CLI's default model may require a different protocol from
    /// the first preset URL. Verify up to maxProbeModels advertised models.
    func verifyNativeCatalog(key: String, models: [String], driver: String, fetch: UsageHTTPFetch?) async throws {
        let routes = try config.candidates(shared: true, preferBearer: false)
        let candidates = Array(Self.unique(models).compactMap { id -> (String, Route)? in
            guard let apis = config.apis(for: id), let route = routes.first(where: { apis.contains($0.api) }) else { return nil }
            return (id, route)
        }.prefix(Self.maxProbeModels))
        guard !candidates.isEmpty else { throw Self.incompatibleAPI }
        var failures: [DomainError] = []
        for (id, route) in candidates {
            try Task.checkCancellation()
            let candidate = Self(id: self.id, config: config, modelIDs: [id], usesKey: usesKey)
            do {
                _ = try await candidate.verify(route, key: key, driver: driver, fetch: fetch)
                return
            } catch let error as DomainError {
                guard ["verification_limit", "verification_failed"].contains(error.args["reason"]) else { throw error }
                failures.append(error)
            }
        }
        var chosen = failures.first { $0.args["reason"] == "verification_limit" } ?? failures[0]
        if failures.count > 1 { chosen.args["attempted"] = String(failures.count) }
        throw chosen
    }

    private static var incompatibleAPI: DomainError {
        DomainError(VPErrorCode.providerUnsupported, ["reason": "incompatible_api"])
    }

    /// A single-protocol agent gets all matching models. Other agents choose
    /// one verified route per model, with the saved default taking precedence.
    private func route(for model: String, required: String? = nil) -> Route? {
        let declared = config.apis(for: model)
        return config.routes.first { route in
            if let required, required != route.api { return false }
            if let declared { return declared.contains(route.api) }
            return required != nil || config.manualOnly || route.api != VPCustomModelProvider.messagesAPI
        }
    }

    private func restricted(to ids: [String], config: CustomModelProvider) -> Self {
        let allowed = Set(ids)
        var subset = config
        subset.manualModelIDs = config.manualModelIDs.filter(allowed.contains)
        subset.models = config.models.filter { allowed.contains($0.id) }
        subset.modelAPIs = config.modelAPIs.filter { allowed.contains($0.key) }
        subset.modelAPIOverrides = config.modelAPIOverrides.filter { allowed.contains($0.key) }
        return Self(id: id, config: subset, modelIDs: ids, usesKey: usesKey)
    }

    package func forBinding(_ api: String?) throws -> Self {
        guard api == nil || !config.skipCertificateVerification else { throw Self.incompatibleAPI }
        let ids = modelIDs.filter { route(for: $0, required: api) != nil }
        guard !ids.isEmpty else { throw Self.incompatibleAPI }
        if let api, let route = config.routes.first(where: { $0.api == api }) {
            return restricted(to: ids, config: config.using(route))
        }
        return ids == modelIDs ? self : restricted(to: ids, config: config)
    }

    /// Only for multi-protocol adapters. IDs stay unique even when the
    /// provider advertises multiple protocols for the same model.
    var runtimeGroups: [Self] {
        let byAPI = Dictionary(grouping: modelIDs) { route(for: $0)?.api }
        return config.routes.compactMap { route in
            guard let ids = byAPI[route.api] else { return nil }
            return restricted(to: ids, config: config.using(route))
        }
    }
}
