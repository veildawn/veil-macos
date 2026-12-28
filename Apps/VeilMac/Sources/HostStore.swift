import AppKit
import Foundation
import Network
import Observation
import os
import UserNotifications
import SwiftProtobuf
import VeilClientRuntime
import VeilProtocol
import VeilTransport
import VeilUI

/// The app's single connection to the local host (§13.3: one reconnect owner,
/// backoff with a cap, subscriptions resumed from their cursors). Views read
/// state from here; user intents become VP calls. Nothing else touches the host.
@MainActor @Observable
final class HostStore {
    private(set) var defaultDelivery: VPDelivery = .steer
    enum Connection: Equatable { case connecting, connected, unreachable }

    private(set) var connectionError: VPVeilError?
    private(set) var connection: Connection = .connecting
    // The local host stays reachable when the Mac loses its network path.
    private(set) var networkOffline = false
    @ObservationIgnored private var networkTask: Task<Void, Never>?

    let shell = ShellStore()
    let agentLibrary = AgentLibraryModel()
    let usage = UsageStore()
    private(set) var refreshingCatalogs: Set<String> = []
    private(set) var catalogFailures: [String: String] = [:]
    let schedules = ScheduledTasksStore()
    let team = TeamStore()
    private(set) var hostName = ""
    private(set) var hostVersion = ""
    private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    var presentedError: VPVeilError?
    var pendingLifecycleUndo: UndoableLifecycleChange?
    var pendingTaskAcceptUndo: UndoableTaskAccept?
    var lifecycleRevision = 0
    var taskRevision = 0
    var pendingTaskControls: Set<String> = []
    var droppedURLsByThread: [String: [URL]] = [:]
    @ObservationIgnored private var undoDismissTask: Task<Void, Never>?
    @ObservationIgnored var taskAcceptUndoTask: Task<Void, Never>?
    /// Opens a main window when none is open; registered by an always-present view.
    @ObservationIgnored var openMainWindow: (() -> Void)?
    @ObservationIgnored let notifier = AttentionNotifier()
    @ObservationIgnored private var mountedThreads: [String: Int] = [:]
    @ObservationIgnored private var visibleThreads: [String: Int] = [:]
    @ObservationIgnored private var stoppedAt: [String: Date] = [:]

    @ObservationIgnored private var client: VPClient?
    @ObservationIgnored private var shellHost: VPHostInfo?
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// The live connection for surfaces (browser viewer); nil while disconnected.
    var surfaceClient: VPClient? { connection == .connected ? client : nil }
    /// Host and app share one VP schema (§11.4), so every host feature is
    /// available exactly while connected.
    var isConnected: Bool { connection == .connected }

    var orchestrationRevision = 0

    func orchestration(thread: String? = nil, project: String? = nil) async -> VPOrchestratorState? {
        guard isConnected else { return nil }
        return await call(.orchestratorGet, VPOrchestratorScope.with {
            $0.threadID = thread ?? ""
            $0.projectID = project ?? ""
        })
    }

    @ObservationIgnored private var threads: [String: ThreadStore] = [:]
    @ObservationIgnored private var cacheTrim: Task<Void, Never>?
    @ObservationIgnored private var memoryPressure: DispatchSourceMemoryPressure?
    @ObservationIgnored private var trimUntil = ContinuousClock.now
    @ObservationIgnored private var accessCounter: UInt64 = 0
    @ObservationIgnored private var lastAccessed: [String: UInt64] = [:]
    @ObservationIgnored private var evictedAt: [String: ContinuousClock.Instant] = [:]
    private static let log = Logger(subsystem: "com.veildawn.veil", category: "threads")
    @ObservationIgnored private let drafts = ThreadDraftRegistry()
    let requestDrafts = RequestDraftStore()
    private(set) var boardReceipts = BoardReceipts()
    @ObservationIgnored private var setups: [String: SetupStore] = [:]
    @ObservationIgnored private var wakeUp: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var backoffTask: Task<Void, Never>?
    @ObservationIgnored let socketPath = LocalEndpoint.resolvedSocketPath
    @ObservationIgnored private let appVersion = HostLauncher.appVersion

