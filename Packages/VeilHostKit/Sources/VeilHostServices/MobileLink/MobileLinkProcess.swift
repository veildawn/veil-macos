import Darwin
import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

/// A private pair of anonymous pipes to a single owned veil-link process.
actor MobileLinkProcess {
    enum Fault: Error { case stopped, rejected, malformed, timedOut, notExecutable }
    typealias Result = VMLinkEvent.OneOf_Result

    struct PacketDecoder {
        static let maxPacket = 65_536
        private var buffer = Data()

        mutating func append(_ chunk: Data) { buffer.append(chunk) }

        mutating func next() throws -> Data? {
            guard buffer.count >= 4 else { return nil }
            let start = buffer.startIndex
            let length = buffer[start..<start + 4].reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.maxPacket).contains(length) else { throw Fault.malformed }
            guard buffer.count >= 4 + length else { return nil }
            let packet = buffer.subdata(in: (start + 4)..<(start + 4 + length))
            buffer.removeSubrange(start..<(start + 4 + length))
            return packet
        }
    }

    private let child: ChildProcess
    private let observer: (any ProcessObserver)?
    private var reader: Task<Void, Never>?
    private var pending: [UInt64: CheckedContinuation<Result, any Error>] = [:]
    private var serial: UInt64 = 0
    private var ended = false

    private var relayState: VMLinkRelayState?
    private let started = ContinuousClock.now

    func connection(to origin: String?) -> VPMobileRemoteStatusResponse.RelayConnection? {
        guard !ended else { return nil }
        guard let origin else { return .offline }
        guard let relayState, relayState.url == origin else {
            // No home relay may be selected while the network is offline.
            return started.duration(to: .now) < .seconds(10) ? .connecting : .unavailable
        }
        if relayState.connected { return .connected }
        if relayState.reason == "access_denied" { return .denied }
        return relayState.reason.isEmpty ? .connecting : .unavailable
    }

    nonisolated var pid: Int32 { child.pid }

    init(executable: URL, observer: (any ProcessObserver)? = nil) throws {
        guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw Fault.notExecutable
        }
        let child = try ChildProcess(executable: executable.path, arguments: [], environment: ["PATH": "/usr/bin:/bin"], directory: nil)
        self.child = child
        self.observer = observer
        observer?.started(child.stamp, kind: "veil-link", owner: "mobile-link")
        Task.detached { for await _ in child.stderr {} }
    }

    func request(_ operation: VMLinkCommand.OneOf_Operation) async throws -> Result {
        guard !ended else { throw Fault.stopped }
        if reader == nil {
            let output = child.stdout
            reader = Task.detached { [weak self] in
                var decoder = PacketDecoder()
                do {
                    for await chunk in output {
                        decoder.append(chunk)
                        while let packet = try decoder.next() {
                            await self?.receive(try VMLinkEvent(serializedBytes: packet))
                        }
                    }
                } catch {}
                await self?.stop()
            }
        }
        serial &+= 1
        let id = serial
        let payload = try VMLinkCommand.with {
            $0.id = id
            $0.operation = operation
        }.serializedData()
        guard !payload.isEmpty, payload.count <= PacketDecoder.maxPacket else { throw Fault.malformed }
        var length = UInt32(payload.count).bigEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }

        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            await self?.timeout(id)
        }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                guard !ended, !Task.isCancelled else { return result.resume(throwing: CancellationError()) }
                pending[id] = result
                // A dead sidecar must only fail this call, never signal the host.
                guard child.write(header + payload) else {
                    pending.removeValue(forKey: id)?.resume(throwing: Fault.stopped)
                    return stop()
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func receive(_ event: VMLinkEvent) {
        if event.id == 0 {
            if case let .relay(state) = event.result { relayState = state }
            return
        }
        guard let waiter = pending.removeValue(forKey: event.id) else { return }
        guard let result = event.result else { return waiter.resume(throwing: Fault.malformed) }
        switch result {
        case .error(let code):
            // Never forward arbitrary link output or server text to the client.
            switch code {
            case "management_unreachable", "management_denied", "management_failed", "invalid_ticket":
                waiter.resume(throwing: DomainError(VPErrorCode.mobileActionFailed, ["reason": code]))
            default:
                waiter.resume(throwing: Fault.rejected)
            }
        default:
            waiter.resume(returning: result)
        }
    }

    private func cancel(_ id: UInt64) {
        pending.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func timeout(_ id: UInt64) {
        guard let waiter = pending.removeValue(forKey: id) else { return }
        waiter.resume(throwing: Fault.timedOut)
        // A timed-out command might already have changed policy. Close the
        // endpoint instead of guessing whether it still admits a device.
        stop()
    }

    func stop() {
        guard !ended else { return }
        ended = true
        reader?.cancel()
        reader = nil
        for waiter in pending.values { waiter.resume(throwing: Fault.stopped) }
        pending.removeAll()
        let child = child, observer = observer
        child.closeStdin()
        child.signalGroup(SIGTERM)
        Task.detached {
            _ = await child.wait(timeout: .seconds(2))
            child.signalGroup(SIGKILL)
            _ = await child.wait()
            observer?.exited(child.stamp)
        }
    }
}
