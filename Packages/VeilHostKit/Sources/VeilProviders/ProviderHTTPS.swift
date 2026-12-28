import Foundation
import VeilProtocol
import VeilSystem

/// A dedicated session for one explicitly opted-in HTTPS origin. Never share
/// its connection pool with verified requests, even to the same host.
final class ProviderHTTPS: NSObject, URLSessionTaskDelegate, Sendable {
    private let endpoint: URL?

    private init(_ endpoint: URL?) {
        self.endpoint = endpoint
    }

    static func session(for endpoint: URL?, configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: ProviderHTTPS(endpoint), delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard let endpoint, space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              endpoint.scheme == "https", !space.isProxy(),
              space.host.lowercased() == endpoint.host?.lowercased(),
              space.port == (endpoint.port ?? 443), let trust = space.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// CLI adapters share one key reference per provider. When a TLS exception
/// or Messages bearer auth requires a relay, replace that key for all of its
/// routes. Each path has a fixed upstream and an isolated TLS policy.
final class ProviderRelay: Sendable {
    private let server: LoopbackHTTPServer
    private struct Target: Sendable {
        let url: URL
        let session: URLSession
        let messages: Bool
        let bearer: Bool
    }
    private let targets: [String: Target]
    let token = UUID().uuidString
    var baseURL: String { "http://127.0.0.1:\(server.port)/v1" }

    static func start(for providers: [ModelProviderBinding], environment: inout [String: String]) throws -> [String: ProviderRelay] {
        var relays: [String: ProviderRelay] = [:]
        for provider in providers {
            let groups = provider.runtimeGroups
            guard provider.config.skipCertificateVerification || groups.contains(where: { $0.config.anthropicBearer }) else { continue }
            guard let key = environment[provider.variable] else { throw ProviderFailure(VPErrorCode.isolationFailed) }
            let relay = try ProviderRelay(groups: groups, key: key)
            environment[provider.variable] = relay.token
            relays[provider.id] = relay
        }
        return relays
    }

    private init(groups: [ModelProviderBinding], key: String) throws {
        guard !groups.isEmpty, !key.isEmpty else { throw ProviderFailure(VPErrorCode.isolationFailed) }
        var routes: [String: Target] = [:]
        for group in groups {
            let config = group.config
            let endpoint = try ModelProviderBinding.normalized(config.baseURL)
            let messages = config.api == VPCustomModelProvider.messagesAPI
            guard !config.skipCertificateVerification || (endpoint.scheme == "https" && !messages) else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 300
            let session = ProviderHTTPS.session(for: config.skipCertificateVerification ? endpoint : nil, configuration: configuration)
            let path = messages ? "messages" : (config.api == VPCustomModelProvider.responsesAPI ? "responses" : "chat/completions")
            routes["/v1/" + path] = Target(url: endpoint.appendingPathComponent(path), session: session,
                                           messages: messages, bearer: !messages || config.anthropicBearer)
        }
        targets = routes
        let token = token
        server = try LoopbackHTTPServer { [routes] request in
            // pi-ai's Anthropic SDK uses this exact beta endpoint. Keep
            // all other query strings outside the relay's allowlist.
            let beta = request.path == "/v1/messages?beta=true"
            guard request.method == "POST", let target = routes[beta ? "/v1/messages" : request.path],
                  request.headers["authorization"] == "Bearer " + token ||
                    (target.messages && request.headers["x-api-key"] == token) else { return .text(403, "Forbidden") }
            var upstream = URLRequest(url: beta ? target.url.appending(queryItems: [.init(name: "beta", value: "true")]) : target.url)
            upstream.httpMethod = "POST"
            upstream.httpBody = request.body
            if target.bearer { upstream.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
            else { upstream.setValue(key, forHTTPHeaderField: "x-api-key") }
            if target.messages {
                upstream.setValue(request.headers["anthropic-version"] ?? "2023-06-01", forHTTPHeaderField: "anthropic-version")
                upstream.setValue(request.headers["anthropic-beta"], forHTTPHeaderField: "anthropic-beta")
            }
            upstream.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for name in ["accept", "openai-beta", "user-agent"] {
                upstream.setValue(request.headers[name], forHTTPHeaderField: name)
            }
            do {
                let (bytes, response) = try await target.session.bytes(for: upstream)
                guard let http = response as? HTTPURLResponse, !(300..<400).contains(http.statusCode) else {
                    bytes.task.cancel()
                    return .text(502, "Unexpected response")
                }
                var reply = LoopbackHTTPServer.Response(status: http.statusCode)
                for name in ["Content-Type", "Retry-After", "X-Request-ID"] {
                    reply.headers[name] = http.value(forHTTPHeaderField: name)
                }
                reply.stream = { write in
                    defer { bytes.task.cancel() }
                    var chunk = Data()
                    for try await byte in bytes {
                        chunk.append(byte)
                        if byte == 10 || chunk.count >= 16384 {
                            try await write(chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty { try await write(chunk) }
                }
                return reply
            } catch {
                return .text(502, "Provider connection failed")
            }
        }
    }

    func stop() {
        server.stop()
        for target in targets.values { target.session.invalidateAndCancel() }
    }

    deinit { stop() }
}
