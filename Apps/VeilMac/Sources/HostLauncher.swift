import Darwin
import Foundation
import os
import ServiceManagement
import VeilClientRuntime
import VeilProtocol
import VeilTransport

/// Registers `veild` as a login item (HOST-01, §3.1). Only a user action can
/// opt in. An installed app can refresh an already enabled login item. Without an
/// active login item, track the host started for this app session
/// so quitting Veil.app never leaves orphaned processes in the app's coalition.
enum HostLauncher {
    static let plistName = LocalEndpoint.installation.hostID + ".plist"
    private static let log = Logger(subsystem: "com.veildawn.veil", category: "launch")

    static var isBundled: Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(plistName)").path)
    }

    static var status: SMAppService.Status { SMAppService.agent(plistName: plistName).status }

    private static var isStandardEnvironment: Bool {
        let process = ProcessInfo.processInfo
        return process.environment["VEIL_SOCKET"] == nil
            && process.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1"
            && !process.arguments.contains("-VeilSnapshot")
            && LocalEndpoint.resolvedSocketPath == LocalEndpoint.socketPath()
    }

    private static var isInstalledInApplications: Bool {
        let parent = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent().path
        let userApplications = URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent("Applications"))
            .resolvingSymlinksInPath().standardizedFileURL.path
        return parent == "/Applications" || parent == userApplications
    }

    /// A permission or resource error in the client is insufficient evidence
    /// to unregister a live service, which would interrupt all of its work.
    static func isHostAbsent(at socket: String) -> Bool {
        do {
            let connection = try UnixSocketConnector.connect(path: socket)
            connection.close()
            return false
        } catch TransportError.system("connect", let code) {
            return code == ENOENT || code == ECONNREFUSED
        } catch {
            return false
        }
    }

    private static let pendingUpdate = "VeilPendingHostUpdate"

    static func notePendingUpdate(version: String) {
        guard isStandardEnvironment, isInstalledInApplications, status == .enabled else { return }
        UserDefaults.standard.set(version, forKey: pendingUpdate)
    }

    // Ask the bundled host to inspect its own storage, even when the running
    // version rejects hello. Any failure leaves the decision with the user.
    private static func idleForUpgrade() async -> Bool {
        let probe = Process()
        probe.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/veild")
        probe.arguments = ["--check-upgrade-idle"]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        do {
            try probe.run()
            let deadline = ContinuousClock.now + .seconds(2)
            while probe.isRunning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            guard !probe.isRunning else { probe.terminate(); return false }
            return probe.terminationReason == .exit && probe.terminationStatus == 0
        } catch {
            if probe.isRunning { probe.terminate() }
            return false
        }
    }

    struct LoginItem: Sendable {
        let enabled: @Sendable () -> Bool
        let installed: Bool
        let refresh: @Sendable () async throws -> Void

        static var system: Self {
            Self(enabled: { status == .enabled }, installed: isInstalledInApplications) {
                let agent = SMAppService.agent(plistName: plistName)
                guard agent.status == .enabled else { return }
                try await agent.unregister()
                try agent.register()
            }
        }
    }

    /// HostStore owns connection retries. Login-item repair runs independently
    /// and never holds the foreground connection open waiting for launchd.
    @MainActor final class Startup {
        private let item: LoginItem
        private var repair: Task<Void, Never>?
        private var nextRepair: ContinuousClock.Instant?
        private var repairFailed = false
        private var replacementDeadline: ContinuousClock.Instant?
        private var registering = false
        private var attemptedReplacement = false
        private let idle: @Sendable () async -> Bool

        init(item: LoginItem, idle: @escaping @Sendable () async -> Bool = HostLauncher.idleForUpgrade) {
            self.item = item
            self.idle = idle
        }

        private func startRepair(socket: String, afterUpdate: Bool) {
            guard repair == nil, item.installed, item.enabled(),
                  nextRepair.map({ $0 <= .now }) ?? true else { return }
            if afterUpdate {
                guard !attemptedReplacement else { return }
                attemptedReplacement = true
            }
            nextRepair = .now + .seconds(10)
            repairFailed = false
            replacementDeadline = afterUpdate ? .now + .seconds(5) : nil
            repair = Task {
                defer {
                    replacementDeadline = nil
                    repair = nil
                }
                do {
                    try Task.checkCancellation()
                    if afterUpdate, !(await idle()) { return }
                    guard !registering, item.enabled(), afterUpdate || isHostAbsent(at: socket) else { return }
                    try await item.refresh()
                    if afterUpdate { UserDefaults.standard.removeObject(forKey: pendingUpdate) }
                } catch is CancellationError {
                    return
                } catch {
                    repairFailed = true
                    log.error("Login item repair failed: \(error)")
                }
            }
        }

        func prepareOnLaunch() {
            guard isStandardEnvironment else { return }
            if let version = UserDefaults.standard.string(forKey: pendingUpdate),
               version == Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
                startRepair(socket: LocalEndpoint.socketPath(), afterUpdate: true)
            }
            #if DEBUG
            // A new development build may need to retire an idle older build.
            if !item.enabled() { launchSessionHostIfNeeded() }
            #endif
        }

        private func listener(_ socket: String) throws -> FramedConnection? {
            try Task.checkCancellation()
            do { return try UnixSocketConnector.connect(path: socket) }
            catch TransportError.system("connect", let code) where code == ENOENT || code == ECONNREFUSED {
                return nil
            }
        }

        /// Probe quickly on a warm launch, then back off. Only absence is
        /// retryable. A permission or protocol failure must not start a child.
        private func waitForListener(_ socket: String, for budget: Duration,
                                     duringRepair: Bool = false) async throws -> FramedConnection? {
            let deadline = ContinuousClock.now + budget
            var interval = Duration.milliseconds(25)
            while true {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { return nil }
                try await Task.sleep(for: min(interval, remaining))
                guard !registering else { throw TransportError.system("connect", EAGAIN) }
                if let live = try listener(socket) { return live }
                if duringRepair && repairFailed { return nil }
                interval = min(interval * 2, .milliseconds(150))
            }
        }

        func connect(at socket: String) async throws -> FramedConnection {
            guard isStandardEnvironment, socket == LocalEndpoint.socketPath() else {
                return try UnixSocketConnector.connect(path: socket)
            }
            // The outgoing job can still accept hello during unregister. Keep a
            // bounded wait so a stalled system callback cannot block fallback.
            let updating = replacementDeadline != nil
            while let deadline = replacementDeadline, deadline > .now {
                try await Task.sleep(for: .milliseconds(25))
            }
            guard !registering else { throw TransportError.system("connect", EAGAIN) }
            if repair == nil, let live = try listener(socket) { return live }
            if repair != nil || item.enabled() {
                if repair == nil && !updating {
                    // Give a naturally starting agent priority before changing registration.
                    if let live = try await waitForListener(socket, for: .milliseconds(600)) { return live }
                    startRepair(socket: socket, afterUpdate: false)
                }
                if repair != nil || updating,
                   let live = try await waitForListener(socket, for: .milliseconds(900), duringRepair: true) {
                    return live
                }
                // Do not cancel a refresh between unregister and register.
                log.warning("Login item did not provide a listener. Starting a session host.")
            }
            if let live = try listener(socket) { return live }
            // HostLease protects the database and socket if launchd starts late.
            launchSessionHostIfNeeded()
            guard let live = try await waitForListener(socket, for: .seconds(5)) else {
                throw TransportError.system("connect", ETIMEDOUT)
            }
            return live
        }

        /// A manual replacement has no Sparkle marker. A rejected hello is
        /// sufficient to try the same bounded repair once on the default socket.
        func connectClient(at socket: String, appVersion: String) async throws -> (VPClient, VPHostInfo) {
            let connection = try await connect(at: socket)
            do {
                return try await openClient(connection, appVersion: appVersion)
            } catch VPClient.Failure.handshakeRejected(let detail)
                where detail.code == VPErrorCode.protocolUnsupportedVersion {
                let mismatch = VPClient.Failure.handshakeRejected(detail)
                guard socket == LocalEndpoint.socketPath(), canRestartLoginItem, !attemptedReplacement else {
                    throw mismatch
                }
                startRepair(socket: socket, afterUpdate: true)
                guard replacementDeadline != nil else { throw mismatch }
                let replacement = try await connect(at: socket)
                return try await openClient(replacement, appVersion: appVersion)
            }
        }

        var canRestartLoginItem: Bool {
            isStandardEnvironment && item.installed && item.enabled() && !registering && repair == nil
        }

        /// A manual installation can leave an older agent serving the same socket.
        /// Confirm incompatibility again after the user accepts the interruption.
        func restartIncompatibleLoginItem() async throws {
            guard canRestartLoginItem else { return }
            registering = true
            defer { registering = false }
            guard let connection = try listener(LocalEndpoint.socketPath()) else { return }
            do {
                let (client, _) = try await openClient(connection, appVersion: appVersion)
                client.close()
            } catch VPClient.Failure.handshakeRejected(let detail)
                where detail.code == VPErrorCode.protocolUnsupportedVersion {
                try Task.checkCancellation()
                try await item.refresh()
            }
        }

        func register() async throws {
            guard !registering else { return }
            // Never suspend foreground reconnects behind a stalled system callback.
            guard repair == nil else { throw POSIXError(.EBUSY) }
            registering = true
            defer { registering = false }
            let agent = SMAppService.agent(plistName: plistName)
            if agent.status == .requiresApproval { return }
            let socket = LocalEndpoint.socketPath()
            let onDefaultSocket = isStandardEnvironment && LocalEndpoint.resolvedSocketPath == socket
            if onDefaultSocket { await stopSessionHost(forQuit: false) }
            if agent.status == .enabled {
                guard onDefaultSocket, isHostAbsent(at: socket) else { return }
                try await agent.unregister()
            }
            try agent.register()
        }
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    @MainActor static let startup = Startup(item: .system)

    @MainActor static func register() async throws { try await startup.register() }

    /// A listener is created before database and shell initialization. An
    /// accepted connection alone does not prove the host can serve requests.
    static func openClient(_ connection: FramedConnection, appVersion: String,
                           timeout: Duration = .seconds(30)) async throws -> (VPClient, VPHostInfo) {
        let client = VPClient(transport: connection)
        let watchdog = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            log.error("Timed out waiting for host handshake and host info")
            client.close()
        }
        defer { watchdog.cancel() }
        do {
            _ = try await client.handshake(kind: .macApp, appVersion: appVersion)
            let info: VPHostInfo = try await client.call(.hostInfo)
            return (client, info)
        } catch {
            client.close()
            throw error
        }
    }

    /// Marks the app as terminating and returns true if an owned in-coalition
    /// session host must be shut down asynchronously before exit.
    static func beginAppTermination() -> Bool {
        return sessionState.withLock { state in
            state.stopping = true
            if !state.launching, let process = state.process, !process.isRunning {
                state.process = nil
            }
            return state.launching || state.process != nil
        }
    }

    private struct SessionState {
        var launching = false
        var stopping = false
        var process: Process?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private static let sessionState = OSAllocatedUnfairLock(initialState: SessionState())

    private static func launchSessionHostIfNeeded() {
        guard isStandardEnvironment else { return }
        #if DEBUG
        guard Bundle.main.url(forResource: "veil-host-build", withExtension: nil) != nil else { return }
        #endif
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/veild")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            log.error("Bundled veild executable missing or not executable")
            return
        }
        let host = Process()
        host.executableURL = executable
        #if DEBUG
        host.arguments = ["--development"]
        #else
        host.arguments = ["--session"]
        #endif
        host.standardInput = FileHandle.nullDevice
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        host.terminationHandler = { finished in
            if finished.terminationStatus != 0 {
                log.warning("Session host exited with status \(finished.terminationStatus, privacy: .public)")
            }
            let continuations = sessionState.withLock { state -> [CheckedContinuation<Void, Never>] in
                guard state.process === finished else { return [] }
                state.process = nil
                let waiters = state.waiters
                state.waiters.removeAll()
                return waiters
            }
            for continuation in continuations {
                continuation.resume()
            }
        }

        let canLaunch = sessionState.withLock { state -> Bool in
            guard !state.stopping, !state.launching else { return false }
            if let existing = state.process, existing.isRunning { return false }
            state.launching = true
            state.process = host
            return true
        }
        guard canLaunch else { return }

        do {
            try host.run()
            let (terminateNow, waiters) = sessionState.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
                state.launching = false
                if state.process == nil {
                    let pending = state.waiters
                    state.waiters.removeAll()
                    return (false, pending)
                }
                return (state.stopping, [])
            }
            for waiter in waiters {
                waiter.resume()
            }
            if terminateNow, host.isRunning {
                host.terminate()
            }
        } catch {
            let waiters = sessionState.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.launching = false
                if state.process === host { state.process = nil }
                let pending = state.waiters
                state.waiters.removeAll()
                return pending
            }
            for waiter in waiters {
                waiter.resume()
            }
            log.error("session host launch failed: \(error)")
        }
    }

    static func stopSessionHost(forQuit: Bool) async {
        while sessionState.withLock({ state -> Bool in
            if forQuit { state.stopping = true }
            return state.launching
        }) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let target = sessionState.withLock { state -> Process? in
            if forQuit { state.stopping = true }
            guard let process = state.process else { return nil }
            if !process.isRunning {
                state.process = nil
                return nil
            }
            return process
        }
        guard let target else { return }

        if target.isRunning {
            target.terminate()
        }

        let pid = target.processIdentifier
        let escalation = Task.detached {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            let stillTracked = sessionState.withLock { $0.process === target && target.isRunning }
            if stillTracked, pid > 1 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
        defer { escalation.cancel() }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = sessionState.withLock { state -> Bool in
                guard state.process === target, target.isRunning else {
                    if state.process === target { state.process = nil }
                    return true
                }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    static func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }
}
