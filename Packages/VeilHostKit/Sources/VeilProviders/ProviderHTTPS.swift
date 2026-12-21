import Foundation
import VeilProtocol
import VeilSystem

/// A dedicated session for one explicitly opted-in HTTPS origin. Never share
/// its connection pool with verified requests, even to the same host.
final class ProviderHTTPS: NSObject, URLSessionTaskDelegate, Sendable {
    private let endpoint: URL

    private init(_ endpoint: URL) {
        self.endpoint = endpoint
    }

    static func session(for endpoint: URL, configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: ProviderHTTPS(endpoint), delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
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

/// Pi and DSH can use several providers in one process. Route only the
/// opted-in provider through a session-local listener with a temporary key.
final class ProviderRelay: Sendable {
    private let server: LoopbackHTTPServer
    private let session: URLSession
    let token = UUID().uuidString
    var baseURL: String { "http://127.0.0.1:\(server.port)/v1" }

    static func start(for providers: [PiCustomProvider], environment: inout [String: String]) throws -> [String: ProviderRelay] {
        var relays: [String: ProviderRelay] = [:]
        for provider in providers where provider.config.skipCertificateVerification {
            guard let key = environment[provider.variable] else { throw ProviderFailure(VPErrorCode.isolationFailed) }
            let relay = try ProviderRelay(provider: provider, key: key)
            environment[provider.variable] = relay.token
            relays[provider.id] = relay
        }
        return relays
    }

    private init(provider: PiCustomProvider, key: String) throws {
        let endpoint = try PiCustomProvider.normalized(provider.config.baseURL)
        guard provider.config.skipCertificateVerification, endpoint.scheme == "https", !key.isEmpty else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 300
        let session = ProviderHTTPS.session(for: endpoint, configuration: configuration)
        self.session = session
        let path = provider.config.api == "openai-responses" ? "responses" : "chat/completions"
        let token = token
        server = try LoopbackHTTPServer { request in
            guard request.method == "POST", request.path == "/v1/" + path,
                  request.headers["authorization"] == "Bearer " + token else { return .text(403, "Forbidden") }
            var upstream = URLRequest(url: endpoint.appendingPathComponent(path))
            upstream.httpMethod = "POST"
            upstream.httpBody = request.body
            upstream.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            upstream.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for name in ["accept", "openai-beta", "user-agent"] {
                upstream.setValue(request.headers[name], forHTTPHeaderField: name)
            }
            do {
                let (bytes, response) = try await session.bytes(for: upstream)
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
        session.invalidateAndCancel()
    }

    deinit { stop() }
}
