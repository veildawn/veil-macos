import VeilEngine
import VeilSystem

/// Some ACP peers renew shared credentials in the background at startup.
/// Neither the first protocol reply nor EOF is a refresh completion signal.
actor ACPStartup {
    typealias Wait = @Sendable (ChildProcess) async -> Void
    typealias Prepare = @Sendable (InstanceID, [String: String]) -> Wait?

    private let prepare: Prepare
    private var pending: [InstanceID: Task<Void, Never>] = [:]

    init(prepare: @escaping Prepare) { self.prepare = prepare }

    func launch(instance: InstanceID, environment: [String: String], spawn: @Sendable () throws -> ChildProcess) async throws -> Launch {
        // Recheck after suspension: another waiter may have started a new refresh.
        while let task = pending[instance] { await task.value }
        try Task.checkCancellation()
        let wait = prepare(instance, environment)
        let process = try spawn()
        guard let wait else { return Launch(process: process) }
        // Let chat proceed immediately. Only shutdown and the next launch need
        // the result. Cancellation of the caller must not interrupt persistence.
        let task = Task {
            await wait(process)
            pending[instance] = nil
        }
        pending[instance] = task
        return Launch(process: process, refresh: task)
    }

    struct Launch {
        let process: ChildProcess
        var refresh: Task<Void, Never>?
    }
}