    func start() {
        guard loop == nil else { return }
        networkTask = Task { [weak self] in
            let monitor = NWPathMonitor()
            defer { monitor.cancel() }
            for await path in monitor {
                guard let self, !Task.isCancelled else { break }
                networkOffline = path.status == .unsatisfied
            }
        }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.memoryPressure != nil else { return }
                Self.log.info("memory pressure: releasing hidden pages and idle thread stores")
                // Hidden SwiftUI pages unmount on the following layout pass.
                self.trimUntil = .now + .seconds(10)
                self.trimThreadCache()
                await ConversationMemory.releaseCaches()
            }
        }
        memoryPressure = pressure
        pressure.activate()
        HostLauncher.startup.prepareOnLaunch()
        notifier.host = self
        notifier.refreshAuthorization()
        schedules.onRunFinished = { [weak self] task in
            self?.notifier.scheduledTaskFinished(task)
        }
        loop = Task { await run() }
    }

    func flushDrafts() async { await drafts.flush() }

    func stop() {
        networkTask?.cancel()
        networkTask = nil
        networkOffline = false
        memoryPressure?.cancel()
        memoryPressure = nil
        cacheTrim?.cancel()
        cacheTrim = nil
        drafts.attach(nil)
        loop?.cancel()
        loop = nil
        backoffTask?.cancel()
        backoffTask = nil
        wakeUp?.resume()
        wakeUp = nil
        agentLibrary.detach()
        usage.detach()
        schedules.detach()
        team.detach()
        for store in threads.values { store.detach() }
        for store in setups.values { store.detach() }
        client?.close()
        client = nil
    }

    func notificationsChanged() { notificationStatus = notifier.authorization }

    @ObservationIgnored private var onboardingClaimed = false

    /// Only one window shows the first-run guide on its own.
    func claimOnboarding() -> Bool {
        defer { onboardingClaimed = true }
        return !onboardingClaimed
    }

    // MARK: Attention (requirements §5.1)

    func threadAppeared(_ id: String) { visibleThreads[id, default: 0] += 1 }

    func threadDisappeared(_ id: String) {
        visibleThreads[id, default: 1] -= 1
        if visibleThreads[id] == 0 { visibleThreads[id] = nil }
    }

    // Background pages still own their subscription and draft bindings,
    // but only a foreground page should suppress attention notifications.
    func threadMounted(_ id: String) { mountedThreads[id, default: 0] += 1 }

    func threadUnmounted(_ id: String) {
        mountedThreads[id, default: 1] -= 1
        if mountedThreads[id] == 0 {
            mountedThreads[id] = nil
            if shell.threads[id] == nil, let store = threads.removeValue(forKey: id) {
                lastAccessed[id] = nil
                store.detach()
            }
            scheduleCacheTrim()
            drafts.pruneEmpty(except: Set(mountedThreads.keys))
        }
    }

    func draft(for threadID: String) -> ThreadDraftModel {
        drafts.draft(for: threadID)
    }

    /// The thread is on screen in a window of the frontmost app.
    func isShowing(_ id: String) -> Bool { NSApp.isActive && (visibleThreads[id] ?? 0) > 0 }

    /// The user pressed stop here; the resulting "finished" is not news.
    func wasStoppedRecently(_ id: String) -> Bool { stoppedAt[id].map { Date().timeIntervalSince($0) < 60 } ?? false }

    /// Brings the app forward on a thread (notification clicks).
    func show(thread: String) {
        NSApp.activate(ignoringOtherApps: true)
        // A standalone image preview can outlive all conversation windows.
        let hasWindow = WindowRegistry.frontmost != nil
        if !hasWindow { openMainWindow?() }
        guard !thread.isEmpty else { return }
        Task {
            // A window opened just now needs a moment before it can navigate.
            if !hasWindow { try? await Task.sleep(for: .milliseconds(400)) }
            NotificationCenter.default.post(name: .veilOpenThread, object: thread)
        }
    }

    /// Brings the app forward and opens TaskDetailView for a task (MAC-32 notification clicks).
    func show(task taskID: String) {
        NSApp.activate(ignoringOtherApps: true)
        let hasWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
        if !hasWindow { openMainWindow?() }
        guard !taskID.isEmpty else { return }
        Task {
            if !hasWindow { try? await Task.sleep(for: .milliseconds(400)) }
            NotificationCenter.default.post(name: .veilOpenTask, object: taskID)
        }
    }

        /// Brings the app forward on the Scheduled Tasks page (e.g. from Settings > Notifications).
        func showScheduledTasks() {
            NSApp.activate(ignoringOtherApps: true)
            let hasWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
            if !hasWindow { openMainWindow?() }
            Task {
                if !hasWindow { try? await Task.sleep(for: .milliseconds(400)) }
                NotificationCenter.default.post(name: .veilShowScheduled, object: nil)
            }
        }

    /// Skips the current backoff wait (user pressed Retry, app became active).
    func retryNow() {
        backoffTask?.cancel()
        backoffTask = nil
        wakeUp?.resume()
        wakeUp = nil
    }

    /// Confirms archiving an incompatible host database so `veild` can start fresh (HOST-08).
    func archiveIncompatibleDatabase() async throws -> String {
        let transport = try UnixSocketConnector.connect(path: socketPath)
        let maintenance = VPClient(transport: transport)
        defer { maintenance.close() }
        _ = try await maintenance.handshake(kind: .macApp, appVersion: appVersion)
        let response: VPHostDatabaseArchiveResponse = try await maintenance.call(.hostDatabaseArchive)
        connectionError = nil
        connection = .connecting
        retryNow()
        return response.archivedPath
    }

    private func run() async {
        var delay = Duration.milliseconds(250)
        while !Task.isCancelled {
            do {
                let (client, info) = try await connect()
                let connectedAt = ContinuousClock.now
                await follow(client, info: info)
                if connectedAt.duration(to: .now) >= .seconds(5) { delay = .milliseconds(250) }
            } catch {
                connectionError = SubscriptionFailure.describe(error, operation: "handshake")
            }
            guard !Task.isCancelled else { break }
            drafts.attach(nil)
            connection = .unreachable
            agentLibrary.detach()
            usage.detach()
            schedules.detach()
            team.detach()
            for store in threads.values { store.detach() }
            for store in setups.values { store.detach() }
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                wakeUp = continuation
                backoffTask = Task { [delay] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    self.retryNow()
                }
            }
            delay = min(delay * 2, .seconds(5))
        }
    }

    private func connect() async throws -> (VPClient, VPHostInfo) {
        if connection != .connected { connection = .connecting }
        let transport = try await HostLauncher.startup.connect(at: socketPath)
        let (client, info) = try await HostLauncher.openClient(transport, appVersion: appVersion)
        hostName = info.hostName
        hostVersion = info.appVersion
        self.client = client
        return (client, info)
    }

    private func follow(_ client: VPClient, info: VPHostInfo) async {
        connectionError = nil
        let canResume = shellHost?.hostID == info.hostID && shellHost?.startedAtMs == info.startedAtMs
        let stream = client.subscribe(.shellSubscribe, resume: canResume ? shell.cursor : 0)
        do {
            for try await item in stream.items {
                guard let update = try? VPShellUpdate(serializedBytes: item.payload), update.kind != nil else {
                    shellHost = nil
                    throw VPClient.Failure.unexpectedFrame
                }
                let before = shell.model
                shell.apply(update, seq: item.seq)
                let providersChanged: Bool
                if case let .delta(delta) = update.kind {
                    let deactivated = ThreadDismissal.deactivatedThreads(from: before, applying: update, to: shell.model)
                    if !deactivated.isEmpty { boardReceipts.retainThreads(Set(shell.threads.keys)) }
                    if !delta.removedProjectIds.isEmpty {
                        var closedByProjects: Set<String> = []
                        for projectID in delta.removedProjectIds {
                            let projectThreads = projectThreadIDs(for: projectID, shell: before)
                            closedByProjects.formUnion(projectThreads)
                            WindowRegistry.closeProject(projectID, threadIDs: projectThreads)
                        }
                        let remaining = deactivated.subtracting(closedByProjects)
                        if !remaining.isEmpty {
                            WindowRegistry.closeThreads(remaining)
                        }
                    } else if !deactivated.isEmpty {
                        WindowRegistry.closeThreads(deactivated)
                    }
                    providersChanged = !delta.providers.isEmpty || !delta.removedProviderIds.isEmpty
                    for id in delta.removedProviderIds {
                        setups.removeValue(forKey: id)?.detach()
                    }
                    notifier.shellChanged(from: before, to: shell.model, live: before.hasSnapshot)
                    if delta.threads.contains(where: { thread in
                        guard threads[thread.id] != nil, mountedThreads[thread.id] == nil else { return false }
                        let prior = before.threads[thread.id]
                        return prior?.status != thread.status || prior?.pendingRequests != thread.pendingRequests
                    }) { scheduleCacheTrim() }
                } else {
                    providersChanged = true
                    boardReceipts.retainThreads(Set(shell.threads.keys))
                    notifier.shellChanged(from: shell.model, to: shell.model, live: false)
                }
                for id in Array(threads.keys) where shell.threads[id] == nil && mountedThreads[id] == nil {
                    lastAccessed[id] = nil
                    threads.removeValue(forKey: id)?.detach()
                }
                let justConnected = connection != .connected
                if justConnected {
                    shellHost = info
                    connectionError = nil
                    connection = .connected
                    Task { _ = await loadSettings() }
                    notifier.hostConnected()
                    drafts.attach(client)
                    schedules.attach(client)
                    team.attach(client) { [weak self, weak client] failure in
                        guard let self, let client, self.client === client else { return }
                        self.connectionError = failure
                        client.close()
                    }
                    for store in threads.values { store.attach(client, hostStartedAtMs: info.startedAtMs) }
                    for store in setups.values { store.attach(client) }
                }
                if justConnected || providersChanged {
                    for id in Array(catalogFailures.keys) {
                        let current = shell.providers[id]
                        if justConnected || current?.isReady != true || before.providers[id]?.models != current?.models {
                            catalogFailures[id] = nil
                        }
                    }
                    syncUsage(with: client)
                    Task { await agentLibrary.load(self) }
                }
            }
            if connectionError == nil { connectionError = SubscriptionFailure.describe(nil, operation: "shell.subscribe") }
        } catch {
            if connectionError == nil { connectionError = SubscriptionFailure.describe(error, operation: "shell.subscribe") }
        }
        client.close()
        self.client = nil
    }

    func retryThread(_ store: ThreadStore) {
        if let client, let shellHost, isConnected { store.attach(client, hostStartedAtMs: shellHost.startedAtMs) }
    }

    // shellChanged subscribes all threads with pending requests. Rendering a card
    // must not start another subscription or update eviction order.
    func cachedThreadStore(for id: String) -> ThreadStore? { threads[id] }

    func threadStore(for id: String, fallback: VPThreadSummary? = nil) -> ThreadStore {
        accessCounter &+= 1
        lastAccessed[id] = accessCounter
        if let existing = threads[id] { return existing }
        // A presented conversation should never lose its store. If one was
        // evicted moments ago, the page is rebuilding from an empty snapshot.
        if let evicted = evictedAt.removeValue(forKey: id), let model = WindowRegistry.showingThread(id) {
            Self.log.notice("Rebuilding the store of a presented thread \(id, privacy: .public) evicted \(ContinuousClock.now - evicted) ago")
        }
        let store = ThreadStore(threadID: id, thread: shell.threads[id] ?? fallback)
        store.onChange = { [weak self] model in
            guard let self else { return }
            requestDrafts.reconcile(threadID: id, openRequests: model.openRequests, resolvedQuestions: model.resolvedQuestions)
            if shell.threads[id] != nil, boardReceipts[id] != model.recentDecisions,
               boardReceipts[id] != nil || !model.recentDecisions.isEmpty {
                boardReceipts.update(threadID: id, recent: model.recentDecisions)
            }
            notifier.threadChanged(model)
            if mountedThreads[id] == nil { scheduleCacheTrim() }
        }
        store.onError = { [weak self] in self?.presentedError = $0 }
        store.onDeactivate = { id in WindowRegistry.closeThreads([id]) }
        threads[id] = store
        if let client, let shellHost, connection == .connected { store.attach(client, hostStartedAtMs: shellHost.startedAtMs) }
        scheduleCacheTrim()
        return store
    }

    // Mount callbacks follow body evaluation. Coalesce switches and snapshot
    // bursts so we never detach the store being attached to a new window.
    private func scheduleCacheTrim() {
        guard cacheTrim == nil else { return }
        cacheTrim = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self else { return }
            self.cacheTrim = nil
            self.trimThreadCache()
        }
    }

    private func trimThreadCache() {
        var budget = ContinuousClock.now < trimUntil ? IdleThreadCacheBudget(slots: 0) : IdleThreadCacheBudget()
        // Mount callbacks follow body evaluation. After a wake or a display
        // reconfiguration a visible page can sit between onDisappear and
        // onAppear while a pressure trim runs; its selection still owns it.
        let idle = threads.keys.filter {
            mountedThreads[$0] == nil && visibleThreads[$0] == nil && WindowRegistry.showingThread($0) == nil
        }
            .sorted { lastAccessed[$0, default: 0] > lastAccessed[$1, default: 0] }
        var evicted: [String] = []
        for id in idle {
            guard let store = threads[id], !budget.keep(store.model, summary: shell.threads[id]) else { continue }
            lastAccessed[id] = nil
            threads.removeValue(forKey: id)?.detach()
            evictedAt[id] = .now
            evicted.append(id)
        }
        for id in evictedAt.keys.filter({ threads[$0] != nil }) { evictedAt[id] = nil }
        if !evicted.isEmpty {
            Self.log.debug("Evicted \(evicted.count) idle thread stores: \(evicted.joined(separator: ","), privacy: .public)")
        }
    }

    func setupStore(for instance: String) -> SetupStore {
        if let existing = setups[instance] { return existing }
        let store = SetupStore(instanceID: instance)
        setups[instance] = store
        if let client, connection == .connected { store.attach(client) }
        return store
    }

    private func syncUsage(with client: VPClient) {
        usage.sync(providers: Array(shell.providers.values)) { instanceID in
            try await client.call(.providerUsage, VPProviderUsageRequest.with { $0.instanceID = instanceID })
        }
    }

    var providerBalanceTargets: [ProviderUsageTarget] {
        ProviderUsageTarget.discover(instances: AgentOrder.sorted(shell.providers.values),
                                     sharedProviders: agentLibrary.catalog.sharedProviders)
    }

    func syncProviderBalances(refreshingSharedID: String? = nil) {
        guard let client, connection == .connected else { return }
        usage.syncProviderBalances(providerBalanceTargets, refreshingSharedID: refreshingSharedID) { requestID in
            try await client.call(.providerUsage, VPProviderUsageRequest.with { $0.instanceID = requestID })
        }
    }

    // MARK: Intents

    /// Runs a client intent; a failure becomes the window's alert and yields nil.
    @discardableResult
    func perform<T>(_ body: (VPClient) async throws -> T) async -> T? {
        guard let client else {
            presentedError = VPVeilError(code: VPErrorCode.connectionHostUnreachable)
            return nil
        }
        do {
            return try await body(client)
        } catch is CancellationError {
            // SwiftUI cancels the previous request when a view's task ID changes.
            return nil
        } catch let error as VPRemoteError {
            presentedError = error.error
        } catch VPClient.Failure.frameTooLarge {
            presentedError = VPVeilError(code: VPErrorCode.protocolFrameTooLarge)
        } catch {
            presentedError = VPVeilError(code: VPErrorCode.connectionClosed)
        }
        return nil
    }

    @discardableResult
    func call<Request, Response>(_ op: VPOp<Request, Response>, _ request: Request, commandID: String? = nil,
                                 as _: Response.Type = Response.self) async -> Response? {
        await perform { try await $0.call(op, request, commandID: commandID) }
    }

    /// A call whose failure the caller shows in place instead of as an alert.
    func request<Request, Response>(_ op: VPOp<Request, Response>, _ request: Request, commandID: String? = nil, as _: Response.Type = Response.self) async throws -> Response {
        guard let client else { throw VPRemoteError(code: VPErrorCode.connectionHostUnreachable) }
        do {
            return try await client.call(op, request, commandID: commandID)
        } catch let error as VPRemoteError {
            throw error
        } catch VPClient.Failure.frameTooLarge {
            throw VPRemoteError(code: VPErrorCode.protocolFrameTooLarge)
        } catch {
            throw VPRemoteError(code: VPErrorCode.connectionClosed)
        }
    }

    func readDiff(_ request: VPDiffReadRequest) async throws -> VPDiffReadResponse { try await self.request(.diffRead, request) }

    /// A scratch thread's folder becomes a project in place (HOST-03).
    @discardableResult
    func promote(thread: String) async -> String? {
        let response: VPProjectAddResponse? = await call(.threadPromote, VPThreadPromoteRequest.with { $0.threadID = thread })
        return response?.projectID
    }

    /// Dismiss only the interruption caused by a host restart.
    func dismissRestartInterruption(thread: String) async {
        await perform { try await $0.dismissRestartInterruption(thread: thread) }
    }

    func addProject(path: String) async -> String? {
        let response: VPProjectAddResponse? = await call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        return response?.projectID
    }

    @discardableResult
    func renameProject(id: String, name: String) async throws -> VPProject {
        let response: VPProjectUpdateResponse = try await request(.projectUpdate, VPProjectUpdateRequest.with {
            $0.projectID = id
            $0.name = name
        })
        return response.project
    }

    private func projectThreadIDs(for projectID: String, shell: ShellModel) -> Set<String> {
        var ids = Set(shell.threads.values.filter { $0.projectID == projectID }.map(\.id))
        for store in threads.values where store.thread?.projectID == projectID {
            ids.insert(store.threadID)
        }
        return ids
    }

    @discardableResult
    func deleteProject(id: String) async -> Bool {
        let projectThreads = projectThreadIDs(for: id, shell: shell.model)
        let result: VPEmpty? = await call(.projectDelete, VPProjectDeleteRequest.with { $0.projectID = id })
        if result != nil {
            WindowRegistry.closeProject(id, threadIDs: projectThreads)
            return true
        }
        return false
    }

    func createThread(_ request: VPThreadCreateRequest, commandID: String? = nil) async -> String? {
        let response: VPThreadCreateResponse? = await call(.threadCreate, request, commandID: commandID)
        return response?.threadID
    }

    func send(_ message: OutgoingMessage, from draft: ThreadDraftModel) async {
        let response: VPTurnSendResponse? = await call(.turnSend, message.request, commandID: message.id)
        draft.finish(message.id, accepted: response != nil)
    }

    /// Workspace paths matching a query, for `@file` completion (THR-04).
    func findFiles(thread: String, query: String) async -> VPFileFindResponse? {
        try? await request(.fileFind, VPFileFindRequest.with { $0.threadID = thread; $0.query = query; $0.limit = 8 })
    }

    /// Stores a file on the host for a message (THR-04).
    func uploadBlob(name: String, mediaType: String, data: Data) async -> VPAttachment? {
        let maxBlobBytes = 6 * 1024 * 1024
        guard data.count <= maxBlobBytes else {
            presentAttachmentTooLarge()
            return nil
        }
        return await call(.blobPut, VPBlobPutRequest.with {
            $0.fileName = name
            $0.mediaType = mediaType
            $0.data = data
        })
    }

    func presentAttachmentTooLarge() {
        presentedError = VPVeilError(code: VPErrorCode.attachmentTooLarge, args: ["limit_mb": "6"])
    }

    func interrupt(thread: String) async {
        stoppedAt[thread] = Date()
        await perform { try await $0.interrupt(thread: thread) }
    }

    @discardableResult
    func cancelQueuedTurn(thread: String, turnID: String, steer: Bool = false) async -> Bool {
        await perform { try await $0.cancelQueuedTurn(thread: thread, turn: turnID, steer: steer) } != nil
    }

    @discardableResult
    func respond(request: String, fromNotification: Bool = false, decision: VPDecision) async -> Bool {
        // Cards share their in-flight lock and inline error. Notification actions have no card.
        if fromNotification {
            return await perform { try await $0.respond(to: request, decision: decision, fromNotification: true) } != nil
        }
        guard let client, isConnected else { return false }
        do {
            try await client.respond(to: request, decision: decision)
            return true
        } catch {
            return false
        }
    }

    /// Model, effort and permission mode for the thread's next turn (MA-20, APR-01).
    func setSelection(thread: String, selection: VPModelSelection? = nil, runtimeMode: VPRuntimeMode? = nil) async {
        let _: VPEmpty? = await call(.threadSetSelection, VPThreadSetSelectionRequest.with {
            $0.threadID = thread
            if let selection { $0.selection = selection }
            if let runtimeMode { $0.runtimeMode = runtimeMode }
        })
    }

    /// Host settings (OPS-01): read from and written to the host only.
    func loadSettings() async -> VPHostSettings? {
        let settings: VPHostSettings? = try? await request(.settingsGet, VPEmpty())
        if let settings { defaultDelivery = settings.defaultDelivery }
        return settings
    }

    func saveSettings(_ settings: VPHostSettings) async -> VPHostSettings? {
        let saved: VPHostSettings? = await call(.settingsPut, VPSettingsPutRequest.with { $0.settings = settings })
        if let saved { defaultDelivery = saved.defaultDelivery }
        return saved
    }

    func revokeSurfaceGrant(kind: String, scope: String) async -> VPHostSettings? {
        await call(.settingsPut, VPSettingsPutRequest.with {
            $0.revokeGrants = [.with {
                $0.kind = kind
                $0.scope = scope
            }]
        })
    }

    func loadBrowserData(query: String = "", limit: UInt32 = 200) async -> VPSurfaceDataListResponse? {
        try? await request(.surfaceDataList, VPSurfaceDataListRequest.with {
            $0.query = query
            $0.limit = limit
        })
    }

    func clearBrowserData(
        clearHistory: Bool = false,
        clearDownloads: Bool = false,
        clearSiteData: Bool = false,
        deleteHistoryIDs: [String] = [],
        deleteDownloadIDs: [String] = []
    ) async -> VPSurfaceDataClearResponse? {
        await call(.surfaceDataClear, VPSurfaceDataClearRequest.with {
            $0.clearHistory_p = clearHistory
            $0.clearDownloads_p = clearDownloads
            $0.clearSiteData_p = clearSiteData
            $0.deleteHistoryIds = deleteHistoryIDs
            $0.deleteDownloadIds = deleteDownloadIDs
        })
    }

    /// The single next setup step for an agent (ONB-02), to show before it runs.
    func setupPlan(instance: String, loginTarget: String = "", forUpdate: Bool = false) async -> VPSetupPlan? {
        let response: VPProviderSetupPlanResponse? = await call(.providerSetupPlan, VPProviderSetupPlanRequest.with {
            $0.forUpdate = forUpdate
            $0.instanceID = instance
            $0.loginTarget = loginTarget
        })
        return response?.hasPlan == true ? response?.plan : nil
    }

    func startSetup(instance: String, action: VPSetupAction, loginTarget: String = "") async {
        await requestSetup(instance: instance, action: action, loginTarget: loginTarget)?.value
    }

    /// Publish the pending state before replacing the confirmation sheet.
    @discardableResult
    func requestSetup(instance: String, action: VPSetupAction, loginTarget: String) -> Task<Void, Never>? {
        let store = setupStore(for: instance)
        let tracked = action == .update || action == .install || action == .login
        if tracked {
            guard !store.isRunning else { return nil }
            store.beginSetup(shell.providers[instance], action: action, target: loginTarget)
        }
        return Task {
            let response: VPEmpty? = await call(.providerSetupStart, VPProviderSetupStartRequest.with {
                $0.loginTarget = loginTarget
                $0.instanceID = instance
                $0.action = action
            })
            if tracked && response == nil { store.setupStartFailed() }
        }
    }

    func cancelSetup(instance: String) async {
        let store = setupStore(for: instance)
        if store.isRunning { store.cancelling = true }
        let response: VPEmpty? = await call(.providerSetupCancel, VPProviderSetupCancelRequest.with { $0.instanceID = instance })
        if response == nil { store.cancelling = false }
    }

    func sendSetupInput(instance: String, text: String, promptID: String = "") async {
        let _: VPEmpty? = await call(.providerSetupInput, VPProviderSetupInputRequest.with {
            $0.promptID = promptID
            $0.instanceID = instance
            $0.data = Data(text.utf8)
        })
    }

    /// Re-runs the passive agent probe; empty means every agent (PRV-06).
    func checkAgentUpdates(instance: String) async -> VPProviderListResponse? {
        await call(.providerRefresh, VPProviderRefreshRequest.with {
            $0.instanceID = instance
            $0.checkUpdates = true
        })
    }

    func refreshProviders(instance: String = "") async {
        let _: VPProviderListResponse? = await call(.providerRefresh, VPProviderRefreshRequest.with { $0.instanceID = instance })
    }

    func canRefreshCatalog(_ id: String) -> Bool {
        isConnected && shell.providers[id]?.isReady == true && setups[id]?.isRunning != true && !refreshingCatalogs.contains(id)
    }

    /// The inspector and all open pickers share one request per account.
    func refreshModelCatalog(instance id: String) async {
        guard canRefreshCatalog(id) else { return }
        refreshingCatalogs.insert(id)
        defer { refreshingCatalogs.remove(id) }
        catalogFailures[id] = nil
        do {
            let _: VPProviderListResponse = try await request(.providerRefresh, VPProviderRefreshRequest.with {
                $0.instanceID = id
                $0.refreshModelCatalog = true
            })
        } catch {
            guard shell.providers[id]?.isReady == true else { return }
            let failure = (error as? VPRemoteError)?.error ?? VPVeilError(code: VPErrorCode.connectionClosed)
            catalogFailures[id] = failure.code == VPErrorCode.providerModelUnavailable
                ? String(localized: "picker.catalog.unavailable") : VeilLabels.error(failure)
        }
    }

    func createProvider(driver: String, displayName: String) async throws -> VPProviderInstance {
        let response: VPProviderCreateResponse = try await request(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = driver
            $0.displayName = displayName
        })
        return response.provider
    }

    func updateProvider(instance: String, displayName: String? = nil, isDefault: Bool? = nil,
                        preferences: VPProviderPreferences? = nil) async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerUpdate, VPProviderUpdateRequest.with {
            $0.instanceID = instance
            if let displayName { $0.displayName = displayName }
            if let isDefault { $0.isDefault = isDefault }
            if let preferences { $0.preferences = preferences }
        })
        return response.provider
    }

    @discardableResult
    func saveProviderPreferences(instance: String, _ preferences: VPProviderPreferences) async -> VPProviderInstance? {
        let response: VPProviderUpdateResponse? = await call(.providerUpdate, VPProviderUpdateRequest.with {
            $0.instanceID = instance
            $0.preferences = preferences
        })
        return response?.provider
    }

    func setDefaultProvider(instance: String) async {
        let _: VPProviderUpdateResponse? = await call(.providerUpdate, VPProviderUpdateRequest.with {
            $0.instanceID = instance
            $0.isDefault = true
        })
    }

    @discardableResult
    func deleteProvider(instance: String) async -> Bool {
        let result: VPEmpty? = await call(.providerDelete, VPProviderDeleteRequest.with { $0.instanceID = instance })
        return result != nil
    }

    func changeSharedProvider(_ action: VPSharedProviderChangeRequest.Action, id: String, instance: String = "",
                              revision: UInt64, custom: VPCustomModelProvider? = nil, key: String = "") async throws {
        let change = VPSharedProviderChangeRequest.with {
            $0.action = action
            $0.revision = revision
            $0.id = id
            $0.instanceID = instance
            if let custom { $0.custom = custom }
            $0.apiKey = key
        }
        do {
            let response: VPAgentLibrary = try await request(.sharedProviderChange, change)
            if response.revision >= agentLibrary.catalog.revision {
                agentLibrary.catalog = response
                syncProviderBalances(refreshingSharedID: action == .edit ? id : nil)
            }
        } catch {
            if (error as? VPRemoteError)?.error.code == VPErrorCode.libraryConflict { await agentLibrary.load(self) }
            throw error
        }
    }

    func setProviderAPIKey(instance: String, apiKey: String, modelProvider: String = "",
                           custom: VPCustomModelProvider? = nil, editingCustom: Bool = false,
                           modelSettingsOnly: Bool = false) async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
            $0.instanceID = instance
            $0.apiKey = apiKey
            $0.modelProvider = modelProvider
            if let custom {
                $0.custom = custom
                $0.editingCustom = editingCustom
                $0.modelSettingsOnly = modelSettingsOnly
            }
        })
        return response.provider
    }

    func removeProviderAPIKey(instance: String, modelProvider: String = "") async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerAPIKeyDelete, VPProviderAPIKeyDeleteRequest.with {
            $0.instanceID = instance
            $0.modelProvider = modelProvider
        })
        return response.provider
    }

    func setProviderCloudConfig(
        instance: String,
        cloudProvider: String,
        region: String = "",
        projectID: String = "",
        awsProfile: String = "",
        endpoint: String = "",
        secret: String = ""
    ) async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerCloudConfigPut, VPProviderCloudConfigPutRequest.with {
            $0.instanceID = instance
            $0.cloudProvider = cloudProvider
            $0.region = region
            $0.projectID = projectID
            $0.awsProfile = awsProfile
            $0.endpoint = endpoint
            $0.credentialSecret = secret
        })
        return response.provider
    }

    func removeProviderCloudConfig(instance: String) async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerCloudConfigDelete, VPProviderCloudConfigDeleteRequest.with {
            $0.instanceID = instance
        })
        return response.provider
    }

    @discardableResult
    func setLifecycle(
        thread: String,
        lifecycle: VPThreadLifecycle? = nil,
        pinned: Bool? = nil,
        fallbackSummary: VPThreadSummary? = nil,
        recordUndo: Bool = true
    ) async -> Bool {
        let prior = shell.threads[thread] ?? fallbackSummary
        if let lifecycle, lifecycle != .active,
           prior.map(TeamPlan.isChat) == true || team.model.chatsByID[thread] != nil { return false }
        guard await perform({ try await $0.setLifecycle(thread: thread, lifecycle, pinned: pinned) }) != nil else { return false }
        lifecycleRevision &+= 1
        if recordUndo, let prior, (lifecycle != nil || pinned != nil) {
            let change = UndoableLifecycleChange(
                threadID: thread,
                title: VeilLabels.title(prior),
                previousLifecycle: prior.lifecycle,
                previousPinned: prior.pinned,
                newLifecycle: lifecycle,
                newPinned: pinned
            )
            pendingLifecycleUndo = change
            undoDismissTask?.cancel()
            undoDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, self?.pendingLifecycleUndo?.id == change.id else { return }
                self?.pendingLifecycleUndo = nil
            }
        }
        if let lifecycle, lifecycle.dismissesDisplayedThread {
            WindowRegistry.closeThreads([thread])
        }
        return true
    }

    @discardableResult
    func undoLastLifecycleChange() async -> String? {
        guard let change = pendingLifecycleUndo else { return nil }
        undoDismissTask?.cancel()
        undoDismissTask = nil
        pendingLifecycleUndo = nil
        let ok = await setLifecycle(
            thread: change.threadID,
            lifecycle: change.newLifecycle != nil ? change.previousLifecycle : nil,
            pinned: change.newPinned != nil ? change.previousPinned : nil,
            recordUndo: false
        )
        return ok ? change.threadID : nil
    }

    func dismissLifecycleUndo() {
        undoDismissTask?.cancel()
        undoDismissTask = nil
        pendingLifecycleUndo = nil
    }

    func loadClosedThreads() async -> [VPThreadSummary] {
        var combined: [VPThreadSummary] = []
        for group in [VPThreadGroup.done, .later, .archived] {
            if let response: VPThreadListResponse = try? await request(.threadList, VPThreadListRequest.with {
                $0.group = group
                $0.limit = 50
            }) {
                combined.append(contentsOf: response.threads)
            }
        }
        var seen: Set<String> = []
        return TeamPlan.ordinary(combined)
            .filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
            .sorted { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
    }

    // MARK: Source Control (WS-05)

    func gitStatus(thread: String, includePR: Bool = true) async -> VPGitStatusResponse? {
        try? await request(.gitStatus, VPGitStatusRequest.with {
            $0.threadID = thread
            $0.includePr = includePR
        })
    }

    func gitCommit(thread: String, message: String, stageAll: Bool, allowHooks: Bool = false) async -> VPGitCommitResponse? {
        await call(.gitCommit, VPGitCommitRequest.with {
            $0.threadID = thread
            $0.message = message
            $0.stageAll = stageAll
            $0.allowHooks = allowHooks
        })
    }

    func gitPush(thread: String, setUpstream: Bool, allowHooks: Bool = false) async -> VPGitPushResponse? {
        await call(.gitPush, VPGitPushRequest.with {
            $0.threadID = thread
            $0.setUpstream = setUpstream
            $0.allowHooks = allowHooks
        })
    }

    func gitCreatePR(thread: String, title: String, body: String, base: String, draft: Bool, allowHooks: Bool = false) async -> VPGitPRCreateResponse? {
        await call(.gitPRCreate, VPGitPRCreateRequest.with {
            $0.threadID = thread
            $0.title = title
            $0.body = body
            $0.base = base
            $0.draft = draft
            $0.allowHooks = allowHooks
        })
    }

    // MARK: Fork & Rollback (THR-07)

    func canFork(_ thread: VPThreadSummary, item: VPItem? = nil, turn: VPTurn? = nil) -> Bool {
        ThreadForkPolicy.canFork(thread, provider: shell.providers[thread.selection.instanceID],
                                 connected: connection == .connected, item: item, turn: turn)
    }

    func forkThread(sourceThreadID: String, upToOrdinal: UInt64 = 0, title: String = "",
                    workspaceMode: VPWorkspaceMode = .unspecified) async -> String? {
        guard connection == .connected else { return nil }
        let response: VPThreadCreateResponse? = await call(.threadFork, VPThreadForkRequest.with {
            $0.sourceThreadID = sourceThreadID
            $0.upToOrdinal = upToOrdinal
            $0.title = title
            $0.workspaceMode = workspaceMode
        })
        return response?.threadID
    }

    func rollbackThread(threadID: String, targetTurnID: String, restoreFiles: Bool) async -> VPThreadRollbackResponse? {
        await call(.threadRollback, VPThreadRollbackRequest.with {
            $0.threadID = threadID
            $0.targetTurnID = targetTurnID
            $0.restoreFiles = restoreFiles
        })
    }
}
