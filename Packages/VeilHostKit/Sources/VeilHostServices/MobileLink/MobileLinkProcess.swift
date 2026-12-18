import Darwin
import Foundation
import SwiftProtobuf
import VeilProtocol

/// A private pair of anonymous pipes to a single owned veil-link process.
actor MobileLinkProcess {
    enum Fault: Error { case stopped, rejected, malformed, timedOut, notExecutable }
    typealias Result = VMLinkEvent.OneOf_Result

    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private var reader: Task<Void, Never>?
    private var pending: [UInt64: CheckedContinuation<Result, any Error>] = [:]
    private var serial: UInt64 = 0
    private var ended = false

    var pid: Int32 { process.processIdentifier }

    init(executable: URL) throws {
        guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw Fault.notExecutable
        }
        let process = Process()
        let stdin = Pipe(), stdout = Pipe()
        process.executableURL = executable
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.environment = ["PATH": "/usr/bin:/bin"]
        try process.run()
        self.process = process
        self.input = stdin.fileHandleForWriting
        self.output = stdout.fileHandleForReading
        // A dead sidecar must only fail this call, never signal the host.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func request(_ operation: VMLinkCommand.OneOf_Operation) async throws -> Result {
        guard !ended else { throw Fault.stopped }
        if reader == nil {
            let output = output
            reader = Task.detached { [weak self] in
                do {
                    while !Task.isCancelled {
                        let event = try VMLinkEvent(serializedBytes: Self.readPacket(output))
                        if event.id != 0 { await self?.receive(event) }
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
        guard !payload.isEmpty, payload.count <= 65_536 else { throw Fault.malformed }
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
                do { try input.write(contentsOf: header + payload) }
                catch {
                    pending.removeValue(forKey: id)?.resume(throwing: Fault.stopped)
                    stop()
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func receive(_ event: VMLinkEvent) {
        guard let waiter = pending.removeValue(forKey: event.id) else { return }
        guard let result = event.result else { return waiter.resume(throwing: Fault.malformed) }
        if case .error = result { waiter.resume(throwing: Fault.rejected) }
        else { waiter.resume(returning: result) }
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
        try? input.close()
        if process.isRunning { process.terminate() }
        try? output.close()
        reader?.cancel()
        reader = nil
        for waiter in pending.values { waiter.resume(throwing: Fault.stopped) }
        pending.removeAll()
    }

    private static func readPacket(_ handle: FileHandle) throws -> Data {
        let header = try read(handle, count: 4)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...65_536).contains(length) else { throw Fault.malformed }
        return try read(handle, count: length)
    }

    private static func read(_ handle: FileHandle, count: Int) throws -> Data {
        var result = Data(capacity: count)
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty
            else { throw Fault.stopped }
            result.append(chunk)
        }
        return result
    }
}
