import Darwin
import Foundation
import IOKit
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilTransport

/// Saving or restoring a relay starts the transport. Only an explicit pairing request
/// opens an invitation window, and grants still require local approval.
actor MobileRemoteAccess {
    struct Snapshot: Sendable {
        let relayURL: String?
        let relayManaged: Bool
        let enrollmentPending: Bool
        let relayConnection: VPMobileRemoteStatusResponse.RelayConnection
        let relayRegistered: Bool
        let available: Bool
        let running: Bool
        let devices: [MobilePairingState.Device]
        let pending: MobilePairingState.Pending?
    }

    private final class GrantGate: Sendable {
        // Even if the same access is restored, an old stream must stay invalid.
        private let rules = OSAllocatedUnfairLock(initialState: [String: UUID]())
        func renew(_ id: String) { rules.withLock { $0[id] = UUID() } }
        func remove(_ id: String) { rules.withLock { $0[id] = nil } }
        func generation(_ id: String) -> UUID? { rules.withLock { $0[id] } }
        func clear() { rules.withLock { $0.removeAll() } }
    }

    private struct PendingReply {
        let id: UUID
        let continuation: CheckedContinuation<MobilePairingWire.Reply, Never>
        let timer: Task<Void, Never>
    }

    private let vault: any SecretVault
    private let managedURL: String?
    private var relay: MobileRelayConfiguration?
    private var relayRegistered = false
    private var relayURL: String? { managedURL ?? relay?.origin }
    private static let relayKey = "relay-configuration"
    private let executable: URL?
    private nonisolated let launches = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let socketPath: String
    private let hostName: String
    private static let model: String? = {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        guard let data = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString,
                                                       kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data else { return nil }
        let name = String(decoding: data, as: UTF8.self)
        return ["MacBook Pro", "MacBook Air", "iMac", "Mac mini", "Mac Studio", "Mac Pro"]
            .first { name.hasPrefix($0) }
    }()
    private let gate = GrantGate()
    private var state = try! MobilePairingState()
    private var loaded = false
    private var grantsNeedPersisting = false
    private var listener: UnixSocketListener?
    private var link: MobileLinkProcess?
    private var sidecarPID: Int32?
    private var ready: VMLinkReady?
    private var pendingReply: PendingReply?
    private var connections: [UUID: (id: String, transport: FramedConnection, client: UUID?)] = [:]
    private var configuring = false
    private var windowInProgress = false
    private var deciding = false

    init(executable: URL?, dataDirectory: String, hostName: String, vault: any SecretVault, relayURL: String? = nil) {
        let root = URL(fileURLWithPath: dataDirectory, isDirectory: true).resolvingSymlinksInPath()
        socketPath = root.appendingPathComponent("run/veild-link.sock").path
        self.executable = executable
        self.hostName = MobilePairingWire.label(hostName) ? hostName : "Veil Mac"
        self.managedURL = relayURL
        self.vault = vault
    }

    nonisolated func macConnected(pid: Int32) {
        launches.continuation.yield(pid)
    }

    func run(host: HostContext) async {
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else { return }
        await restoreRelay(host: host)
        // A login item can outlive the app. A socket reconnect from the same
        // app process must respect Stop Phone Access.
        var lastPID: Int32?
        for await pid in launches.stream {
            guard pid != lastPID else { continue }
            lastPID = pid
            await restoreRelay(host: host)
        }
    }

    private func restoreRelay(host: HostContext) async {
        guard !Task.isCancelled, !configuring, !windowInProgress, !deciding else { return }
        do {
            try load()
            guard relayURL != nil else { return }
            if let link {
                guard await link.connection(to: relayURL) == nil, self.link === link else { return }
                await stop()
            }
            _ = try await startIfNeeded(host: host)
        } catch {
            // Keep local service available and leave manual retry to Phone Access.
            Logger(subsystem: "com.veildawn.veil.veild", category: "mobile").warning("Could not restore the phone relay")
        }
    }

    func snapshot() async throws -> Snapshot {
        try load()
        var connection: VPMobileRemoteStatusResponse.RelayConnection = .offline
        if let link, ready != nil {
            let current = await link.connection(to: relayURL)
            if self.link === link {
                if let current {
                    connection = current
                } else {
                    await stop()
                }
            }
        }
        return Snapshot(relayURL: relayURL, relayManaged: managedURL != nil,
                        enrollmentPending: relay?.enrollmentCode.isEmpty == false,
                        relayConnection: connection, relayRegistered: relayRegistered,
                        available: executable.map({ FileManager.default.isExecutableFile(atPath: $0.path) }) ?? false,
                        running: ready != nil,
                        devices: state.devices.values.sorted { $0.endpointID < $1.endpointID },
                        pending: state.pending)
    }

    func configureRelay(host: HostContext, address: String, code: String) async throws {
        try saveRelay(address: address, code: code)
        guard let relay else { return }
        guard executable != nil else {
            if !relay.enrollmentCode.isEmpty { throw DomainError(VPErrorCode.mobileUnavailable) }
            return
        }
        _ = try await startIfNeeded(host: host)
    }

    func saveRelay(address: String, code: String) throws {
        try load()
        guard managedURL == nil, link == nil, !configuring, !windowInProgress, !deciding else {
            throw MobilePairingWire.Failure.unavailable
        }
        if address.isEmpty && code.isEmpty {
            if relay != nil { try vault.delete(Self.relayKey) }
            relay = nil
            relayRegistered = false
            return
        }
        let next = try MobileRelayConfiguration(address: address, code: code)
        if next.origin == relay?.origin && next.enrollmentCode.isEmpty { return }
        try persistRelay(next)
        relayRegistered = false
    }

    private func persistRelay(_ next: MobileRelayConfiguration) throws {
        // One Keychain item prevents sending a previously saved code to a different server.
        let payload = try JSONEncoder().encode([next.origin, next.enrollmentCode])
        try vault.set(Self.relayKey, value: String(decoding: payload, as: UTF8.self))
        relay = next
    }

    func begin(host: HostContext, grant: MobilePairingWire.Grant) async throws -> String {
        guard !windowInProgress, !deciding else { throw MobilePairingWire.Failure.unavailable }
        windowInProgress = true
        defer { windowInProgress = false }
        if !grant.coversAllThreads {
            guard let threadID = ThreadID(validating: grant.threadID), try host.store.thread(threadID) != nil
            else { throw MobilePairingWire.Failure.unauthorized }
        }
        try load()
        guard state.pending == nil else { throw MobilePairingWire.Failure.unavailable }

        // A pending enrollment can be retried separately. It must not block
        // local access when the registration service is down.
        let ready = try await startIfNeeded(host: host, enroll: false)
        guard let link else { throw MobilePairingWire.Failure.unavailable }
        state.cancel()
        do {
            let relay = try await openWindow(link: link, directAvailable: !ready.addresses.isEmpty)
            guard self.link === link else { throw MobilePairingWire.Failure.unavailable }
            let invite = try state.begin(hostID: ready.hostID, hostName: hostName, addresses: ready.addresses,
                                         relay: relay, hostModel: Self.model, grant: grant)
            return try MobilePairingWire.encodeInvite(invite)
        } catch let error as DomainError where error.code == VPErrorCode.mobileActionFailed {
            // A negative window reply leaves the sidecar window closed. Preserve
            // the registered connection and previously approved devices.
            state.cancel()
            throw error
        } catch {
            state.cancel()
            if self.link === link { await stop() }
            throw error
        }
    }

    private func openWindow(link: MobileLinkProcess, directAvailable: Bool) async throws -> MobilePairingWire.Relay? {
        if let url = relayURL, relay?.enrollmentCode.isEmpty != false {
            do {
                let reply = try await link.request(.window(.with {
                    $0.ttlSeconds = 300
                    $0.ticketRelay = url
                }))
                guard case let .ticket(ticket) = reply, ticket.url == url,
                      ticket.expiresAt > Int64(Date().timeIntervalSince1970), self.link === link else {
                    throw MobilePairingWire.Failure.unavailable
                }
                let route = try MobilePairingWire.Relay(url: url, credential: .ticket, token: ticket.token)
                relayRegistered = true
                return route
            } catch let error as DomainError where error.code == VPErrorCode.mobileActionFailed && directAvailable {
                // The sidecar closed the failed ticket window. Explicitly start
                // a fresh local window, keeping the same authenticated endpoint.
                guard self.link === link else { throw MobilePairingWire.Failure.unavailable }
            }
        }
        guard directAvailable, case .windowOpen(true) = try await link.request(.window(.with { $0.ttlSeconds = 300 }))
        else { throw MobilePairingWire.Failure.unavailable }
        return nil
    }

    func approve(_ id: UUID, allow: Bool) async throws {
        guard !deciding, let waiting = pendingReply, waiting.id == id else { throw MobilePairingWire.Failure.expired }
        deciding = true
        defer { deciding = false }
        var device = try state.takeDecision(id: id)
        guard allow else {
            finish(id, .init(result: .denied))
            return
        }
        guard let link else {
            finish(id, .init(result: .unavailable))
            throw MobilePairingWire.Failure.unavailable
        }
        let old = state
        let register = device.directOnly != true
        // Re-pairing over LAN must not lose the obligation to revoke an
        // earlier relay registration for this same endpoint.
        if let prior = old.devices[device.endpointID], prior.directOnly != true { device.directOnly = false }
        var updated = state
        updated.record(device)
        do {
            if register, let relayURL {
                try await manage(.addDevice(device.endpointID), relay: relayURL, link: link)
                guard pendingReply?.id == id, self.link === link else { throw MobilePairingWire.Failure.expired }
            }
            try save(updated)
            let response = try await link.request(.allow(device.endpointID))
            guard case .ok(true) = response, self.link === link, pendingReply?.id == id else {
                throw MobilePairingWire.Failure.expired
            }
            state = updated
            gate.renew(device.endpointID)
            // A re-pair may change scope; close existing streams with the previous grant.
            closeSessions(for: device.endpointID)
            finish(id, .init(result: .approved, grant: device.grant))
        } catch {
            // The endpoint must not stay active if a persistence/allow
            // transaction cannot be completed.
            if register, let relayURL,
               old.devices[device.endpointID] == nil || old.devices[device.endpointID]?.directOnly == true {
                try? await manage(.removeDevice(device.endpointID), relay: relayURL, link: link)
            }
            do { try save(old) }
            catch { grantsNeedPersisting = true }
            finish(id, .init(result: .unavailable))
            if self.link === link { await stop() }
            throw error
        }
    }

    func setAccess(_ access: VPMobileAccess, for endpointID: String) throws {
        guard !deciding, !configuring, !windowInProgress else { throw MobilePairingWire.Failure.unavailable }
        try load()
        var updated = state
        try updated.setAccess(access, for: endpointID)
        guard updated.devices[endpointID] != state.devices[endpointID] else { return }
        // No suspension between durable commit and invalidating this phone's
        // sessions. The sidecar and relay still trust the same paired identity.
        try save(updated)
        state = updated
        grantsNeedPersisting = false
        if ready != nil { gate.renew(endpointID) }
        closeSessions(for: endpointID)
    }

    func revoke(_ endpointID: String) async throws {
        guard !deciding, !configuring, !windowInProgress else { throw MobilePairingWire.Failure.unavailable }
        try load()
        guard let device = state.devices[endpointID] else { return }
        let registeredRelay = device.directOnly == true ? nil : relayURL
        var updated = state
        _ = updated.revoke(endpointID)
        // Fail closed for the live connection even if Keychain cannot write.
        gate.remove(endpointID)
        closeSessions(for: endpointID)
        state = updated
        grantsNeedPersisting = true
        do {
            try save(state)
            grantsNeedPersisting = false
            if let link {
                let response = try await link.request(.revoke(endpointID))
                guard case .ok(true) = response else { throw MobilePairingWire.Failure.unavailable }
                if let registeredRelay {
                    try await manage(.removeDevice(endpointID), relay: registeredRelay, link: link)
                }
            } else if registeredRelay != nil {
                // A stopped sidecar cannot sign a registry request. Never report remote success.
                throw MobilePairingWire.Failure.unavailable
            }
        } catch {
            await stop()
            throw error
        }
    }

    func stop() async {
        state.cancel()
        if let id = pendingReply?.id { finish(id, .init(result: .unavailable)) }
        gate.clear()
        listener?.close()
        listener = nil
        sidecarPID = nil
        ready = nil
        let process = link
        link = nil
        for (_, session) in connections { session.transport.close() }
        connections.removeAll()
        await process?.stop()
    }

    private func manage(_ action: VMLinkManage.OneOf_Action, relay: String, link: MobileLinkProcess) async throws {
        let result = try await link.request(.manage(.with {
            $0.relayURL = relay
            $0.action = action
        }))
        guard case .ok(true) = result, self.link === link else { throw MobilePairingWire.Failure.unavailable }
    }

    private func startIfNeeded(host: HostContext, enroll: Bool = true) async throws -> VMLinkReady {
        if let ready { return ready }
        guard !configuring, let executable else { throw MobilePairingWire.Failure.unavailable }
        configuring = true
        defer { configuring = false }

        // Never re-expose an endpoint revoked in this host if the earlier
        // Keychain write failed. Recover durability before opening the sidecar.
        if grantsNeedPersisting {
            try save(state)
            grantsNeedPersisting = false
        }

        let key: Data
        if let existing = try vault.get("device-key") {
            guard let decoded = Data(base64Encoded: existing), decoded.count == MobilePairingWire.secretLength else {
                throw MobilePairingWire.Failure.malformed
            }
            key = decoded
        } else {
            key = try MobilePairingState.randomKey()
            try vault.set("device-key", value: key.base64EncodedString())
        }

        let listener = try UnixSocketListener(path: socketPath) { [weak self, weak host] fd, peer in
            let socket = MobileLinkSocket(fd)
            Task.detached { [weak self, weak host] in
                guard let self, let host else { return }
                await self.accept(socket: socket, peer: peer, host: host)
            }
        }
        self.listener = listener
        do {
            let process = try MobileLinkProcess(executable: executable)
            link = process
            sidecarPID = await process.pid
            if let relayURL { _ = try MobilePairingWire.Relay(url: relayURL) }
            let config = VMLinkConfigure.with {
                if let relayURL { $0.relays = [.with { $0.url = relayURL }] }
                $0.secretKey = key
                $0.allowed = state.devices.keys.sorted()
                $0.socket = socketPath
            }
            let event = try await process.request(.configure(config))
            guard case let .ready(info) = event, MobilePairingWire.endpointID(info.hostID),
                  self.link === process else { throw MobilePairingWire.Failure.unavailable }
            if enroll, let relay, !relay.enrollmentCode.isEmpty {
                try await manage(.register(.with { $0.invite = relay.enrollmentCode }), relay: relay.origin, link: process)
                try persistRelay(MobileRelayConfiguration(address: relay.origin, code: ""))
                relayRegistered = true
            } else if let relayURL = managedURL, let invite = try vault.get("relay-invite") {
                try await manage(.register(.with { $0.invite = invite }), relay: relayURL, link: process)
                try vault.delete("relay-invite")
                relayRegistered = true
            }
            ready = info
            for id in state.devices.keys { gate.renew(id) }
            return info
        } catch {
            await stop()
            throw error
        }
    }

    private func accept(socket: MobileLinkSocket, peer: PeerIdentity, host: HostContext) async {
        guard case let .localUser(uid, pid) = peer.kind, uid == geteuid(), let pid,
              pid == sidecarPID, ready != nil else { return }
        // Blocking reads belong to the detached queue, not the actor executor.
        let bytes = try? await Task.detached {
            try socket.packet(maxCount: 4_096, deadline: .now + .seconds(3))
        }.value
        guard pid == sidecarPID, let bytes,
              let header = try? VMLinkStreamHeader(serializedBytes: bytes),
              MobilePairingWire.endpointID(header.endpointID) else { return }
        #if DEBUG
        if relayURL != nil, [MobilePairingWire.pairingALPN, MobilePairingWire.messagingALPN].contains(header.alpn),
           ["relay", "direct", "unknown"].contains(header.path) {
            FileHandle.standardError.write(Data("mobile: \(header.alpn) path=\(header.path)\n".utf8))
        }
        #endif
        switch header.alpn {
        case MobilePairingWire.pairingALPN:
            let packet = try? await Task.detached {
                try socket.packet(maxCount: MobilePairingWire.maxFrameBytes, deadline: .now + .seconds(8))
            }.value
            guard pid == sidecarPID, let packet else { return }
            let reply = await pair(packet, peerID: header.endpointID)
            _ = try? await Task.detached { try socket.reply(reply) }.value
        case MobilePairingWire.messagingALPN:
            let id = header.endpointID
            guard let grant = state.devices[id]?.grant, let generation = gate.generation(id),
                  let transport = try? socket.adopt(peerID: id) else { return }
            let session = UUID()
            connections[session] = (id, transport, nil)
            let gate = self.gate
            let connection = MobileRemoteGateway(transport: transport, host: host, deviceID: id, grant: grant,
                                                 permitted: { gate.generation(id) == generation })
            await connection.run { client in
                await self.registerClient(client, session: session)
            }
            connections.removeValue(forKey: session)
        default: break
        }
    }

    private func pair(_ payload: Data, peerID: String) async -> MobilePairingWire.Reply {
        guard !windowInProgress, !deciding, pendingReply == nil else { return .init(result: .denied) }
        let candidate: MobilePairingState.Pending
        do {
            let request = try MobilePairingWire.decodePayload(MobilePairingWire.Request.self, from: payload)
            candidate = try state.claim(request, peerID: peerID)
        } catch MobilePairingWire.Failure.unsupportedVersion {
            return .init(result: .unsupportedVersion)
        } catch MobilePairingWire.Failure.expired {
            return .init(result: .expired)
        } catch MobilePairingWire.Failure.denied {
            return .init(result: .denied)
        } catch {
            return .init(result: .invalid)
        }
        return await withCheckedContinuation { reply in
            let timer = Task { [weak self] in
                do { try await Task.sleep(until: candidate.expiresAt, clock: .continuous) }
                catch { return }
                await self?.expire(candidate.id)
            }
            pendingReply = PendingReply(id: candidate.id, continuation: reply, timer: timer)
        }
    }

    private func expire(_ id: UUID) {
        guard pendingReply?.id == id else { return }
        state.cancel()
        finish(id, .init(result: .expired))
    }

    private func finish(_ id: UUID, _ reply: MobilePairingWire.Reply) {
        guard let pending = pendingReply, pending.id == id else { return }
        pendingReply = nil
        pending.timer.cancel()
        pending.continuation.resume(returning: reply)
    }

    // A force-quit can leave a subscription alive until QUIC times out.
    // Retire only stale connections of this already authenticated device,
    // preserving the current launch's concurrent subscription and request.
    private func registerClient(_ client: UUID, session: UUID) {
        guard let id = connections[session]?.id else { return }
        connections[session]?.client = client
        for other in connections.values where other.id == id && other.client != nil && other.client != client {
            other.transport.close()
        }
    }

    private func closeSessions(for id: String) {
        for session in connections.values where session.id == id { session.transport.close() }
    }

    private func load() throws {
        guard !loaded else { return }
        if managedURL == nil, let json = try vault.get(Self.relayKey) {
            let pair = try JSONDecoder().decode([String].self, from: Data(json.utf8))
            guard pair.count == 2 else { throw MobilePairingWire.Failure.malformed }
            relay = try MobileRelayConfiguration(address: pair[0], code: pair[1])
        }
        if let json = try vault.get("device-grants") {
            state = try MobilePairingState(devices: JSONDecoder().decode([MobilePairingState.Device].self, from: Data(json.utf8)))
        }
        loaded = true
    }

    private func save(_ state: MobilePairingState) throws {
        let bytes = try JSONEncoder().encode(state.devices.values.sorted { $0.endpointID < $1.endpointID })
        try vault.set("device-grants", value: String(decoding: bytes, as: UTF8.self))
    }
}
