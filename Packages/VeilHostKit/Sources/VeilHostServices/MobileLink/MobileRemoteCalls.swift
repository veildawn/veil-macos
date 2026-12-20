import Foundation
import os

final class MobileRemoteCalls: Sendable {
    static let maxOutstanding = 16
    static let maxConcurrentReads = 4

    private struct State {
        var outstanding: Set<UInt64> = []
        var running: [UInt64: Task<Void, Never>] = [:]
        var cancelled: Set<UInt64> = []
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func admit(_ id: UInt64) -> Bool {
        state.withLock { state in
            !state.closed && state.outstanding.count < Self.maxOutstanding && state.outstanding.insert(id).inserted
        }
    }

    func start(_ id: UInt64, _ body: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        state.withLock { state in
            guard !state.closed, state.cancelled.remove(id) == nil else {
                state.outstanding.remove(id)
                return nil
            }
            let task = Task { await body() }
            state.running[id] = task
            return task
        }
    }

    func finish(_ id: UInt64) {
        state.withLock { state in
            state.outstanding.remove(id)
            state.running[id] = nil
            state.cancelled.remove(id)
        }
    }

    func cancel(_ id: UInt64) {
        let task = state.withLock { state -> Task<Void, Never>? in
            guard state.outstanding.contains(id) else { return nil }
            if let task = state.running[id] { return task }
            state.cancelled.insert(id)
            return nil
        }
        task?.cancel()
    }

    func close() {
        let tasks = state.withLock { state -> [Task<Void, Never>] in
            state.closed = true
            return Array(state.running.values)
        }
        tasks.forEach { $0.cancel() }
    }
}
