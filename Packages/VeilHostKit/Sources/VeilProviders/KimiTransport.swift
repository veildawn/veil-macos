import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// Kimi's ACP server refuses overlapping prompts. Use its own local agent
/// protocol, with a private ephemeral token and no browser or remote access.
final class KimiTransport: Sendable {
    private final class LoopbackOnly: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private let process: ChildProcess
    private let reporter: ProcessExitReporter
    private let scopedHome: URL?
    private let origin: URL
    private let authorization: String
    private let client: URLSession
    let socket: URLSessionWebSocketTask

    private init(process: ChildProcess, reporter: ProcessExitReporter, scopedHome: URL?, origin: URL, token: String) {
        self.process = process
        self.reporter = reporter
        self.scopedHome = scopedHome
        self.origin = origin
        authorization = "Bearer " + token
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        client = URLSession(configuration: config, delegate: LoopbackOnly(), delegateQueue: nil)
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(origin.port!)/api/v1/ws")!)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        socket = client.webSocketTask(with: request)
        socket.maximumMessageSize = 32 << 20
    }

    /// Per-session MCP credentials must never be written to an instance's
    /// persistent configuration or inherited by a parallel session.
    private static func home(_ request: SessionRequest) throws -> URL? {
        guard !request.allMCPServers.isEmpty else { return nil }
        let boundary = try IsolatedStorage.verifiedHome(in: request.environment)
        let isolated = request.environment["VEIL_AGENT_INSTANCE"] != nil
        let path = request.environment["KIMI_CODE_HOME"] ?? boundary.appendingPathComponent(".kimi-code").path
        let root = try IsolatedStorage.resolvePath(path, inside: boundary, isolated: isolated)
        let fm = FileManager.default
        let temporary: URL
        switch request.fileAccess {
        case .standard: temporary = fm.temporaryDirectory
        case .readOnly: temporary = boundary
        }
        let home = temporary.appendingPathComponent("veil-kimi-" + UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for name in ["database", "sessions", "locks", "workspaces", "file-history", "credentials", "oauth", "config.toml",
                         "region", "device_id", "skills", "agents", "plugins", "workspace-trust", "session_index.jsonl"] {
                let source = root.appendingPathComponent(name)
                try IsolatedStorage.verifyAncestors(source, inside: boundary, isolated: isolated)
                if ["database", "sessions", "locks", "workspaces", "file-history"].contains(name) {
                    try fm.createDirectory(at: source, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                }
                if fm.fileExists(atPath: source.path) {
                    try fm.createSymbolicLink(at: home.appendingPathComponent(name), withDestinationURL: source)
                }
            }
            let config: JSONValue = ["mcpServers": request.mcpConfiguration(format: .standard)]
            try config.serialized().write(to: home.appendingPathComponent("mcp.json"), options: .atomic)
            return home
        } catch {
            try? fm.removeItem(at: home)
            throw error
        }
    }

    static func launch(_ path: String, request: SessionRequest) async throws -> KimiTransport {
        let home = try home(request)
        var env = request.environment
        if let home { env["KIMI_CODE_HOME"] = home.path }
        return try await launch(path, environment: env, directory: request.workspacePath, owner: request.sessionID.rawValue,
                                observer: request.processObserver, home: home, fileAccess: request.fileAccess)
    }

    /// ACP lists aliases from config.toml. Let Kimi update the instance's
    /// persistent catalog before ACP starts, without opening a chat session.
    static func refreshCatalog(_ path: String, context: HarvestContext) async throws {
        var env = context.environment
        // Wait for one explicit refresh instead of racing the startup refresh.
        env["KIMI_CODE_MODEL_CATALOG_REFRESH_ON_START"] = "false"
        env["KIMI_CODE_MODEL_CATALOG_REFRESH_INTERVAL_MS"] = "0"
        let server = try await launch(path, environment: env, directory: context.workspacePath,
                                      owner: context.instanceID.rawValue, observer: context.processObserver, home: nil)
        let result = try? await server.request("providers:refresh", [:], method: "POST")
        await server.close()
        guard result?["failed"]?.array?.isEmpty == true else {
            throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "kimi"])
        }
    }

    private static func launch(_ path: String, environment: [String: String], directory: String, owner: String,
                               observer: (any ProcessObserver)?, home: URL?, fileAccess: SessionFileAccess = .standard) async throws -> KimiTransport {
        do {
            let process = try fileAccess.launch(executable: path, arguments: ["web", "--json", "--port", "0"],
                                                environment: environment, directory: directory)
            observer?.started(process.stamp, kind: "kimi", owner: owner)
            let reporter = ProcessExitReporter(observer: observer, stamp: process.stamp)
            StderrTailBuffer().drain(process.stderr)
            do {
                let ready = try await withThrowingTaskGroup(of: JSONValue.self) { group in
                    group.addTask {
                        var bytes = Data()
                        for await chunk in process.stdout {
                            bytes.append(chunk)
                            if let end = bytes.firstIndex(of: 10) { return try JSONValue.parse(bytes.prefix(upTo: end)) }
                            if bytes.count > 16384 { break }
                        }
                        throw ProviderFailure(VPErrorCode.providerProcessExited)
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(20))
                        throw ProviderFailure(VPErrorCode.providerProtocolError)
                    }
                    defer { group.cancelAll() }
                    return try await group.next() ?? .null
                }
                guard let value = ready["origin"]?.string, let url = URL(string: value), url.scheme == "http",
                      url.host == "127.0.0.1", url.port != nil, url.user == nil, url.password == nil,
                      let token = ready["token"]?.string, !token.isEmpty else {
                    throw ProviderFailure(VPErrorCode.providerProtocolError)
                }
                return KimiTransport(process: process, reporter: reporter, scopedHome: home, origin: url, token: token)
            } catch {
                await process.terminate(grace: .milliseconds(300))
                reporter.report()
                throw error
            }
        } catch {
            if let home { try? FileManager.default.removeItem(at: home) }
            throw error
        }
    }

    @discardableResult
    func call(_ path: String, _ body: JSONValue = [:], method: String = "POST") async throws -> JSONValue {
        try await request("sessions" + path, body, method: method)
    }

    private func request(_ path: String, _ body: JSONValue, method: String) async throws -> JSONValue {
        var request = URLRequest(url: origin.appendingPathComponent("api/v1/" + path), timeoutInterval: 25)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try body.serialized()
        let (data, _) = try await client.data(for: request)
        guard let response = try? JSONValue.parse(data), let code = response["code"]?.int else { throw SteeringError.unconfirmed }
        guard code == 0, let result = response["data"] else {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "kimi", "code": String(code)])
        }
        return result
    }

    /// Subscribes extra child agents without reading from the socket; the
    /// session's single read loop consumes the response and child frames.
    func subscribeAgents(_ sessionID: String, agentIDs: [String]) async throws {
        guard !agentIDs.isEmpty else { return }
        let frame: JSONValue = [
            "type": "subscribe",
            "session_id": .string(sessionID),
            "agent_ids": .array(agentIDs.map { .string($0) }),
            "request_id": .string("veil-sub-" + UUID().uuidString),
        ]
        try await socket.send(.string(String(decoding: try frame.serialized(), as: UTF8.self)))
    }

    func subscribe(_ id: String) async throws {
        socket.resume()
        let timeout = Task { [socket] in
            try await Task.sleep(for: .seconds(25))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel() }
        let frame: JSONValue = ["type": "subscribe", "session_id": .string(id), "request_id": "veil"]
        try await socket.send(.string(String(decoding: try frame.serialized(), as: UTF8.self)))
        while true {
            let response = try await read()
            guard response["request_id"] == "veil" else { continue }
            guard response["code"] == 0 else { throw ProviderFailure(VPErrorCode.providerSessionLost) }
            return
        }
    }

    func read() async throws -> JSONValue {
        switch try await socket.receive() {
        case .string(let text): return try JSONValue.parse(Data(text.utf8))
        case .data(let bytes): return try JSONValue.parse(bytes)
        @unknown default: throw ProviderFailure(VPErrorCode.providerProtocolError)
        }
    }

    func close() async {
        socket.cancel(with: .goingAway, reason: nil)
        client.invalidateAndCancel()
        await process.terminate(grace: .milliseconds(500))
        reporter.report()
        if let scopedHome { try? FileManager.default.removeItem(at: scopedHome) }
    }
}
