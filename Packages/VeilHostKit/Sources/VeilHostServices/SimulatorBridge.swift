import CVeilSimulator
import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// Entry point for a private, stdio-only veild child. Xcode's simulator
/// classes never enter the long-lived host or the Mac window process.
public enum SimulatorBridge {
    public static func run(udid: UUID) async throws {
        let selected = try await CommandRunner.run("/usr/bin/xcode-select", ["-p"],
            environment: ProcessInfo.processInfo.environment, timeout: .seconds(4))
        guard selected.succeeded, selected.trimmedStdout.hasPrefix("/"),
              let display = VLSimulatorDisplay(developerDirectory: selected.trimmedStdout, udid: udid) else {
            throw DomainError(VPErrorCode.mobileUnavailable)
        }
        try serve(display)
    }

    private static func serve(_ display: VLSimulatorDisplay) throws {
        let writer = Writer()
        var decoder = FrameDecoder(maxFrameBytes: 8 << 10)
        var active: (id: UInt64, task: Task<Void, Never>)?
        let working = DispatchGroup()
        defer {
            // Release a held finger or key even if the parent closes its pipe.
            active?.task.cancel()
            _ = working.wait(timeout: .now() + 1)
        }
        while true {
            let data = autoreleasepool { FileHandle.standardInput.availableData }
            if data.isEmpty { return }
            decoder.append(data)
            while let frame = try decoder.next() {
                if case let .cancel(cancel) = frame.kind {
                    if active?.id == cancel.id { active?.task.cancel() }
                    continue
                }
                guard case let .request(request) = frame.kind else { throw DomainError(VPErrorCode.invalidArgument) }
                do {
                    switch VPOperation(rawValue: request.op) {
                    case .mobilePreview:
                        let watch = try VPMobileWatch(serializedBytes: request.payload)
                        let data = try autoreleasepool {
                            guard let bytes = display.capture(after: watch.previousImageID, live: watch.livePreview) else {
                                throw DomainError(VPErrorCode.mobileUnavailable)
                            }
                            var image = VPMobileFrame()
                            if watch.livePreview {
                                guard bytes.count <= 6 << 20 else { throw DomainError(VPErrorCode.mobileActionFailed) }
                                image.previewJpeg = bytes
                            } else if !bytes.isEmpty {
                                image = try MobileFrames.decode(bytes)
                            }
                            image.width = display.width
                            image.height = display.height
                            image.frameID = display.displayID
                            image.imageID = display.imageID
                            image.simulatorInput = display.input != nil
                            return try image.serializedData()
                        }
                        try writer.reply(request.id, data)
                    case .mobileAction:
                        let action = try VPMobileAction(serializedBytes: request.payload)
                        guard let hid = display.input, display.isCurrentDisplay(action.frameID) else {
                            throw DomainError(VPErrorCode.mobileUnavailable)
                        }
                        let input = try SimulatorInput(action, width: display.width, height: display.height)
                        // The host permits one action at a time. Captures continue
                        // while a drag, a long press or typing is in progress.
                        guard working.wait(timeout: .now()) == .success else { throw DomainError(VPErrorCode.threadBusy) }
                        working.enter()
                        active = (request.id, Task.detached {
                            let success: Bool
                            do { try await input.send(to: hid); success = !Task.isCancelled }
                            catch { success = false }
                            working.leave()
                            try? writer.reply(request.id, success ? Data() : nil)
                        })
                    default: throw DomainError(VPErrorCode.invalidArgument)
                    }
                } catch {
                    try writer.reply(request.id, nil)
                }
            }
        }
    }

    private final class Writer: Sendable {
        private let output = OSAllocatedUnfairLock()

        func reply(_ id: UInt64, _ data: Data?) throws {
            let frame = VPFrame.with {
                $0.response.id = id
                if let data { $0.response.ok = data }
                else { $0.response.error.code = VPErrorCode.mobileActionFailed }
            }
            let encoded = try FrameCodec.encode(frame)
            try output.withLock { try FileHandle.standardOutput.write(contentsOf: encoded) }
        }
    }
}
