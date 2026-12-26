import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilProviders

extension HostContext {
    /// A cached catalog is useful for display but never evidence for this attempt.
    static func verifyProvider(_ target: String, previous: InstanceRecord, candidate: InstanceRecord,
                               probe: ProbeResult, harvester: CatalogHarvester,
                               previewEnvironment: [String: String]? = nil) async -> InstanceRecord? {
        guard !target.isEmpty, candidate.state.isRunnable else { return nil }
        var fresh = candidate
        fresh.models = probe.models
        fresh = await harvester.afterSetup(fresh, previewEnvironment: previewEnvironment)
        guard fresh.state.isRunnable, fresh.models.contains(where: { $0.providerID == target }) else { return nil }
        let other = previous.cachedModels(availableIn: candidate.capabilities).filter { $0.providerID != target }
        let preserveDefault = other.contains(where: \.isDefault)
        var added = fresh.models.filter { $0.providerID == target }
        if preserveDefault {
            for index in added.indices { added[index].isDefault = false }
        }
        fresh.models = other + added
        if fresh.slashCommands.isEmpty { fresh.slashCommands = previous.slashCommands }
        return fresh
    }

    func refreshModelCatalog(_ id: InstanceID) async throws {
        guard let record = await processor.read({ $0.instances[id] }) else { throw DomainError(VPErrorCode.providerNotFound) }
        guard let driver = drivers[record.driver], !driver.descriptor.isPlaceholder else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        guard !(await setup.isRunning(id)) else { throw DomainError(VPErrorCode.setupAlreadyRunning) }
        if driver.descriptor.supportsCatalogHarvest {
            return try await harvester.refresh(id)
        }

        // Some drivers publish models directly during the isolated probe.
        // Only the raw result proves a refresh, since merging may reuse a cache.
        try record.requireCatalogReady()
        let result = await Self.isolatedProbe(driver, record, library, observer: observer)
        guard !(await setup.isRunning(id)) else { throw DomainError(VPErrorCode.setupAlreadyRunning) }
        guard let current = await processor.read({ $0.instances[id] }) else { throw DomainError(VPErrorCode.providerNotFound) }
        try current.requireCatalogReady()
        guard current.environmentRevision == record.environmentRevision, current.checkedAt == record.checkedAt else {
            throw DomainError("provider.probe_failed", ["driver": record.driver])
        }
        let updated = Self.applying(result, to: current, entry: manifest.first { $0.driver == current.driver },
                                    latest: releases.latest(current.driver, path: result.executablePath))
        if updated.state == .error {
            throw result.error ?? DomainError("provider.probe_failed", ["driver": current.driver])
        }
        try await processor.submit(.updateInstances([updated]))
        try updated.requireCatalogReady()
        if result.models.isEmpty {
            throw result.error ?? DomainError(VPErrorCode.providerModelUnavailable, ["driver": current.driver])
        }
    }
}

private extension Capabilities {
    var customProviderIDs: Set<String> {
        Set(modelProviders.compactMap { $0.custom == nil ? nil : $0.id })
    }
}

extension InstanceRecord {
    // A Keychain item can disappear without a change to the library revision.
    func cachedModels(availableIn current: Capabilities) -> [ModelInfo] {
        let removed = capabilities.customProviderIDs.subtracting(current.customProviderIDs)
        guard !removed.isEmpty else { return models }
        return models.filter { model in !removed.contains(model.providerID ?? "") }
    }
}

private extension InstanceRecord {
    func matchesCatalogSource(_ other: InstanceRecord) -> Bool {
        driver == other.driver && version == other.version && executablePath == other.executablePath
            && environmentRevision == other.environmentRevision
            && capabilities.accountLoginTargets == other.capabilities.accountLoginTargets
            && capabilities.customProviderIDs == other.capabilities.customProviderIDs
    }

    func requireCatalogReady() throws {
        guard !state.isRunnable else { return }
        if let error { throw error }
        let code = switch state {
        case .notInstalled: VPErrorCode.providerNotInstalled
        case .notLoggedIn: VPErrorCode.providerNotLoggedIn
        case .versionTooLow: VPErrorCode.providerVersionTooLow
        case .unsupported: VPErrorCode.providerUnsupported
        case .installing, .loggingIn: VPErrorCode.setupAlreadyRunning
        default: VPErrorCode.setupNotReady
        }
        throw DomainError(code, ["driver": driver, "state": state.rawValue])
    }
}

