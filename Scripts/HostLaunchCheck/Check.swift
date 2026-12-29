import Foundation
import os
import VeilClientRuntime
import VeilProtocol
import VeilTransport

@main
struct HostLaunchCheck {
    @MainActor static func main() async throws {
        let home = CommandLine.arguments[1]
        let version = CommandLine.arguments[2]
        let socket = LocalEndpoint.socketPath()
        precondition(socket.hasPrefix(home + "/") && LocalEndpoint.resolvedSocketPath == socket)
        precondition(HostLauncher.status != .enabled)
        precondition(HostLauncher.isHostAbsent(at: socket))
        let startup = HostLauncher.startup
        startup.prepareOnLaunch()

        func handshake(_ launcher: HostLauncher.Startup) async throws -> VPHostInfo {
            let (client, info) = try await launcher.connectClient(at: socket, appVersion: version)
            client.close()
            precondition(info.appVersion == version)
            return info
        }

        // Custom endpoints and listeners that accept without replying must
        // never launch a second process or change the login preference.
        let custom = home + "/custom.sock"
        do {
            _ = try await startup.connect(at: custom)
            preconditionFailure("Unexpected connection to missing custom endpoint")
        } catch TransportError.system("connect", ENOENT) {}
        let silent = try UnixSocketListener(path: socket)
        let connection = try await startup.connect(at: socket)
        do {
            _ = try await HostLauncher.openClient(connection, appVersion: version, timeout: .milliseconds(150))
            preconditionFailure("Unexpected reply from silent listener")
        } catch VPClient.Failure.closed {}
        silent.close()
        let repairs = OSAllocatedUnfairLock(initialState: 0)
        // Model a stale enabled job without registering anything with launchd.
        let stale = HostLauncher.Startup(item: .init(enabled: { true }, installed: true, refresh: {
            repairs.withLock { $0 += 1 }
        }))
        // The outgoing agent can keep accepting connections during unregister.
        let outgoing = try UnixSocketListener(path: socket)
        let updating = HostLauncher.Startup(item: .init(enabled: { true }, installed: true, refresh: {
            try await Task.sleep(for: .milliseconds(150))
            repairs.withLock { $0 += 1 }
        }), idle: { true })
        UserDefaults.standard.set("42", forKey: "VeilPendingHostUpdate")
        updating.prepareOnLaunch()
        let updated = try await updating.connect(at: socket)
        precondition(repairs.withLock { $0 } == 1, "Connected to outgoing agent during update")
        updated.close()
        outgoing.close()
        repairs.withLock { $0 = 0 }

        let busy = HostLauncher.Startup(item: .init(enabled: { true }, installed: true, refresh: {
            preconditionFailure("Busy agent was replaced")
        }), idle: { false })
        let manual = HostLauncher.Startup(item: .init(enabled: { true }, installed: true, refresh: {
            repairs.withLock { $0 += 1 }
        }), idle: { true })
        let legacy = try UnixSocketListener(path: socket)
        let responder = Task {
            var incoming = legacy.connections.makeAsyncIterator()
            for _ in 0..<6 {
                guard let peer = await incoming.next() else { preconditionFailure() }
                var requests = peer.inbound.makeAsyncIterator()
                guard let request = try await requests.next(), case .hello = request.kind else { preconditionFailure() }
                peer.send(.with {
                    $0.hello = .with {
                        $0.kind = .host
                        $0.error = VPVeilError(code: VPErrorCode.protocolUnsupportedVersion)
                    }
                })
                peer.close()
            }
        }
        // Leave the old listener in place after refresh. Retry once, then
        // present the error without repeatedly unregistering on backoff.
        for launcher in [busy, manual, manual] {
            do {
                _ = try await handshake(launcher)
                preconditionFailure("Incompatible listener was accepted")
            } catch VPClient.Failure.handshakeRejected(let error) {
                precondition(error.code == VPErrorCode.protocolUnsupportedVersion)
            }
        }
        precondition(repairs.withLock { $0 } == 1)
        repairs.withLock { $0 = 0 }
        try await manual.restartIncompatibleLoginItem()
        try await responder.value
        legacy.close()
        precondition(repairs.withLock { $0 } == 1)
        repairs.withLock { $0 = 0 }

        let first = try await handshake(startup)
        let second = try await handshake(stale)
        try await stale.restartIncompatibleLoginItem()
        precondition(first.startedAtMs == second.startedAtMs)
        precondition(repairs.withLock { $0 } == 0)
        await HostLauncher.stopSessionHost(forQuit: false)
        precondition(HostLauncher.isHostAbsent(at: socket))
        // The previous launch created an idle database. Exercise the bundled
        // read-only check and reconnect to the new host without a Sparkle flag.
        let old = try UnixSocketListener(path: socket)
        let replacing = HostLauncher.Startup(item: .init(enabled: { true }, installed: true, refresh: {
            old.close()
            repairs.withLock { $0 += 1 }
        }))
        let reject = Task {
            var incoming = old.connections.makeAsyncIterator()
            guard let peer = await incoming.next() else { preconditionFailure() }
            var requests = peer.inbound.makeAsyncIterator()
            guard let request = try await requests.next(), case .hello = request.kind else { preconditionFailure() }
            peer.send(.with {
                $0.hello = .with {
                    $0.kind = .host
                    $0.error = VPVeilError(code: VPErrorCode.protocolUnsupportedVersion)
                }
            })
            peer.close()
        }
        _ = try await handshake(replacing)
        try await reject.value
        precondition(repairs.withLock { $0 } == 1)
        await HostLauncher.stopSessionHost(forQuit: false)
        repairs.withLock { $0 = 0 }

        // A listener arriving during the grace period belongs to launchd.
        // The app must neither refresh its job nor stop it on session cleanup.
        let external = Process()
        external.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/veild")
        external.arguments = ["--session", "--no-login-shell"]
        let lateStart = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(75))
            try external.run()
        }
        _ = try await handshake(stale)
        try await lateStart.value
        await HostLauncher.stopSessionHost(forQuit: false)
        precondition(external.isRunning && repairs.withLock { $0 } == 0)
        external.terminate()
        external.waitUntilExit()

        let start = ContinuousClock.now
        let replacement = try await handshake(stale)
        print("Missing login agent to host.info: \(start.duration(to: .now))")
        precondition(replacement.startedAtMs != first.startedAtMs)
        precondition(repairs.withLock { $0 } == 1)
        // A second disconnect must not keep rewriting registration.
        await HostLauncher.stopSessionHost(forQuit: false)
        _ = try await handshake(stale)
        precondition(repairs.withLock { $0 } == 1)
        await HostLauncher.stopSessionHost(forQuit: false)

        // Simulate a registration callback that only returns after the app
        // has already established a working connection to its own host.
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let delayed = HostLauncher.Startup(item: .init(enabled: { true }, installed: true, refresh: {
            await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
        }))
        let fallback = try await handshake(delayed)
        let pending = gate.withLock { $0 }
        precondition(pending != nil)
        pending?.resume()
        let reused = try await handshake(delayed)
        precondition(reused.startedAtMs == fallback.startedAtMs)
        await HostLauncher.stopSessionHost(forQuit: false)

        let refused = HostLauncher.Startup(item: .init(enabled: { true }, installed: true, refresh: {
            throw POSIXError(.EPERM)
        }))
        _ = try await handshake(refused)
        precondition(HostLauncher.beginAppTermination())
        await HostLauncher.stopSessionHost(forQuit: true)
        precondition(HostLauncher.isHostAbsent(at: socket))
        precondition(HostLauncher.status != .enabled)
        print("Session host \(first.appVersion): timeout, protocol mismatch, first launch, reuse, late agent, stale job, delayed/denied repair and quit passed")
    }
}
