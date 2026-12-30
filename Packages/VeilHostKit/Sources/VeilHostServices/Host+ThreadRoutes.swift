import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
import VeilToolchain
import VeilWorkspace

extension HostContext {
    /// Routes for threads, turns, requests, items and attachments.
    static func registerThreads(_ routes: inout HostRouter.Builder) {
        routes.on(.threadList) { host, request, call in try await host.handleThreadList(request, call) }
        routes.on(.threadCreate) { host, request, call in try await host.handleThreadCreate(request, call) }
        routes.on(.threadPage) { host, request, call in try await host.handleThreadPage(request, call) }
        routes.on(.threadRename) { host, request, call in try await host.handleThreadRename(request, call) }
        routes.on(.threadSetLifecycle) { host, request, call in try await host.handleThreadSetLifecycle(request, call) }
        routes.on(.threadSetSelection) { host, request, call in try await host.handleThreadSetSelection(request, call) }
        routes.on(.threadPromote) { host, request, call in try await host.handleThreadPromote(request, call) }
        routes.on(.threadDismissRestartInterruption) { host, request, call in try await host.handleThreadDismissRestartInterruption(request, call) }
        routes.on(.threadFork) { host, request, call in try await host.handleThreadFork(request, call) }
        routes.on(.threadRollback) { host, request, call in try await host.handleThreadRollback(request, call) }
        routes.on(.threadResumeOnReset) { host, request, call in try await host.handleThreadResumeOnReset(request, call) }
        routes.on(.blobPut) { host, request, call in try await host.handleBlobPut(request, call) }
        routes.on(.turnSend) { host, request, call in try await host.handleTurnSend(request, call) }
        routes.on(.turnInterrupt) { host, request, call in try await host.handleTurnInterrupt(request, call) }
        routes.on(.turnReorderQueued) { host, request, call in try await host.handleTurnReorderQueued(request, call) }
        routes.on(.turnCancelQueued) { host, request, call in try await host.handleTurnCancelQueued(request, call) }
        routes.on(.requestRespond) { host, request, call in try await host.handleRequestRespond(request, call) }
        routes.on(.itemBody) { host, request, call in try await host.handleItemBody(request, call) }
    }

