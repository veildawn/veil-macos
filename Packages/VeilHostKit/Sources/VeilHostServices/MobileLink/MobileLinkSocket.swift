import Darwin
import Foundation
import os
import VeilProtocol
import VeilTransport

/// Owns a same-UID accepted descriptor until its verified prefix has been read.
final class MobileLinkSocket: Sendable {
    private static let io = DispatchQueue(label: "com.veildawn.veil.veild.link-preface", attributes: .concurrent)
    private let descriptor: OSAllocatedUnfairLock<Int32?>

    init(_ fd: Int32) { descriptor = .init(initialState: fd) }
    deinit { close() }

    func close() {
        let fd = descriptor.withLock { value -> Int32? in
            defer { value = nil }
            return value
        }
        if let fd { Darwin.close(fd) }
    }

    func adopt(peerID: String) throws -> FramedConnection {
        let fd = descriptor.withLock { value -> Int32? in
            defer { value = nil }
            return value
        }
        guard let fd else { throw MobilePairingWire.Failure.unavailable }
        return FramedConnection(fd: fd, peer: PeerIdentity(.device(id: peerID)), maxPendingBytes: 8 << 20,
                                maxInboundFrames: 32)
    }

    func packet(maxCount: Int, deadline: ContinuousClock.Instant) async throws -> Data {
        try await Self.blocking { try self.readPacket(maxCount: maxCount, deadline: deadline) }
    }

    func reply(_ reply: MobilePairingWire.Reply) async throws {
        try await Self.blocking { try self.write(reply) }
    }

    private static func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            io.async { continuation.resume(with: Result { try body() }) }
        }
    }

    private func readPacket(maxCount: Int, deadline: ContinuousClock.Instant) throws -> Data {
        let header = try read(count: 4, deadline: deadline)
        let bytes = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...maxCount).contains(bytes) else { throw MobilePairingWire.Failure.malformed }
        return try read(count: bytes, deadline: deadline)
    }

    private func read(count: Int, deadline: ContinuousClock.Instant) throws -> Data {
        guard let fd = descriptor.withLock({ $0 }) else { throw MobilePairingWire.Failure.unavailable }
        var output = Data(count: count)
        try output.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                guard .now < deadline else { throw MobilePairingWire.Failure.unavailable }
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, 100)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { throw MobilePairingWire.Failure.unavailable }
                let amount = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), count - offset)
                if amount < 0 && errno == EINTR { continue }
                guard amount > 0 else { throw MobilePairingWire.Failure.unavailable }
                offset += amount
            }
        }
        return output
    }

    private func write(_ reply: MobilePairingWire.Reply) throws {
        guard let fd = descriptor.withLock({ $0 }) else { throw MobilePairingWire.Failure.unavailable }
        let packet = try MobilePairingWire.encodeFrame(reply)
        let deadline = ContinuousClock.now + .seconds(2)
        try packet.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard .now < deadline else { throw MobilePairingWire.Failure.unavailable }
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, 100)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { throw MobilePairingWire.Failure.unavailable }
                let amount = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, MSG_DONTWAIT)
                if amount < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard amount > 0 else { throw MobilePairingWire.Failure.unavailable }
                offset += amount
            }
        }
        // Give the sidecar an orderly EOF after the complete reply.
        _ = shutdown(fd, SHUT_WR)
    }
}
