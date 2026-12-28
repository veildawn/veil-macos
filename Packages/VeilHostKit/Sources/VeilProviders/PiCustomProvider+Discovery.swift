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
        if shared && !skipCertificateVerification && (plan == nil || plan?.messages != nil) {
            let base = try PiCustomProvider.normalized(messages?.baseURL ?? baseURL, messages: true)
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

extension PiCustomProvider {
    /// Manual entries are exhaustive. Do not expand them through the preset table,
    /// even when one of their URLs happens to match a preset.
    package static func explicitConfiguration(_ input: CustomModelProvider, addresses: [String: String],
                                              shared: Bool) throws -> CustomModelProvider {
        let apis = VPCustomModelProvider.providerAPIs
        guard addresses.keys.allSatisfy(apis.contains) else { throw invalid("api") }
        var routes = try apis.compactMap { api -> Route? in
            guard let address = addresses[api]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !address.isEmpty else { return nil }
            let messages = api == VPCustomModelProvider.messagesAPI
            do {
                guard !messages || shared && !input.skipCertificateVerification else { throw invalid("api") }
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
    package static func discoverCatalog(id: String, config: CustomModelProvider, key: String, driver: String,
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
                    return Self(id: id, config: config, modelIDs: result.modelIDs, usesKey: result.usesKey)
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

    /// Keep one verified route per API in deterministic order, independent of
    /// which request finishes first. All routes share one key and reviewed catalog.
    package func detectingAPIs(key: String, shared: Bool, required: String = "", preferBearer: Bool = false,
                               fetch: UsageHTTPFetch? = nil) async throws -> Self {
        let routes = try config.candidates(shared: shared, preferBearer: preferBearer)
        guard required.isEmpty || routes.contains(where: { $0.api == required }) else { throw Self.incompatibleAPI }
        let results = try await withThrowingTaskGroup(of: (String, Result<Route, DomainError>).self) { group in
            for route in routes {
                group.addTask {
                    try Task.checkCancellation()
                    if route.api == VPCustomModelProvider.messagesAPI,
                       modelIDs.contains(where: { $0 == "default" || $0.hasPrefix("-") }) {
                        return (route.api, .failure(Self.invalid("manual_models")))
                    }
                    var failure = Self.invalid("api")
                    for option in route.authenticationOptions {
                        try Task.checkCancellation()
                        let candidate = Self(id: id, config: config.using(option), modelIDs: modelIDs, usesKey: usesKey)
                        do {
                            try await candidate.verifyConnection(key: key, probeLocal: true, fetch: fetch)
                            return (route.api, .success(option))
                        } catch let error as DomainError {
                            failure = error
                            // Retry a different header only after a rejection. Do not
                            // repeat a successful but incompatible stream or a timeout.
                            if !["auth", "verification_failed"].contains(error.args["reason"]) { break }
                        }
                    }
                    return (route.api, .failure(failure))
                }
            }
            var results: [String: Result<Route, DomainError>] = [:]
            for try await (api, result) in group { results[api] = result }
            try Task.checkCancellation()
            return results
        }
        // All probes have finished. Do not silently drop a failed manual endpoint
        // or change the saved provider when another address happened to succeed.
        if config.explicitEndpoints {
            for route in routes {
                if case .failure(var error) = results[route.api] {
                    error.args["api"] = route.api
                    throw error
                }
            }
        }
        if !required.isEmpty { _ = try results[required]?.get() }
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
        selected.alternateRoutes = Array(verified.dropFirst())
        return Self(id: id, config: selected, modelIDs: modelIDs, usesKey: usesKey)
    }

    private static var incompatibleAPI: DomainError {
        DomainError(VPErrorCode.providerUnsupported, ["reason": "incompatible_api"])
    }

    package func forBinding(_ api: String?) throws -> Self {
        guard let api else {
            guard config.api != VPCustomModelProvider.messagesAPI else { throw Self.incompatibleAPI }
            return self
        }
        guard !config.skipCertificateVerification else { throw Self.incompatibleAPI }
        if config.api == api { return self }
        guard let route = config.alternateRoutes.first(where: { $0.api == api }) else {
            throw Self.incompatibleAPI
        }
        return Self(id: id, config: config.using(route), modelIDs: modelIDs, usesKey: usesKey)
    }
}