    func handleThreadList(_ request: VPThreadListRequest, _ call: CallContext) async throws -> VPThreadListResponse {
        let limit = Int(request.limit == 0 ? 50 : min(request.limit, 200))
        var cursor: EngineStore.ThreadCursor?
        if !request.pageToken.isEmpty {
            guard let parsed = EngineStore.ThreadCursor(token: request.pageToken) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "page_token"])
            }
            cursor = parsed
        }
        let projectID: ProjectID? = request.projectID.isEmpty ? nil : try Self.id(request.projectID, "project_id")
        let threads = try store.threads(group: VPMap.group(request.group), projectID: projectID, limit: limit + 1, after: cursor)
        let page = threads.prefix(limit)
        let instances = await instanceMap()
        return VPThreadListResponse.with {
            $0.threads = page.map { VPMap.thread($0, instances: instances) }
            $0.nextPageToken = threads.count > limit ? page.last.map { EngineStore.ThreadCursor(after: $0).token } ?? "" : ""
        }
    }

    func handleThreadCreate(_ request: VPThreadCreateRequest, _ call: CallContext) async throws -> VPThreadCreateResponse {
        let projectID: ProjectID? = request.projectID.isEmpty ? nil : try Self.id(request.projectID, "project_id")
        if let projectID, let root = try store.project(projectID)?.rootPath {
            let path = PathTools.canonical(root) ?? root
            guard !activeRollbacks.withLock({ $0.workspaces.contains(path) }) else { throw DomainError(VPErrorCode.threadBusy) }
        }
        await refreshGuardrails(projectID: projectID)
        let workspace: WorkspaceMode = switch request.workspaceMode {
        case .worktree: .worktree
        case .scratch: .scratch
        default: .main
        }
        var spec = NewThread(projectID: projectID, title: request.title.isEmpty ? nil : request.title,
                             workMode: request.workMode == .orchestrated ? .orchestrated : .direct, workspaceMode: workspace,
                             selection: try VPMap.selection(request.selection),
                             runtimeMode: VPMap.mode(request.runtimeMode) ?? .autoAcceptEdits,
                             initialMessage: request.hasInitialMessage && (!request.initialMessage.text.isEmpty || !request.initialMessage.attachments.isEmpty)
                                 ? VPMap.message(request.initialMessage, attachments: try blobs.resolve(
                                     request.initialMessage.attachments,
                                     dataDirectory: DataDirectory(dataDirectory)
                                 )) : nil)
        if request.hasInitialPolicy {
            guard call.peer == .macApp else { throw DomainError(VPErrorCode.notAuthorized) }
            spec.initialPolicy = Self.threadPolicy(request.initialPolicy)
        }
        if !request.baseBranch.isEmpty { spec.baseBranch = request.baseBranch }
        try await prepareOrchestration(request, spec: &spec)
        let receipt = try await submit(.createThread(spec), commandID: call.commandID, origin: .local)
        guard case let .thread(thread, turn) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return VPThreadCreateResponse.with { $0.threadID = thread.rawValue; $0.turnID = turn?.rawValue ?? "" }
    }

    func handleThreadRename(_ request: VPThreadRenameRequest, _ call: CallContext) async throws -> VPEmpty {
        let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
        _ = try await submit(.renameThread(threadID: threadID, title: request.title), commandID: call.commandID, origin: .local)
        return VPEmpty()
    }

    func handleThreadPage(_ request: VPThreadPageRequest, _ call: CallContext) async throws -> VPThreadPageResponse {
        let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
        let page = try store.threadPage(in: threadID, before: request.beforeOrdinal == 0 ? nil : request.beforeOrdinal,
                                   limit: Int(request.limit == 0 ? 100 : min(request.limit, 500)), maxTextBytes: ThreadSubscription.maxSnapshotTextBytes)
        let instances = await instanceMap()
        var response = VPThreadPageResponse.with {
            $0.turns = page.turns.map { VPMap.turn($0, instances: instances) }
            $0.items = page.items.map { VPMap.item($0.item, text: $0.text, truncated: $0.truncated) }
            $0.hasMoreBefore_p = page.hasMore
        }
        await resolveThreadRefTitles(&response.items)
        // A row limit alone cannot bound protobuf metadata or streaming bodies.
        // Keep a contiguous suffix so beforeOrdinal resumes exactly where we stopped.
        let budget = ThreadSubscription.maxFrameWireBytes
        while !response.items.isEmpty {
            let textBytes = response.items.reduce(0) { $0 + $1.text.utf8.count }
            if textBytes <= budget, try response.serializedData().count <= budget { break }
            if response.items.count == 1 {
                guard textBytes > ThreadSubscription.maxSnapshotTextBytes else {
                    throw DomainError(VPErrorCode.protocolFrameTooLarge)
                }
                let text = response.items[0].text
                response.items[0].text = EngineStore.truncateUTF8(text, maxBytes: ThreadSubscription.maxSnapshotTextBytes)
                response.items[0].textTruncated = true
                continue
            }
            response.items.removeFirst(response.items.count / 2)
            let retained = Set(response.items.map(\.turnID))
            response.turns.removeAll { !retained.contains($0.id) }
            response.hasMoreBefore_p = true
        }
        return response
    }

    func handleThreadSetLifecycle(_ request: VPThreadSetLifecycleRequest, _ call: CallContext) async throws -> VPEmpty {
        let target: ThreadID = try Self.id(request.threadID, "thread_id")
        let lifecycle = VPMap.lifecycle(request.lifecycle)
        // Team deletion archives internally. The generic user route may only
        // pin or restore a chat still owned by the team.
        if let lifecycle, await processor.read({ $0.threads[target]?.chat != nil }) {
            guard lifecycle == .active, try await team.chat(threadID: target) != nil else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "lifecycle"])
            }
        }
        _ = try await submit(.setLifecycle(threadID: target, lifecycle: lifecycle,
                                           pinned: request.hasPinned ? request.pinned : nil), commandID: call.commandID, origin: .local)
        if lifecycle == .done || lifecycle == .archived,
           (try? store.setting("workspace.cleanup_merged", as: Bool.self)) == true {
            _ = try? await cleanMergedWorktree(target)
        }
        return VPEmpty()
    }

    func handleThreadSetSelection(_ request: VPThreadSetSelectionRequest, _ call: CallContext) async throws -> VPEmpty {
        if request.workMode != .unspecified {
            guard !request.hasSelection, request.runtimeMode == .unspecified else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "work_mode"])
            }
            let id: ThreadID = try Self.id(request.threadID, "thread_id")
            guard let thread = try store.thread(id), [.direct, .orchestrated].contains(request.workMode) else {
                throw DomainError(VPErrorCode.notAuthorized)
            }
            let config = await profiles()
            let profile = request.workMode == .orchestrated ? try config.read(thread: id) : nil
            let target: ModelSelection?
            if let profile {
                target = try await primary(profile.effective, using: config.resolver, mode: thread.runtimeMode, project: thread.projectID)
            } else { target = nil }
            _ = try await submit(.configureOrchestration(id, profile == nil ? .direct : .orchestrated, target, profile?.prompt),
                                 commandID: call.commandID, origin: .local)
            return VPEmpty()
        }
        _ = try await submit(.setSelection(threadID: try Self.id(request.threadID, "thread_id"),
                                           selection: request.hasSelection ? try VPMap.selection(request.selection) : nil,
                                           runtimeMode: VPMap.mode(request.runtimeMode),
                                           workMode: request.workMode == .unspecified ? nil : (request.workMode == .orchestrated ? .orchestrated : .direct)),
                             commandID: call.commandID, origin: .local)
        return VPEmpty()
    }

    func handleThreadPromote(_ request: VPThreadPromoteRequest, _ call: CallContext) async throws -> VPProjectAddResponse {
        let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
        guard let thread = try store.thread(threadID) else { throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue]) }
        guard let path = thread.workspace.path else { throw DomainError(VPErrorCode.threadWorkspaceNotReady, ["thread": threadID.rawValue]) }
        let info = await workspace().inspect(path)
        let git = GitInfo(isRepository: info.isRepository, defaultBranch: info.defaultBranch, currentBranch: info.currentBranch, remoteURL: info.remoteURL)
        let trimmed = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? (thread.title ?? (path as NSString).lastPathComponent) : trimmed
        let defaults = VPMap.projectDefaults(ProjectConfig.load(projectRoot: path)?.defaults)
        let receipt = try await submit(.promoteScratch(threadID: threadID, name: name, git: git, defaults: defaults), commandID: call.commandID, origin: .local)
        guard case let .project(id, existed) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return VPProjectAddResponse.with { $0.projectID = id.rawValue; $0.alreadyExisted = existed }
    }

    func handleThreadDismissRestartInterruption(_ request: VPThreadDismissRestartInterruptionRequest, _ call: CallContext) async throws -> VPEmpty {
        _ = try await submit(.dismissRestartInterruption(threadID: try Self.id(request.threadID, "thread_id")), commandID: call.commandID, origin: .local)
        return VPEmpty()
    }

    func handleThreadFork(_ request: VPThreadForkRequest, _ call: CallContext) async throws -> VPThreadCreateResponse {
        return try await forkThread(request, commandID: call.commandID, origin: .local)
    }

    func handleThreadRollback(_ request: VPThreadRollbackRequest, _ call: CallContext) async throws -> VPThreadRollbackResponse {
        return try await rollbackThread(request, commandID: call.commandID, origin: .local)
    }

    func handleThreadResumeOnReset(_ request: VPThreadResumeOnResetRequest, _ call: CallContext) async throws -> VPEmpty {
        _ = try await submit(.setResumeAfterReset(threadID: try Self.id(request.threadID, "thread_id"), enabled: request.enabled),
                             commandID: call.commandID, origin: .local)
        return VPEmpty()
    }

    /// The composer can offer a project or installed skill before the first
    /// session has published its catalog. Resolve against the same workspace.
    func localSkillInstance(_ name: String, target: InstanceID, projectID: ProjectID?, threadID: ThreadID?) async -> InstanceID? {
        guard name != "compact", let instance = await processor.read({ $0.instances[target] }) else { return nil }
        let prefix = instance.capabilities.skillCommandPrefix?.lowercased() ?? ""
        guard name.hasPrefix(prefix) else { return nil }
        let key = String(name.dropFirst(prefix.count))
        if instance.slashCommands.contains(where: { $0.name.lowercased() == name && $0.kind == .skill }) { return nil }
        let enabled = await library.activeSkills(instanceID: target.rawValue, project: projectID)
        if enabled.contains(where: { $0.name.lowercased() == key }) { return target }
        var request = VPWorkspaceSkillListRequest()
        if let threadID { request.threadID = threadID.rawValue } else if let projectID { request.projectID = projectID.rawValue }
        let workspace = try? workspaceSkillList(request)
        return workspace?.skills.contains(where: { $0.name.lowercased() == key }) == true ? target : nil
    }

    /// Resolve slash skills that the target session has not published yet,
    /// before the engine freezes the input into a queued turn. One entry point
    /// covers new threads, forks and follow-up sends alike.
    func withLocalSkillDiscovery(_ command: Command) async -> Command {
        switch command {
        case let .sendMessage(threadID, message, delivery, route):
            guard message.localSkillInstance == nil, delivery != .steer,
                  let token = SlashCommandInfo.name(in: message.text)?.lowercased(),
                  let thread = await processor.read({ $0.threads[threadID] }) else { return command }
            let target = (message.role ?? thread.delegation?.role)?.selection ?? route ?? thread.selection
            let found = await localSkillInstance(token, target: target.instance, projectID: thread.projectID, threadID: threadID)
            guard let found else { return command }
            var enriched = message
            enriched.localSkillInstance = found
            return .sendMessage(threadID: threadID, message: enriched, delivery: delivery, route: route)
        case let .createThread(spec):
            guard var message = spec.initialMessage, message.localSkillInstance == nil,
                  let token = SlashCommandInfo.name(in: message.text)?.lowercased() else { return command }
            let target = (message.role?.selection ?? spec.initialRoute ?? spec.selection).instance
            guard let found = await localSkillInstance(token, target: target, projectID: spec.projectID, threadID: nil) else { return command }
            message.localSkillInstance = found
            var copy = spec
            copy.initialMessage = message
            return .createThread(copy)
        default:
            return command
        }
    }

    func handleTurnSend(_ request: VPTurnSendRequest, _ call: CallContext) async throws -> VPTurnSendResponse {
        guard !request.message.text.isEmpty || !request.message.attachments.isEmpty else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "message"])
        }
        let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
        let threadRow = try store.thread(threadID)
        let threadWorkspace = threadRow?.workspace.path.map { PathTools.canonical($0) ?? ($0 as NSString).standardizingPath }
        let rollbackActive = activeRollbacks.withLock { state in
            state.threads.contains(threadID) || (threadWorkspace.map { state.workspaces.contains($0) } ?? false)
        }
        guard !rollbackActive else {
            throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
        }
        if let projectID = threadRow?.projectID {
            await refreshGuardrails(projectID: projectID)
        } else {
            await refreshGuardrails(projectID: nil)
        }
        var message = VPMap.message(request.message, attachments: try blobs.resolve(
            request.message.attachments,
            dataDirectory: DataDirectory(dataDirectory)
        ))
        var delivery: Delivery = request.delivery == .steer ? .steer : .queue
        var request = request
        if request.delivery == .automatic {
            let eligible = !request.hasRoute && request.memberID.isEmpty && request.roleID.isEmpty
                && request.message.text.trimmingCharacters(in: .whitespacesAndNewlines) != "/compact"
            if eligible, defaultDelivery == .steer {
                // Only team and orchestration routing need to preview delivery.
                // The engine checks the live selection when applying the send.
                if threadRow?.chat != nil || threadRow?.workMode == .orchestrated {
                    request.delivery = await processor.read { $0.canSteer(threadID) } ? .steer : .queue
                }
                if request.delivery != .queue { delivery = .automatic }
            }
        }
        // A team chat only runs members' turns (MA-50): the member the message names, or the lead.
        if let threadRow, threadRow.chat != nil {
            let routed = try await team.route(request, thread: threadRow)
            message.role = routed.role
            message.cause = routed.cause
        } else if !request.memberID.isEmpty {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"])
        } else if !request.roleID.isEmpty {
            guard let threadRow, !request.hasRoute, request.delivery != .steer else { throw DomainError(VPErrorCode.invalidArgument, ["field": "role_id"]) }
            message.role = try await profiles().route(request.roleID, thread: threadID, mode: threadRow.runtimeMode)
        }
        if let threadRow, threadRow.workMode == .orchestrated, message.role == nil, !request.hasRoute, request.delivery != .steer {
            message.orchestrationPrompt = try await profiles().read(thread: threadID).prompt
        }
        let route = request.hasRoute ? try VPMap.selection(request.route) : nil
        let receipt = try await submit(.sendMessage(threadID: threadID, message: message,
                                                    delivery: delivery, route: route),
                                       commandID: call.commandID, origin: .local)
        guard case let .sent(turn, item, queued) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return VPTurnSendResponse.with { $0.turnID = turn.rawValue; $0.itemID = item.rawValue; $0.queued = queued }
    }

    func handleTurnInterrupt(_ request: VPTurnInterruptRequest, _ call: CallContext) async throws -> VPEmpty {
        _ = try await submit(.interruptTurn(threadID: try Self.id(request.threadID, "thread_id")), commandID: call.commandID, origin: .local)
        return VPEmpty()
    }

    func handleTurnReorderQueued(_ request: VPTurnReorderQueuedRequest, _ call: CallContext) async throws -> VPEmpty {
        let move: QueueMove
        switch request.move {
        case .up: move = .up
        case .down: move = .down
        case .next: move = .next
        default: throw DomainError(VPErrorCode.invalidArgument, ["field": "move"])
        }
        _ = try await submit(.reorderQueuedTurn(threadID: try Self.id(request.threadID, "thread_id"),
                                                turnID: try Self.id(request.turnID, "turn_id"), move: move),
                             commandID: call.commandID, origin: .local)
        return VPEmpty()
    }

    func handleTurnCancelQueued(_ request: VPTurnCancelQueuedRequest, _ call: CallContext) async throws -> VPEmpty {
        _ = try await submit(
            .cancelQueuedTurn(
                threadID: try Self.id(request.threadID, "thread_id"),
                turnID: try Self.id(request.turnID, "turn_id"),
                steer: request.steer
            ),
            commandID: call.commandID,
            origin: .local
        )
        return VPEmpty()
    }

    func handleRequestRespond(_ request: VPRequestRespondRequest, _ call: CallContext) async throws -> VPEmpty {
        let source: LocalEntryPoint = switch call.peer {
        case .macApp: request.fromNotification ? .notification : .mac
        case .cli: .cli
        default: .local
        }
        _ = try await submit(.respondToRequest(requestID: try Self.id(request.requestID, "request_id"), decision: try VPMap.decision(request.decision)),
                       commandID: call.commandID, origin: .local, entryPoint: source)
        return VPEmpty()
    }

    func handleItemBody(_ request: VPItemBodyRequest, _ call: CallContext) async throws -> VPItemBodyResponse {
        let id: ItemID = try Self.id(request.itemID, "item_id")
        if request.subagentContext {
            guard let page = try store.subagentContext(id, before: request.beforeStep) else {
                throw DomainError(VPErrorCode.itemNotFound, ["item": request.itemID])
            }
            return VPItemBodyResponse.with {
                $0.task = page.task ?? ""
                $0.text = page.result ?? ""
                $0.moreSteps = page.hasMore
                $0.steps = page.steps.map { step in
                    .with {
                        $0.ordinal = step.ordinal
                        $0.createdAtMs = VPMap.millis(step.date)
                        $0.text = step.text
                        $0.isMessage = step.isMessage
                    }
                }
            }
        }
        guard let record = try store.item(id) else {
            throw DomainError(VPErrorCode.itemNotFound, ["item": request.itemID])
        }
        if record.item.kind == .command {
            if let blobID = record.item.command?.outputBlobID,
               let stored = blobs.read(blobID: blobID, fileName: "output.txt", maxBytes: 256 * 1024) {
                return VPItemBodyResponse.with {
                    $0.text = String(decoding: stored.data, as: UTF8.self)
                }
            }
            let fallback = record.item.command?.outputSummary ?? record.text
            return VPItemBodyResponse.with { $0.text = fallback }
        }
        return VPItemBodyResponse.with { $0.text = record.text }
    }

    func handleBlobPut(_ request: VPBlobPutRequest, _ call: CallContext) async throws -> VPAttachment {
        return VPMap.attachment(try blobs.put(fileName: request.fileName, mediaType: request.mediaType, data: request.data))
    }
}
