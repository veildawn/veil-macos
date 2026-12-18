import CryptoKit
import Foundation
import Security
import VeilProtocol

/// Pure pairing decisions, kept under the owner actor's isolation. Neither a
/// relay grant nor a successful secret check approves a device on this Mac.
struct MobilePairingState: Sendable {
    struct Device: Codable, Sendable, Equatable {
        let endpointID: String
        let name: String
        let grant: MobilePairingWire.Grant
        // nil preserves registry cleanup for grants written by previous builds.
        var directOnly: Bool?
    }

    struct Pending: Sendable, Equatable {
        let id: UUID
        let device: Device
        let expiresAt: ContinuousClock.Instant
    }

    private struct Window: Sendable {
        let digest: Data
        let grant: MobilePairingWire.Grant
        let expiresAt: ContinuousClock.Instant
        let offersRelay: Bool
        var attempts: Int
    }

    static let lifetime: Duration = .seconds(300)
    private var window: Window?
    private(set) var pending: Pending?
    private(set) var devices: [String: Device]

    init(devices: [Device] = []) throws {
        var indexed: [String: Device] = [:]
        for device in devices {
            guard MobilePairingWire.endpointID(device.endpointID), MobilePairingWire.label(device.name),
                  device.grant.isValid, indexed.updateValue(device, forKey: device.endpointID) == nil
            else { throw MobilePairingWire.Failure.malformed }
        }
        self.devices = indexed
    }

    /// The raw random bytes are displayed once in the QR and immediately
    /// replaced in memory by their digest. No plaintext invite in Keychain.
    mutating func begin(hostID: String, hostName: String, addresses: [String],
                        relay: MobilePairingWire.Relay? = nil, hostModel: String? = nil, grant: MobilePairingWire.Grant,
                        now: ContinuousClock.Instant = .now,
                        lifetime: Duration = Self.lifetime) throws -> MobilePairingWire.Invite {
        guard grant.isValid, lifetime > .zero, lifetime <= Self.lifetime,
              pending == nil
        else { throw MobilePairingWire.Failure.unavailable }
        let secret = try Self.randomKey()
        let invite = try MobilePairingWire.Invite(hostID: hostID, hostName: hostName,
                                               secret: secret, addresses: addresses, relay: relay, hostModel: hostModel).validated()
        window = Window(digest: Self.digest(secret), grant: grant, expiresAt: now + lifetime,
                        offersRelay: relay != nil, attempts: 5)
        return invite
    }

    /// Only the iroh-authenticated channel supplies the endpoint ID.
    /// A correct token is consumed before the local prompt is presented.
    mutating func claim(_ request: MobilePairingWire.Request, peerID: String,
                        now: ContinuousClock.Instant = .now) throws -> Pending {
        guard MobilePairingWire.endpointID(peerID) else { throw MobilePairingWire.Failure.unauthorized }
        _ = try request.validated()
        guard var running = window, pending == nil, running.expiresAt > now else {
            if window?.expiresAt ?? now <= now { window = nil }
            throw MobilePairingWire.Failure.expired
        }
        running.attempts -= 1
        guard Self.equalDigest(running.digest, Self.digest(request.inviteSecret)) else {
            window = running.attempts > 0 ? running : nil
            throw MobilePairingWire.Failure.denied
        }
        window = nil
        let candidate = Pending(id: UUID(),
                                device: Device(endpointID: peerID, name: request.deviceName, grant: running.grant,
                                               directOnly: !running.offersRelay || request.directOnly == true),
                                expiresAt: running.expiresAt)
        pending = candidate
        return candidate
    }

    /// Reads the exact pending local approval. A successful persistence and
    /// sidecar allow must happen before `record`, not inside the network call.
    mutating func takeDecision(id: UUID, now: ContinuousClock.Instant = .now) throws -> Device {
        guard let candidate = pending, candidate.id == id else { throw MobilePairingWire.Failure.expired }
        pending = nil
        guard candidate.expiresAt > now else { throw MobilePairingWire.Failure.expired }
        return candidate.device
    }

    mutating func cancel() {
        window = nil
        pending = nil
    }

    mutating func record(_ device: Device) { devices[device.endpointID] = device }

    mutating func setAccess(_ access: VPMobileAccess, for id: String, details: Bool? = nil, media: Bool? = nil) throws {
        guard let device = devices[id], pending?.device.endpointID != id else {
            throw MobilePairingWire.Failure.unavailable
        }
        let grant: MobilePairingWire.Grant
        if let media {
            guard access == .unspecified, details == nil else { throw MobilePairingWire.Failure.unauthorized }
            grant = device.grant.allowingMedia(media)
        } else if let details {
            guard access == .unspecified else { throw MobilePairingWire.Failure.unauthorized }
            grant = device.grant.allowingDetails(details)
        } else {
            grant = try device.grant.changingAccess(to: access)
        }
        devices[id] = Device(endpointID: id, name: device.name, grant: grant, directOnly: device.directOnly)
    }

    @discardableResult
    mutating func revoke(_ endpointID: String) -> Device? {
        if pending?.device.endpointID == endpointID { pending = nil }
        return devices.removeValue(forKey: endpointID)
    }

    static func randomKey() throws -> Data {
        var bytes = Data(count: MobilePairingWire.secretLength)
        let status = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard status == errSecSuccess else { throw MobilePairingWire.Failure.unavailable }
        return bytes
    }

    private static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private static func equalDigest(_ first: Data, _ second: Data) -> Bool {
        guard first.count == second.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(first, second) { difference |= left ^ right }
        return difference == 0
    }
}
