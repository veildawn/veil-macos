import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// Antigravity 1.6.1 accepts independent modes and MCP lists on a single ACP
/// connection, but its shared backend accumulates every session's `cwd` (and
/// its own launch directory) into process-wide active workspaces and rules.
/// Pool per workspace so same-project sessions share a process without leaks.
final class AntigravityServer: PooledServer, Sendable {
    static let minimumVersion = SemanticVersion("1.6.1")!
    struct RequiresDedicatedProcess: Error {}

    static func launchSettings(for request: SessionRequest) -> AppServerLaunch {
        AppServerLaunch(request, workspace: request.workspacePath)
    }

    private let process: ChildProcess?
    private let rpc: JSONRPCConnection
    private let profile: ACPProfile
    private let initialize: JSONValue
    private let lifecycle = AppServerLifecycle<ACPSession>()

    // Config, mode and command notifications can precede the session/new
    // reply. Keep only the most recent of each while a session is opening.
    private struct EarlyUpdates {
        var openings = 0
        var resuming: Set<String> = []
        var byID: [String: [String: JSONRPCConnection.Incoming]] = [:]
    }
    private let early = OSAllocatedUnfairLock(initialState: EarlyUpdates())

    static func launch(path: String, profile: ACPProfile, settings: AppServerLaunch,
                       request: SessionRequest) async throws -> AntigravityServer {
        let process: ChildProcess
        do {
            process = try settings.fileAccess.launch(executable: path, arguments: profile.arguments,
                                       environment: settings.environment, directory: settings.directory)
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": profile.kind, "reason": "spawn"])
        }
        let owner = request.instanceID.rawValue
        request.processObserver?.started(process.stamp, kind: profile.kind, owner: owner)
        let reporter = ProcessExitReporter(observer: request.processObserver, stamp: process.stamp)
        let tail = StderrTailBuffer()
        tail.drain(process.stderr)
        let trace = ProtocolTrace.open(in: settings.traceDirectory, diagnostics: request.diagnostics, driver: profile.kind, owner: owner)
        let rpc = JSONRPCConnection(process: process, includeVersion: true, trace: trace)
        do {
            let hello = try await ACPSession.handshake(rpc: rpc, profile: profile, stderrTail: tail)
            let features = ACPMapping.features(hello)
            guard let version = features.agentVersion, version >= minimumVersion, features.close, features.resume else {
                throw RequiresDedicatedProcess()
            }
            let server = AntigravityServer(rpc: rpc, profile: profile, initialize: hello, process: process, tail: tail, reporter: reporter)
            _ = await ACPSession.authenticateIfNeeded(rpc: rpc, profile: profile, initialize: hello,
                                                       environment: settings.environment, onAuthError: false)
            return server
        } catch {
            await process.terminate(grace: .milliseconds(300))
            reporter.report()
            throw error
        }
    }

    init(rpc: JSONRPCConnection, profile: ACPProfile, initialize: JSONValue, process: ChildProcess? = nil,
         tail: StderrTailBuffer? = nil, reporter: ProcessExitReporter? = nil) {
        self.rpc = rpc
        self.profile = profile
        self.initialize = initialize
        self.process = process
        Task.detached { [self] in
            for await message in rpc.incoming { route(message) }
            let sessions = lifecycle.drainSessions()
            let status = await process?.wait()
            reporter?.report()
            await tail?.settle()
            let error = ProcessDiagnostics.attach(tail, to: DomainError(VPErrorCode.providerProcessExited,
                ["driver": profile.kind, "status": status.map(String.init) ?? "closed"]))
            for session in sessions {
                for prompt in session.state.withLock({ Array($0.prompts.values) }) { await prompt.value }
                session.exited(error)
            }
        }
    }

    var isClosed: Bool { rpc.isClosed || lifecycle.isShuttingDown }

    func shutdownNow() async {
        lifecycle.beginShutdown()
        await process?.terminate(grace: .milliseconds(500))
    }

    func scheduleIdleShutdownIfEmpty() { lifecycle.scheduleIdleShutdownIfEmpty(process: process) }

    func detach(_ id: String) {
        lifecycle.remove(id)
        scheduleIdleShutdownIfEmpty()
    }

    func open(_ request: SessionRequest) async throws -> ACPSession {
        do {
            return try await lifecycle.withOpening {
                try early.withLock { state in
                    if let id = request.resumeNativeSessionID {
                        guard !id.isEmpty, lifecycle.session(for: id) == nil, state.resuming.insert(id).inserted else {
                            throw ProviderFailure(VPErrorCode.providerProtocolError)
                        }
                    }
                    state.openings += 1
                }
                defer {
                    early.withLock {
                        if let id = request.resumeNativeSessionID { $0.resuming.remove(id) }
                        $0.openings -= 1
                        if $0.openings == 0 { $0.byID.removeAll() }
                    }
                }
                let session = ACPSession(rpc: rpc, process: nil, profile: profile, features: ACPMapping.features(initialize),
                                         request: request, stderrTail: nil, reportExit: {}, sharedServer: self)
                try await session.begin(request: request, initialize: initialize)
                guard let id = session.sessionID.string, !id.isEmpty else { throw ProviderFailure(VPErrorCode.providerProtocolError) }
                try early.withLock { state in
                    try lifecycle.insert(session, for: id)
                    if let updates = state.byID.removeValue(forKey: id) {
                        for key in updates.keys.sorted() {
                            if let message = updates[key] { session.handle(message) }
                        }
                    }
                }
                return session
            }
        } catch {
            scheduleIdleShutdownIfEmpty()
            throw error
        }
    }

    private func route(_ message: JSONRPCConnection.Incoming) {
        switch message {
        case let .orderedReply(resolve): resolve()
        case let .request(id, method, params):
            guard method == "session/request_permission" else {
                return rpc.respond(id: id, errorCode: -32601, message: "unsupported by this client")
            }
            guard let sid = params["sessionId"]?.string, let session = lifecycle.session(for: sid),
                  !session.state.withLock({ $0.closed }) else {
                return rpc.respond(id: id, result: ["outcome": ["outcome": "cancelled"]])
            }
            session.handle(message)
        case let .notification(method, params):
            guard method == "session/update", let id = params["sessionId"]?.string else { return }
            let target = early.withLock { state -> ACPSession? in
                if let session = lifecycle.session(for: id) { return session }
                if state.openings > 0, let kind = params["update"]?["sessionUpdate"]?.string,
                   ["config_option_update", "current_mode_update", "available_commands_update"].contains(kind),
                   state.byID[id] != nil || state.byID.count < 32 {
                    state.byID[id, default: [:]][kind] = message
                }
                return nil
            }
            if let target {
                if !target.state.withLock({ $0.closed }) { target.handle(message) }
                return
            }
            // Only an explicitly announced child may deliver progress to a parent.
            for session in lifecycle.allSessions where session.state.withLock({ !$0.closed && $0.children.owns(id) }) {
                session.handle(message)
                break
            }
        }
    }
}