/// One-shot model-catalog harvests for agents whose catalog exists only inside
/// a session (ACP, zcode): a short-lived scratch session reads it and closes
/// (see `ProviderDriver.harvestCatalog`). Periodic probes stay passive (PRV-06); harvesting
/// is a lifecycle action and fires only when
///   - an instance becomes runnable with no catalog yet (install, login — ONB-04),
///   - the user explicitly reloads one agent's catalog, or
///   - the CLI version changed (updates refresh the catalog — ONB-06).
/// Failures are throttled per host run so a signed-out or broken CLI is not
/// spawned on every probe.
actor CatalogHarvester {
    struct Hooks: Sendable {
        var instance: @Sendable (InstanceID) async -> InstanceRecord?
        var commit: @Sendable (InstanceRecord) async -> Void
        var environment: @Sendable (InstanceRecord) async throws -> [String: String]
        var observer: any ProcessObserver
    }

    /// Hard failures (spawn, protocol, sign-in) are not retried within this
    /// interval in one host run.
    static let retryInterval: TimeInterval = 20 * 60
    /// An empty catalog without an error is the agent's upstream being thin,
    /// not a local failure (grok's server-side list went empty for a signed-in
    /// account, 2026-12-12): retry sooner so a recovering upstream is picked up.
    static let emptyRetryInterval: TimeInterval = 5 * 60

    private let hooks: Hooks
    private let drivers: DriverRegistry
    private let scratchRoot: String
    private let retryInterval: TimeInterval
    private let emptyRetryInterval: TimeInterval
    private var attempts: [InstanceID: (date: Date, hard: Bool)] = [:]
    private var inFlight: [InstanceID: (task: Task<DomainError?, Never>, refreshSources: Bool)] = [:]
    private var afterSetupTasks: [InstanceID: Task<InstanceRecord, Never>] = [:]
    private var stopped = false
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "catalog-harvest")

    init(hooks: Hooks, drivers: DriverRegistry, scratchRoot: String,
         retryInterval: TimeInterval = CatalogHarvester.retryInterval, emptyRetryInterval: TimeInterval = CatalogHarvester.emptyRetryInterval) {
        self.hooks = hooks
        self.drivers = drivers
        self.scratchRoot = scratchRoot
        self.retryInterval = retryInterval
        self.emptyRetryInterval = emptyRetryInterval
    }

    /// Considers one freshly probed instance record. Cheap and non-blocking:
    /// the harvest itself runs in a detached task.
    nonisolated func consider(updated: InstanceRecord, previous: InstanceRecord?) {
        Task.detached { await self.evaluate(updated: updated, previous: previous) }
    }

    private func evaluate(updated: InstanceRecord, previous: InstanceRecord?) async {
        guard !stopped, updated.state.isRunnable,
              let driver = drivers[updated.driver], driver.descriptor.supportsCatalogHarvest else { return }
        let becameRunnable = previous?.state.isRunnable == false
        let versionChanged = updated.version != nil && previous?.version != nil && updated.version != previous?.version
        let accountRouteChanged = (previous?.capabilities.accountLoginTargets ?? [:]) != updated.capabilities.accountLoginTargets
            || (previous?.capabilities.customProviderIDs ?? []) != updated.capabilities.customProviderIDs
            || (previous?.state == .loggingIn && !updated.capabilities.accountLoginTargets.isEmpty)
            || previous?.authMode != updated.authMode
            || previous?.proxyConfig != updated.proxyConfig
        let needsSlashCommands = updated.slashCommands.isEmpty && driver.descriptor.harvestsSlashCommands
        guard updated.models.isEmpty || versionChanged || accountRouteChanged || needsSlashCommands else { return }
        if let pending = inFlight[updated.id] {
            // An old session cannot supply a new account's catalog. Wait for
            // it to close before reusing this instance's scratch directory.
            guard versionChanged || accountRouteChanged else { return }
            _ = await pending.task.value
            guard let current = await hooks.instance(updated.id), current.state.isRunnable,
                  current.matchesCatalogSource(updated), !stopped, inFlight[updated.id] == nil else { return }
        }
        if becameRunnable || versionChanged || accountRouteChanged {
            attempts[updated.id] = nil
        } else if let last = attempts[updated.id] {
            let interval = last.hard ? retryInterval : emptyRetryInterval
            if Date().timeIntervalSince(last.date) < interval { return }
        }
        _ = start(updated.id, driver: driver, reuseOptions: !versionChanged && !accountRouteChanged && !becameRunnable)
    }

    /// Concurrent refreshes share a task. A lifecycle harvest may only read
    /// cached models, so let it finish before refreshing those caches.
    func refresh(_ id: InstanceID) async throws {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard let record = await hooks.instance(id) else { throw DomainError(VPErrorCode.providerNotFound) }
        try record.requireCatalogReady()
        guard let driver = drivers[record.driver], driver.descriptor.supportsCatalogHarvest else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        while driver.descriptor.refreshesCatalogSources, let pending = inFlight[id], !pending.refreshSources {
            _ = await pending.task.value
            guard let current = await hooks.instance(id), current.matchesCatalogSource(record) else {
                throw DomainError("provider.probe_failed", ["driver": record.driver])
            }
            try current.requireCatalogReady()
        }
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        if let error = await start(id, driver: driver, refreshSources: true).value { throw error }
    }

    func forget(_ id: InstanceID) async {
        attempts[id] = nil
        if let task = inFlight.removeValue(forKey: id)?.task {
            task.cancel()
            _ = await task.value
        }
        if let task = afterSetupTasks.removeValue(forKey: id) {
            task.cancel()
            _ = await task.value
        }
        let workspace = (scratchRoot as NSString).appendingPathComponent("catalog-harvest/" + id.rawValue)
        try? FileManager.default.removeItem(atPath: workspace)
    }

    func stop() async {
        stopped = true
        let running = inFlight.values.map(\.task)
        let after = Array(afterSetupTasks.values)
        for task in running { task.cancel() }
        for task in after { task.cancel() }
        for task in running { _ = await task.value }
        for task in after { _ = await task.value }
        inFlight.removeAll()
        afterSetupTasks.removeAll()
    }

    private func start(_ id: InstanceID, driver: any ProviderDriver, reuseOptions: Bool = true,
                       refreshSources: Bool = false) -> Task<DomainError?, Never> {
        if let task = inFlight[id]?.task { return task }
        attempts[id] = (Date(), hard: true)
        let task = Task { await run(id, driver: driver, reuseOptions: reuseOptions, refreshSources: refreshSources) }
        inFlight[id] = (task, refreshSources)
        return task
    }

    /// A login can unblock queued turns immediately. Publish the new account
    /// and its actual routes together, before the engine can start those turns.
    /// Explicit changes through the native terminal also bypass the cooldown.
    func afterSetup(_ record: InstanceRecord, previewEnvironment: [String: String]? = nil) async -> InstanceRecord {
        guard !stopped, record.state.isRunnable, let driver = drivers[record.driver], driver.descriptor.supportsCatalogHarvest else { return record }
        attempts[record.id] = nil
        if let task = inFlight[record.id]?.task { _ = await task.value }
        guard !stopped else { return record }
        afterSetupTasks[record.id]?.cancel()
        let task = Task<InstanceRecord, Never> {
            let result = await collect(record, driver: driver, previewEnvironment: previewEnvironment)
            var updated = record
            updated.models = result.models
            updated.slashCommands = result.slashCommands
            if let error = result.error {
                updated.state = error.code == VPErrorCode.providerNotLoggedIn ? .notLoggedIn : .error
                updated.error = error
            }
            return updated
        }
        afterSetupTasks[record.id] = task
        let updated = await task.value
        if afterSetupTasks[record.id] == task {
            afterSetupTasks[record.id] = nil
        }
        return updated
    }

    private func collect(_ record: InstanceRecord, driver: any ProviderDriver,
                         refreshSources: Bool = false,
                         previewEnvironment: [String: String]? = nil,
                         onPreliminary: (@Sendable (HarvestResult) async -> Void)? = nil) async -> HarvestResult {
        let workspace = (scratchRoot as NSString).appendingPathComponent("catalog-harvest/" + record.id.rawValue)
        do {
            try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
            let env: [String: String]
            if let previewEnvironment { env = previewEnvironment }
            else { env = try await hooks.environment(record) }
            let context = HarvestContext(instanceID: record.id, environment: env, executablePath: record.executablePath,
                                         workspacePath: workspace, processObserver: hooks.observer,
                                         refreshSources: refreshSources, onPreliminary: onPreliminary)
            return await driver.harvestCatalog(context)
        } catch let error as DomainError { return HarvestResult(models: [], error: error) }
        catch { return HarvestResult(models: [], error: DomainError(VPErrorCode.isolationFailed)) }
    }

    private static func merge(_ result: HarvestResult, into fresh: inout InstanceRecord, reuseOptions: Bool) {
        if !result.models.isEmpty {
            let previous = fresh.models
            fresh.models = result.models
            if reuseOptions, result.partialModelOptions {
                let known = Dictionary(previous.filter(\.effortOptionsKnown).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for index in fresh.models.indices where !fresh.models[index].effortOptionsKnown {
                    guard let prior = known[fresh.models[index].id] else { continue }
                    fresh.models[index].efforts = prior.efforts
                    fresh.models[index].defaultEffort = prior.defaultEffort
                    fresh.models[index].effortOptionsKnown = true
                }
            }
        }
        if !result.slashCommands.isEmpty {
            fresh.slashCommands = result.slashCommands
        }
    }

    private func commitPreliminary(_ result: HarvestResult, matching record: InstanceRecord, reuseOptions: Bool) async {
        guard !stopped, !Task.isCancelled, !result.models.isEmpty || !result.slashCommands.isEmpty else { return }
        guard var fresh = await hooks.instance(record.id), fresh.state.isRunnable, fresh.matchesCatalogSource(record) else { return }
        Self.merge(result, into: &fresh, reuseOptions: reuseOptions)
        await hooks.commit(fresh)
        log.info("harvest \(record.id.rawValue, privacy: .public) preliminary: \(result.models.count, privacy: .public) models, \(result.slashCommands.count, privacy: .public) commands")
    }

    private func run(_ id: InstanceID, driver: any ProviderDriver, reuseOptions: Bool, refreshSources: Bool) async -> DomainError? {
        defer { inFlight[id] = nil }
        guard let record = await hooks.instance(id), record.state.isRunnable else { return DomainError(VPErrorCode.providerNotFound) }
        let result = await collect(record, driver: driver, refreshSources: refreshSources, onPreliminary: { [weak self] preliminary in
            await self?.commitPreliminary(preliminary, matching: record, reuseOptions: reuseOptions)
        })
        guard !stopped, !Task.isCancelled else { return nil }
        guard var fresh = await hooks.instance(id) else { return DomainError(VPErrorCode.providerNotFound) }
        guard fresh.state.isRunnable, fresh.matchesCatalogSource(record) else {
            attempts[id] = nil
            return fresh.error ?? DomainError("provider.probe_failed", ["driver": record.driver])
        }
        if let error = result.error, error.code == VPErrorCode.providerNotLoggedIn {
            // The honest login state these agents only show when a session opens:
            // better on the card now than after the user's first turn fails.
            fresh.state = .notLoggedIn
            fresh.error = error
            fresh.models = []
            fresh.slashCommands = []
            attempts[id] = nil
            await hooks.commit(fresh)
            log.info("harvest \(id.rawValue, privacy: .public): not logged in")
        } else if !result.models.isEmpty || !result.slashCommands.isEmpty {
            Self.merge(result, into: &fresh, reuseOptions: reuseOptions)
            if !result.models.isEmpty && (!driver.descriptor.harvestsSlashCommands || !result.slashCommands.isEmpty) {
                attempts[id] = nil
            } else {
                attempts[id] = (Date(), hard: result.error != nil)
            }
            await hooks.commit(fresh)
            log.info("harvest \(id.rawValue, privacy: .public): \(result.models.count, privacy: .public) models, \(result.slashCommands.count, privacy: .public) commands")
        } else {
            attempts[id] = (Date(), hard: result.error != nil)
            log.info("harvest \(id.rawValue, privacy: .public) failed: \(result.error?.code ?? "empty catalog", privacy: .public)")
        }
        if result.models.isEmpty {
            return result.error ?? DomainError(VPErrorCode.providerModelUnavailable, ["driver": record.driver])
        }
        return result.error
    }
}
