import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// One child per visible simulator. The host sends only a watch or a
/// validated input on private pipes. No paths or device IDs come from VP.
final class SimulatorSession: Sendable {
    private typealias Replies = AsyncThrowingStream<Data, any Error>
    private struct State {
        var requests = [UInt64: Replies.Continuation]()
        var nextID: UInt64 = 0
        var inputID: UInt64?
        var lastUse = ContinuousClock.now
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let child: ChildProcess

    init(executable: String, target: MobileTarget, sdk: MobileTools) throws {
        guard target.info.kind == .simulator, let id = UUID(uuidString: target.address) else {
            throw DomainError(VPErrorCode.mobileUnavailable)
        }
        child = try ChildProcess(executable: executable, arguments: ["--simulator-bridge", id.uuidString],
                                 environment: sdk.environment, directory: "/")
        sdk.observer.started(child.stamp, kind: "mobile.simulator", owner: target.info.id)
        Task.detached { [child] in
            for await _ in child.stderr {}
            _ = await child.wait()
            sdk.observer.exited(child.stamp)
        }
        Task.detached { [weak self, child] in
            var decoder = FrameDecoder()
            defer { self?.close() }
            do {
                for await data in child.stdout {
                    decoder.append(data)
                    while let frame = try decoder.next() {
                        guard case let .response(response) = frame.kind else { return }
                        self?.receive(response)
                    }
                }
            } catch { return }
        }
    }

    deinit { close() }

    func canReap(granted: Bool) -> Bool {
        state.withLock { $0.closed || (!granted && $0.requests.isEmpty && $0.lastUse.duration(to: .now) > .seconds(15)) }
    }

    func capture(after imageID: String, live: Bool) async throws -> VPMobileFrame {
        let watch = VPMobileWatch.with { $0.previousImageID = imageID; $0.livePreview = live }
        let stream = try start(.mobilePreview, payload: watch.serializedData())
        let frame = try VPMobileFrame(serializedBytes: await Self.reply(stream))
        guard !frame.frameID.isEmpty, !frame.imageID.isEmpty, frame.width > 0, frame.height > 0,
              !(live ? frame.previewJpeg : frame.png).isEmpty || frame.imageID == imageID else { throw DomainError(VPErrorCode.mobileActionFailed) }
        return frame
    }

    /// Start synchronously on the controller actor so a takeover cannot
    /// slip between the final authorization check and writing the input.
    func send(_ action: VPMobileAction, lease: MobileLease, isolation: isolated MobileDevices) async throws {
        try Task.checkCancellation()
        var message = VPMobileAction()
        message.frameID = lease.displayID
        message.operation = action.operation
        message.x = action.x; message.y = action.y
        message.endX = action.endX; message.endY = action.endY
        message.durationMs = action.durationMs
        if action.operation == .text || action.operation == .hardwareKey { message.argument = action.argument }
        let stream = try start(.mobileAction, payload: message.serializedData())
        try await withTaskCancellationHandler {
            _ = try await Self.reply(stream)
        } onCancel: {
            self.cancelInput()
        }
    }

    private static func reply(_ stream: Replies) async throws -> Data {
        for try await data in stream { return data }
        throw DomainError(VPErrorCode.mobileActionFailed)
    }

    private func start(_ op: VPOperation, payload: Data) throws -> Replies {
        let (stream, continuation) = Replies.makeStream()
        let id = try state.withLock { state -> UInt64 in
            guard !state.closed, state.requests.count < 16 else { throw DomainError(VPErrorCode.mobileUnavailable) }
            state.nextID &+= 1
            let id = state.nextID
            state.requests[id] = continuation
            if op == .mobileAction { state.inputID = id }
            state.lastUse = .now
            return id
        }
        let request = VPFrame.with {
            $0.request.id = id
            $0.request.op = op.rawValue
            $0.request.payload = payload
        }
        guard let data = try? FrameCodec.encode(request, maxFrameBytes: 8 << 10), child.write(data) else {
            close()
            throw DomainError(VPErrorCode.mobileActionFailed)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, state.withLock({ $0.requests[id] != nil }) else { return }
            close()
        }
        return stream
    }

    private func receive(_ reply: VPResponse) {
        let pending = state.withLock { state in
            if state.inputID == reply.id { state.inputID = nil }
            return state.requests.removeValue(forKey: reply.id)
        }
        if case let .ok(data) = reply.result {
            pending?.yield(data)
            pending?.finish()
        } else {
            pending?.finish(throwing: DomainError(VPErrorCode.mobileActionFailed))
        }
    }

    func cancelInput() {
        guard let id = state.withLock({ $0.inputID }),
              let frame = try? FrameCodec.encode(.with({ $0.cancel.id = id })) else { return }
        if !child.write(frame) { close() }
    }

    func close() {
        let pending = state.withLock { state -> [Replies.Continuation]? in
            guard !state.closed else { return nil }
            state.closed = true
            defer { state.requests.removeAll(); state.inputID = nil }
            return Array(state.requests.values)
        }
        guard let pending else { return }
        child.closeStdin()
        for request in pending { request.finish(throwing: DomainError(VPErrorCode.mobileUnavailable)) }
        Task.detached { [child] in
            if await child.wait(timeout: .seconds(1)) == nil { await child.terminate(grace: .milliseconds(300)) }
        }
    }
}
