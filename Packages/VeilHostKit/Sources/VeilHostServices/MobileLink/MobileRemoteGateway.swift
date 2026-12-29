import CryptoKit
import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilTransport

/// Deliberately not the local Gateway: a verified remote device can access
/// approved conversations, never local admin, filesystem, terminal, agent
/// configuration, or pairing approvals, even if it lies in VP Hello.
struct MobileRemoteGateway: Sendable {
    let transport: any FrameTransport
    let host: HostContext
    let deviceID: String
    let grant: MobilePairingWire.Grant
    let permitted: @Sendable () -> Bool

    func run(onClient: @Sendable (UUID) async -> Void = { _ in }) async {
        let calls = MobileRemoteCalls()
        let (mutations, mutationInput) = AsyncStream.makeStream(of: VPRequest.self)
        let (bulk, bulkInput) = AsyncStream.makeStream(of: VPRequest.self)
        let (reads, readInput) = AsyncStream.makeStream(of: VPRequest.self)
        await withTaskGroup(of: Void.self) { lanes in
            lanes.addTask {
                for await request in mutations {
                    await respond(request)
                    calls.finish(request.id)
                }
            }
            lanes.addTask { await serve(bulk, calls: calls, width: 1) }
            lanes.addTask { await serve(reads, calls: calls, width: MobileRemoteCalls.maxConcurrentReads) }
            await receive(onClient: onClient, calls: calls) { request in
                switch VPOperation(rawValue: request.op) {
                case let op? where op.isOrdered: mutationInput.yield(request)
                case .itemBody?, .threadPage?: bulkInput.yield(request)
                default: readInput.yield(request)
                }
            }
            calls.close()
            for lane in [mutationInput, bulkInput, readInput] { lane.finish() }
        }
    }

    private func receive(onClient: @Sendable (UUID) async -> Void, calls: MobileRemoteCalls,
                         route: (VPRequest) -> Void) async {
        var greeted = false
        var subscription: (id: UInt64, task: Task<Void, Never>)?
        defer { subscription?.task.cancel(); transport.close() }
        do {
            for try await frame in transport.inbound {
                guard permitted() else { return }
                switch frame.kind {
                case let .hello(hello) where !greeted:
                    let matching = hello.schemaFingerprint == VPProtocol.schemaFingerprint
                    if matching, let client = UUID(uuidString: hello.clientInstanceID) {
                        await onClient(client)
                        guard permitted() else { return }
                    }
                    let reply = VPHello.with {
                        $0.version = VPProtocol.current
                        $0.kind = .host
                        $0.hostID = host.hostID
                        $0.appVersion = host.appVersion
                        $0.schemaFingerprint = VPProtocol.schemaFingerprint
                        if matching {
                            $0.mobileAccess = grant.access
                            $0.mobileViewDetails = grant.canViewDetails
                            $0.mobileViewMedia = grant.canViewMedia
                        }
                        if !matching { $0.error = VPVeilError(code: VPErrorCode.protocolUnsupportedVersion) }
                    }
                    transport.send(.with { $0.hello = reply })
                    guard matching else { return }
                    greeted = true
                case let .request(request) where greeted:
                    guard request.id != 0 else { continue }
                    guard calls.admit(request.id) else { return }
                    route(request)
                case let .streamOpen(open) where greeted:
                    guard subscription == nil, open.sid != 0, open.op == VPOperation.threadSubscribe.rawValue,
                          let request = try? VPThreadSubscribeRequest(serializedBytes: open.payload),
                          request.mobileStatusIds.count <= 24
                    else {
                        end(open.sid, error: VPErrorCode.notAuthorized)
                        continue
                    }
                    if request.mobileStatusIds.isEmpty {
                        guard grant.permits(request.threadID), let id = ThreadID(validating: request.threadID) else {
                            end(open.sid, error: VPErrorCode.notAuthorized)
                            continue
                        }
                        subscription = (open.sid, Task { await watch(threadID: id, open: open, window: request.window) })
                    } else {
                        let ids = Set(request.mobileStatusIds).compactMap { grant.permits($0) ? ThreadID(validating: $0) : nil }
                        guard ids.count == request.mobileStatusIds.count, request.threadID.isEmpty, open.resumeCursor == 0 else {
                            end(open.sid, error: VPErrorCode.notAuthorized)
                            continue
                        }
                        subscription = (open.sid, Task { await watchStatuses(ids, sid: open.sid) })
                    }
                case let .cancel(cancel):
                    if !cancel.isStream {
                        calls.cancel(cancel.id)
                    } else if let current = subscription, current.id == cancel.id {
                        current.task.cancel()
                        subscription = nil
                    }
                case let .ping(ping) where greeted:
                    transport.send(.with { $0.pong = .with { $0.nonce = ping.nonce } })
                default:
                    // No client-sent stream items, media reports or other
                    // local protocol extensions on this connection.
                    return
                }
            }
        } catch {
            // This is a device session; don't log remote payloads or host errors.
        }
    }

    private func serve(_ reads: AsyncStream<VPRequest>, calls: MobileRemoteCalls, width: Int) async {
        await withTaskGroup(of: Void.self) { running in
            var active = 0
            for await request in reads {
                if active == width {
                    _ = await running.next()
                    active -= 1
                }
                guard let task = calls.start(request.id, { await respond(request) }) else { continue }
                active += 1
                running.addTask {
                    await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                    calls.finish(request.id)
                }
            }
        }
    }

    private func respond(_ request: VPRequest) async {
        guard permitted(), request.id != 0 else { return }
        let response: VPResponse
        do {
            let bytes = try await dispatch(request)
            response = .with { $0.id = request.id; $0.ok = bytes }
        } catch MobilePairingWire.Failure.unauthorized {
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.notAuthorized) }
        } catch MobilePairingWire.Failure.malformed, is BinaryDecodingError {
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.protocolInvalidPayload) }
        } catch let error as DomainError {
            // Preserve only the code. Arguments from a local route may contain
            // workspace paths, adapter diagnostics, or other private metadata.
            let code = VPMap.error(error).code
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: code) }
        } catch {
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.hostInternal) }
        }
        guard permitted(), !Task.isCancelled else { return }
        transport.send(.with { $0.response = response })
    }

    private func dispatch(_ request: VPRequest) async throws -> Data {
        guard permitted(), let op = VPOperation(rawValue: request.op),
              grant.isValid
        else { throw MobilePairingWire.Failure.unauthorized }
        switch op {
        case .hostInfo:
            return try VPHostInfo.with {
                $0.hostID = host.hostID
                $0.appVersion = host.appVersion
                $0.protocolVersion = VPProtocol.current
                $0.startedAtMs = Int64(host.startedAt.timeIntervalSince1970 * 1_000)
            }.serializedData()
        case .projectList:
            // Legacy grants authorize only the conversation itself. Never export
            // project paths, Git metadata, defaults, or unrelated projects for read-only devices.
            guard grant.coversAllThreads, request.payload.isEmpty else {
                throw MobilePairingWire.Failure.unauthorized
            }
            return try VPProjectListResponse.with { response in
                let projects = try grant.canSend ? host.store.projects() : host.store.projectsWithThreads()
                response.projects = projects.map { project in
                    .with { $0.id = project.id.rawValue; $0.name = project.name }
                }
            }.serializedData()
        case .providerList:
            guard request.payload.isEmpty else { throw MobilePairingWire.Failure.unauthorized }
            let providers = await host.processor.read { state in
                let used = Set(state.threads.values.filter { grant.permits($0.id.rawValue) }.map { $0.selection.instance })
                return state.instances.values.filter {
                    used.contains($0.id) || (grant.canSend && grant.coversAllThreads && $0.state.isRunnable)
                }
            }
            return try VPProviderListResponse.with {
                $0.defaultDelivery = host.defaultDelivery
                $0.providers = providers.map(Self.mobileProvider).sorted { $0.id < $1.id }
            }.serializedData()
        case .providerUsage:
            let input = try VPProviderUsageRequest(serializedBytes: request.payload)
            guard let instance = InstanceID(validating: input.instanceID),
                  await host.processor.read({ state in state.threads.values.contains {
                      grant.permits($0.id.rawValue) && $0.selection.instance == instance
                  } || (grant.coversAllThreads && grant.canSend && state.instances[instance]?.state.isRunnable == true) }) else { throw MobilePairingWire.Failure.unauthorized }
            let usage = try await host.accountUsage(instance)
            return try Self.mobileUsage(usage).serializedData()
        case .threadCreate:
            let input = try VPThreadCreateRequest(serializedBytes: request.payload)
            guard grant.canSend, grant.coversAllThreads, let projectID = ProjectID(validating: input.projectID),
                  let project = try host.store.project(projectID), project.status == .ready,
                  !input.hasInitialMessage, !input.hasInitialRoute, input.roleID.isEmpty, input.baseBranch.isEmpty,
                  input.title.utf8.count <= 256, input.workspaceMode == .main,
                  input.runtimeMode == .supervised, input.workMode == .direct,
                  let instance = InstanceID(validating: input.selection.instanceID),
                  let provider = await host.instanceMap()[instance], Self.available(provider),
                  Self.allows(input.selection, provider: provider),
                  let command = CommandID(validating: request.commandID)
            else { throw MobilePairingWire.Failure.unauthorized }
            let creation = VPThreadCreateRequest.with {
                $0.projectID = input.projectID
                $0.title = input.title
                $0.workspaceMode = .main
                $0.workMode = .direct
                $0.runtimeMode = .supervised
                $0.selection = Self.mobileSelection(input.selection)
            }
            guard permitted() else { throw MobilePairingWire.Failure.unauthorized }
            return try await Data(host.call(.threadCreate, payload: creation.serializedData(),
                                            commandID: scopedCommand(command, operation: "create")))
        case .threadList:
            let input = try VPThreadListRequest(serializedBytes: request.payload)
            guard input.projectID.isEmpty, input.group == .unspecified, input.pageToken.utf8.count <= 512 else {
                throw MobilePairingWire.Failure.unauthorized
            }
            if grant.coversAllThreads {
                let cursor = ThreadID(validating: input.pageToken)
                guard input.pageToken.isEmpty || cursor != nil else { throw MobilePairingWire.Failure.malformed }
                let limit = Int(input.limit == 0 ? 50 : min(input.limit, 200))
                let instances = await host.instanceMap()
                let rows = try host.store.threadsByID(after: cursor, limit: limit + 1)
                return try VPThreadListResponse.with { response in
                    response.threads = rows.prefix(limit).map { row in
                        .with {
                            $0.id = row.id.rawValue
                            $0.title = row.title ?? ""
                            // Match the local sidebar without exporting workspace, prompt,
                            // account, model selection or error details.
                            $0.projectID = row.projectID?.rawValue ?? ""
                            $0.status = VPMap.status(row.status)
                            $0.group = VPMap.group(row.group)
                            $0.lifecycle = VPMap.lifecycle(row.lifecycle)
                            $0.pinned = row.pinned
                            $0.pendingRequests = UInt32(clamping: row.pendingRequestCount)
                            $0.driver = row.lastRunDriver ?? instances[row.selection.instance]?.driver ?? ""
                            if let chat = row.chat { $0.chatKind = chat.kind == .group ? .group : .direct }
                            $0.taskID = row.taskID?.rawValue ?? ""
                            if row.pipeline == nil, let delegation = row.delegation, let parent = row.parentThreadID {
                                $0.parentThreadID = parent.rawValue
                                $0.roleID = delegation.role.id
                            }
                            $0.updatedAtMs = Int64(row.updatedAt.timeIntervalSince1970 * 1_000)
                        }
                    }
                    if rows.count > limit { response.nextPageToken = rows[limit - 1].id.rawValue }
                }.serializedData()
            }
            guard input.pageToken.isEmpty, let id = ThreadID(validating: grant.threadID) else {
                throw MobilePairingWire.Failure.unauthorized
            }
            return try VPThreadListResponse.with { response in
                if let thread = try host.store.thread(id) {
                    response.threads = [.with { $0.id = id.rawValue; $0.title = thread.title ?? "" }]
                }
            }.serializedData()
        case .itemBody:
            let input = try VPItemBodyRequest(serializedBytes: request.payload)
            return try await activityDetail(input).serializedData()
        case .threadPage:
            let input = try VPThreadPageRequest(serializedBytes: request.payload)
            guard grant.permits(input.threadID) else { throw MobilePairingWire.Failure.unauthorized }
            let page = try await host.handleThreadPage(.with {
                $0.threadID = input.threadID
                $0.beforeOrdinal = input.beforeOrdinal
                $0.limit = input.limit == 0 ? 60 : min(input.limit, 100)
            }, CallContext(commandID: "", peer: .unspecified))
            let workspace = grant.canViewDetails ? try ThreadID(validating: input.threadID).flatMap {
                try host.store.thread($0)?.workspace.path
            } : nil
            return try VPThreadPageResponse.with {
                $0.items = page.items.map { Self.mobileItem($0, workspace: workspace) }
                $0.hasMoreBefore_p = page.hasMoreBefore_p
            }.serializedData()
        case .requestRespond:
            guard grant.canSend, request.payload.count <= 256 * 1024,
                  let command = CommandID(validating: request.commandID) else {
                throw MobilePairingWire.Failure.unauthorized
            }
            let input = try VPRequestRespondRequest(serializedBytes: request.payload)
            guard !input.fromNotification, input.hasDecision,
                  let id = RequestID(validating: input.requestID),
                  let record = await host.processor.read({ $0.requests[id] }),
                  Self.canRespond(to: record, grant: grant, decision: input.decision),
                  permitted() else { throw MobilePairingWire.Failure.unauthorized }
            // The engine atomically checks that this request is still open and
            // validates its option again in case another client answered first.
            _ = try await host.submit(.respondToRequest(requestID: id, decision: try VPMap.decision(input.decision)),
                                      commandID: scopedCommand(command, operation: "respond:" + input.requestID),
                                      origin: .local, entryPoint: .phone)
            return Data()
        case .threadRename:
            let input = try VPThreadRenameRequest(serializedBytes: request.payload)
            let title = input.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard grant.canSend, grant.permits(input.threadID), !title.isEmpty, title.utf8.count <= 256,
                  let command = CommandID(validating: request.commandID), permitted()
            else { throw MobilePairingWire.Failure.unauthorized }
            let rename = VPThreadRenameRequest.with { $0.threadID = input.threadID; $0.title = title }
            return try await Data(host.call(.threadRename, payload: rename.serializedData(),
                                            commandID: scopedCommand(command, operation: "rename")))
        case .threadSetLifecycle:
            let input = try VPThreadSetLifecycleRequest(serializedBytes: request.payload)
            guard grant.canSend, grant.permits(input.threadID),
                  let threadID = ThreadID(validating: input.threadID), let target = try host.store.thread(threadID),
                  let command = CommandID(validating: request.commandID), permitted()
            else { throw MobilePairingWire.Failure.unauthorized }
            var change = VPThreadSetLifecycleRequest()
            change.threadID = input.threadID
            if input.hasPinned, input.lifecycle == .unspecified {
                change.pinned = input.pinned
            } else if !input.hasPinned, input.lifecycle == .archived ||
                        (input.lifecycle == .active && target.lifecycle == .archived) {
                change.lifecycle = input.lifecycle
            } else { throw MobilePairingWire.Failure.unauthorized }
            return try await Data(host.call(.threadSetLifecycle, payload: change.serializedData(),
                                            commandID: scopedCommand(command, operation: "lifecycle")))
        case .threadSetSelection:
            let input = try VPThreadSetSelectionRequest(serializedBytes: request.payload)
            guard grant.canSend, grant.coversAllThreads, grant.permits(input.threadID),
                  input.workMode == .unspecified,
                  let threadID = ThreadID(validating: input.threadID),
                  let target = try host.store.thread(threadID),
                  let command = CommandID(validating: request.commandID)
            else { throw MobilePairingWire.Failure.unauthorized }
            if input.runtimeMode != .unspecified {
                guard !input.hasSelection, Self.canSelect(in: target),
                      let mode = VPMap.mode(input.runtimeMode),
                      let provider = await host.instanceMap()[target.selection.instance],
                      provider.state.isRunnable, provider.capabilities.permissionModes.contains(mode), permitted()
                else { throw MobilePairingWire.Failure.unauthorized }
                let change = VPThreadSetSelectionRequest.with {
                    $0.threadID = input.threadID
                    $0.runtimeMode = input.runtimeMode
                }
                return try await Data(host.call(.threadSetSelection, payload: change.serializedData(),
                                                commandID: scopedCommand(command, operation: "mode")))
            }
            let selection = try await checkedSelection(input.selection, for: target)
            let narrowed = VPThreadSetSelectionRequest.with {
                $0.threadID = input.threadID
                $0.selection = selection
            }
            guard permitted() else { throw MobilePairingWire.Failure.unauthorized }
            return try await Data(host.call(.threadSetSelection, payload: narrowed.serializedData(),
                                            commandID: scopedCommand(command, operation: "select")))
        case .turnSend:
            let input = try VPTurnSendRequest(serializedBytes: request.payload)
            guard grant.canSend, permitted(), grant.permits(input.threadID),
                  let threadID = ThreadID(validating: input.threadID),
                  let target = try host.store.thread(threadID), target.lifecycle == .active, target.chat == nil,
                  input.memberID.isEmpty,
                  input.roleID.isEmpty, input.message.attachments.isEmpty,
                  input.delivery == .unspecified || input.delivery == .queue || ([.steer, .automatic].contains(input.delivery) && !input.hasRoute),
                  input.message.threadRefs.isEmpty, input.message.text.utf8.count <= 16_384,
                  !input.message.text.isEmpty || !input.mobileUploads.isEmpty,
                  input.mobileUploads.count <= Blobs.maxPerMessage,
                  input.mobileUploads.reduce(0, { $0 + $1.data.count }) <= Blobs.maxBytes,
                  input.mobileUploads.allSatisfy({ !$0.data.isEmpty && $0.fileName.utf8.count <= 255 &&
                      $0.mediaType.utf8.count <= 128 && !$0.mediaType.contains(where: { $0.isNewline }) }),
                  input.message.clientMessageID.utf8.count <= 128,
                  let command = CommandID(validating: request.commandID)
            else { throw MobilePairingWire.Failure.unauthorized }
            let route = input.hasRoute ? try await checkedSelection(input.route, for: target) : nil
            // Only this turn's supplied bytes may become attachments. Rebuild all references locally.
            let files = try input.mobileUploads.map { file in
                guard permitted() else { throw MobilePairingWire.Failure.unauthorized }
                return VPMap.attachment(try host.blobs.put(fileName: file.fileName, mediaType: file.mediaType, data: file.data))
            }
            let narrowed = VPTurnSendRequest.with {
                $0.threadID = input.threadID
                if let route { $0.route = route }
                $0.delivery = input.delivery == .unspecified ? .queue : input.delivery
                $0.message = .with {
                    $0.attachments = files
                    $0.text = input.message.text
                    $0.clientMessageID = input.message.clientMessageID
                }
            }
            guard permitted() else { throw MobilePairingWire.Failure.unauthorized }
            return try await Data(host.call(.turnSend, payload: narrowed.serializedData(), commandID: scopedCommand(command)))
        default:
            throw MobilePairingWire.Failure.unauthorized
        }
    }

    static func canRespond(to record: RequestRecord, grant: MobilePairingWire.Grant, decision: VPDecision) -> Bool {
        guard grant.canSend, grant.permits(record.presentThreadID.rawValue),
              grant.permits(record.threadID.rawValue), record.status == .open else { return false }
        if !record.options.isEmpty {
            guard record.options.contains(where: {
                $0.id == decision.optionID && VPMap.decisionKind($0.kind) == decision.kind
            }) else { return false }
        } else {
            guard decision.optionID.isEmpty, decision.kind != .acceptForSession,
                  decision.kind != .declineForSession else { return false }
        }
        switch decision.kind {
        case .answer:
            guard record.kind == .question || record.kind == .mcpElicitation, decision.feedback.isEmpty,
                  !record.questions.isEmpty, decision.answers.count == record.questions.count else { return false }
            return zip(record.questions, decision.answers).allSatisfy { question, answer in
                guard answer.questionID == question.id, !answer.values.isEmpty,
                      question.multiSelect || answer.values.count == 1 else { return false }
                let labels = Set(question.options.map(\.label))
                return answer.values.allSatisfy {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    (labels.isEmpty || question.allowOther || labels.contains($0))
                }
            }
        case .accept, .acceptForSession:
            return record.kind != .question && decision.answers.isEmpty && decision.feedback.isEmpty
        case .decline, .declineForSession, .cancel:
            return decision.answers.isEmpty
        default: return false
        }
    }

    private static func canSelect(in thread: ThreadRecord) -> Bool {
        thread.lifecycle == .active && thread.workMode == .direct && thread.chat == nil &&
            thread.delegation == nil && thread.pipeline == nil
    }

    private func checkedSelection(_ selection: VPModelSelection, for thread: ThreadRecord) async throws -> VPModelSelection {
        let instances = await host.instanceMap()
        guard Self.canSelect(in: thread), let id = InstanceID(validating: selection.instanceID),
              let provider = instances[id], provider.state.isRunnable, Self.allows(selection, provider: provider)
        else { throw MobilePairingWire.Failure.unauthorized }
        if id != thread.selection.instance {
            // Never let a switch reactivate a higher saved mode that the current agent fell back from.
            let current = instances[thread.selection.instance]
            guard grant.coversAllThreads, provider.capabilities.permissionModes.contains(thread.runtimeMode),
                  current?.capabilities.effectiveMode(thread.runtimeMode) == thread.runtimeMode
            else { throw MobilePairingWire.Failure.unauthorized }
        }
        return Self.mobileSelection(selection)
    }

    // Keep the old send namespace stable across upgrades and isolate other commands.
    private func scopedCommand(_ command: CommandID, operation: String = "1") -> String {
        let bytes = Array(SHA256.hash(data: Data("veil-mobile:\(operation):\(deviceID):\(command.rawValue)".utf8)))
        let time = bytes.prefix(6).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let counter = (UInt16(bytes[6]) << 8 | UInt16(bytes[7])) & 0x0FFF
        return TypeID.make("cmd", millis: time, counter: counter, entropy: bytes.dropFirst(8))
    }

    private static func available(_ provider: InstanceRecord) -> Bool {
        provider.state.isRunnable && provider.capabilities.permissionModes.contains(.supervised)
    }

    private static func selectable(_ model: ModelInfo) -> Bool {
        !model.hidden && model.supportsInteractiveApproval && model.promptLoginTarget == nil
    }

    // Keep remote options narrowly scoped to the model's advertised levels.
    private static func mobileSelection(_ selection: VPModelSelection) -> VPModelSelection {
        .with {
            $0.instanceID = selection.instanceID
            $0.model = selection.model
            $0.options["effort"] = selection.options["effort"]
        }
    }

    private static func allows(_ selection: VPModelSelection, provider: InstanceRecord) -> Bool {
        guard selection.instanceID == provider.id.rawValue, selection.options.keys.allSatisfy({ $0 == "effort" }) else { return false }
        if selection.model.isEmpty { return provider.models.isEmpty && selection.options.isEmpty }
        guard let model = provider.models.first(where: { $0.id == selection.model && selectable($0) }) else { return false }
        guard let effort = selection.options["effort"] else { return true }
        return !effort.isEmpty && model.efforts.contains(effort)
    }

    static func mobileProvider(_ provider: InstanceRecord) -> VPProviderInstance {
        .with {
            $0.id = provider.id.rawValue
            $0.driver = provider.driver
            $0.displayName = provider.displayName ?? ""
            $0.isDefault = provider.isDefault
            // Only the plan is needed to distinguish accounts in the mobile picker.
            if let plan = provider.account?.plan, !plan.isEmpty { $0.account.plan = plan }
            $0.capabilities.accountUsage = provider.capabilities.accountUsage
            $0.capabilities.steer = provider.capabilities.steer
            $0.capabilities.steeringMedia = provider.steeringMedia
            if provider.state.isRunnable {
                let modes = RuntimeMode.allCases.filter(provider.capabilities.permissionModes.contains)
                $0.capabilities.permissionModes = modes.map(VPMap.mode)
                $0.capabilities.modeSupport = modes.map { mode in
                    let support = provider.capabilities.support(for: mode)
                    return .with {
                        $0.mode = VPMap.mode(mode)
                        $0.nativeID = support.nativeID ?? ""
                        $0.nativeName = support.nativeName ?? ""
                    }
                }
            }
            let providerOptions = Dictionary(
                provider.capabilities.modelProviders.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            $0.models = provider.models.filter(selectable).map { model in
                .with {
                    $0.id = model.id
                    $0.displayName = model.displayName ?? ""
                    $0.freeAccess = VPMap.freeAccess(model)
                    $0.isDefault = model.isDefault
                    $0.providerID = model.providerID ?? ""
                    $0.providerName = VPMap.resolvedModelProviderName(model, options: providerOptions)
                    $0.efforts = model.efforts
                    $0.defaultEffort = model.defaultEffort ?? ""
                }
            }
            if !provider.models.isEmpty && $0.models.isEmpty { $0.capabilities.permissionModes = [] }
        }
    }

    static func mobileUsage(_ usage: VPProviderUsageResponse) -> VPProviderUsageResponse {
        .with {
            $0.checkedAtMs = usage.checkedAtMs
            $0.account.plan = usage.account.plan
            $0.account.usage = usage.account.usage.map { window in
                .with {
                    $0.kind = window.kind
                    $0.usedPercent = window.usedPercent
                    if window.hasPreciseUsedPercent { $0.preciseUsedPercent = window.preciseUsedPercent }
                    $0.windowMinutes = window.windowMinutes
                    $0.resetsAtMs = window.resetsAtMs
                    $0.scope = window.scope
                    $0.usedAmount = window.usedAmount
                    $0.limitAmount = window.limitAmount
                    $0.remainingAmount = window.remainingAmount
                }
            }
            if usage.account.hasCredits {
                $0.account.credits = .with {
                    $0.amount = usage.account.credits.amount
                    $0.unlimited = usage.account.credits.unlimited
                    $0.available = usage.account.credits.available
                }
            }
        }
    }

    private func composerSummary(_ thread: ThreadRecord, _ instances: [InstanceID: InstanceRecord]) -> VPThreadSummary {
        var summary = VPMap.thread(thread, instances: instances)
        // The composer follows the selected agent even before its first turn.
        let agent = instances[thread.selection.instance]
        summary.driver = agent?.driver ?? summary.driver
        if !Self.canSelect(in: thread) { summary.workMode = .unspecified }
        if !grant.coversAllThreads || !grant.canSend ||
            agent?.capabilities.effectiveMode(thread.runtimeMode) != thread.runtimeMode {
            summary.runtimeMode = .unspecified
        }
        return summary
    }

    private func watch(threadID: ThreadID, open: VPStreamOpen, window: UInt32) async {
        do {
            let visibleItems = OSAllocatedUnfairLock(initialState: Set<String>())
            let workspace = OSAllocatedUnfairLock<String?>(initialState: nil)
            let shown = OSAllocatedUnfairLock<VPThreadSummary?>(initialState: nil)
            let sender: StreamSender = { seq, message in
                guard permitted(), let update = message as? VPThreadUpdate else { throw CancellationError() }
                let root = workspace.withLock { value in
                    switch update.kind {
                    case let .snapshot(snapshot): value = snapshot.thread.workspacePath
                    case let .delta(delta) where delta.hasThread: value = delta.thread.workspacePath
                    default: break
                    }
                    return value
                }
                var safeUpdate = visibleItems.withLock {
                    Self.mobileUpdate(update, visibleItems: &$0, workspace: grant.canViewDetails ? root : nil)
                }
                switch update.kind {
                case let .snapshot(snapshot) where grant.canSend:
                    safeUpdate.snapshot.requests = snapshot.requests.compactMap {
                        Self.mobileRequest($0, presenter: threadID.rawValue, grant: grant, workspace: root)
                    }
                case let .delta(delta) where grant.canSend:
                    safeUpdate.delta.requests = delta.requests.compactMap {
                        Self.mobileRequest($0, presenter: threadID.rawValue, grant: grant, workspace: root)
                    }
                default: break
                }
                let mapped = safeUpdate
                let (visible, trimmed) = shown.withLock { shown -> (Bool, VPThreadUpdate) in
                    var update = mapped
                    return (Self.trim(&update, shown: &shown), update)
                }
                guard visible else { return }
                let bytes = try trimmed.serializedData()
                transport.send(.with {
                    $0.streamItem = .with { $0.sid = open.sid; $0.seq = seq; $0.payload = bytes }
                })
            }
            try await ThreadSubscription(host: host, threadID: threadID,
                                         window: Int(window == 0 ? 60 : min(100, window)),
                                         mapThread: composerSummary, send: sender)
                .runThread(resume: open.resumeCursor)
            if permitted() { end(open.sid, error: nil) }
        } catch is CancellationError {
        } catch {
            if permitted() { end(open.sid, error: VPErrorCode.hostInternal) }
        }
    }

    private func watchStatuses(_ ids: [ThreadID], sid: UInt64) async {
        let watched = Set(ids)
        let (busID, stream) = host.processor.bus.subscribeForCatchUp()
        defer { host.processor.bus.unsubscribe(busID) }
        var shown: [ThreadID: VPThreadSummary] = [:]
        func publish(_ rows: [(seq: UInt64, record: ThreadRecord)]) async throws {
            guard !rows.isEmpty else { return }
            let instances = await host.instanceMap()
            for (seq, record) in rows {
                let summary = Self.summary(composerSummary(record, instances))
                let previous = shown.updateValue(summary, forKey: record.id)
                guard previous != summary else { continue }
                var update = VPThreadUpdate()
                if previous == nil { update.snapshot.thread = summary } else { update.delta.thread = summary }
                guard permitted() else { throw CancellationError() }
                let bytes = try update.serializedData()
                transport.send(.with { $0.streamItem = .with { $0.sid = sid; $0.seq = seq; $0.payload = bytes } })
            }
        }
        do {
            var (cursor, threads) = try host.store.threadsWithHead(ids)
            try await publish(threads.map { (seq: cursor, record: $0) })
            for await notification in stream {
                try Task.checkCancellation()
                let events = notification.events.filter { $0.seq > cursor }
                guard let first = events.first else { continue }
                if first.seq != cursor + 1 {
                    (cursor, threads) = try host.store.threadsWithHead(ids)
                    try await publish(threads.map { (seq: cursor, record: $0) })
                    continue
                }
                var latest: [ThreadID: (seq: UInt64, record: ThreadRecord)] = [:]
                for event in events {
                    if case let .thread(record) = event.payload, watched.contains(record.id) {
                        latest[record.id] = (event.seq, record)
                    }
                }
                try await publish(latest.values.sorted { $0.seq < $1.seq })
                cursor = notification.lastSeq
            }
            if !Task.isCancelled, permitted() { end(sid, error: nil) }
        } catch is CancellationError {
        } catch {
            if permitted() { end(sid, error: VPErrorCode.hostInternal) }
        }
    }

    static func trim(_ update: inout VPThreadUpdate, shown: inout VPThreadSummary?) -> Bool {
        switch update.kind {
        case let .snapshot(snapshot):
            shown = snapshot.thread
            return true
        case var .delta(delta):
            if delta.hasThread {
                if delta.thread == shown { delta.clearThread() } else { shown = delta.thread }
            }
            update.delta = delta
            return delta.hasThread || !delta.items.isEmpty || !delta.appends.isEmpty || !delta.requests.isEmpty
        case nil:
            return false
        }
    }

    private func end(_ id: UInt64, error: String?) {
        transport.send(.with {
            $0.streamEnd = .with {
                $0.sid = id
                if let error { $0.error = VPVeilError(code: error) }
            }
        })
    }

    // The page and the stream share one projection. Build fresh messages so new
    // local-only fields cannot accidentally cross the remote access boundary.
    private static func carriesText(_ item: VPItem) -> Bool {
        switch item.kind {
        case .userMessage, .assistantMessage, .reasoning, .webSearch: true
        default: false
        }
    }

    // ZCode wraps individual invocations in a working-directory change.
    // Only recognize a single, literal directory prefix, never arbitrary shell chains.
    private static func invocation(_ command: String) -> ArraySlice<Substring> {
        let args = command.split(whereSeparator: \.isWhitespace)[...]
        guard args.count >= 4, args[0] == "cd", args[2] == "&&",
              args[1].allSatisfy({ $0.isLetter || $0.isNumber || "/._-".contains($0) }) else { return args }
        return args.dropFirst(3)
    }

    static func testRun(_ command: VPCommandInfo, completed: Bool) -> (detected: Bool, passed: UInt32?) {
        let args = invocation(command.command)
        guard let name = args.first?.split(separator: "/").last else { return (false, nil) }
        let python = ["python", "python3"].contains(name) && args.dropFirst().drop(while: { $0 == "-B" }).prefix(2).elementsEqual(["-m", "unittest"])
        let tests = python || name == "pytest" ||
            (["npm", "bun", "pnpm", "yarn", "cargo", "go", "swift"].contains(name) && args.dropFirst().first == "test")
        guard tests, completed, !command.hasExitCode || command.exitCode == 0 else { return (tests, nil) }
        let lines = command.outputSummary.split(whereSeparator: \.isNewline)
        if python, lines.last == "OK", let ran = lines.last(where: { $0.hasPrefix("Ran ") }) {
            let parts = ran.split(separator: " ")
            if parts.count >= 4, ["test", "tests"].contains(parts[2]) { return (true, UInt32(parts[1])) }
        }
        return (true, nil)
    }

    // Only detail-enabled devices receive project-relative labels. Never send
    // a workspace root or parent directories of files outside that workspace.
    private static func fileLabel(_ path: String, workspace: String?) -> String {
        guard let name = path.split(separator: "/").last, name != ".", name != "..",
              name.utf8.count <= 255, !path.contains("\\"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return "" }
        guard let workspace, workspace.hasPrefix("/"), workspace != "/",
              let relative = relativeFile(path, root: workspace), relative.utf8.count <= 512,
              !relative.hasPrefix("~"), !relative.contains(":") else { return String(name) }
        return relative
    }

    private static func mobileToolTitle(_ call: VPToolCallInfo, workspace: String?) -> String {
        let title = call.tool.lowercased()
        let named = title.hasPrefix("read `") || title.hasPrefix("reading ")
        guard named || ["read", "read_file", "readfile", "read file"].contains(title),
              call.server.isEmpty, !call.hasSubagent else { return call.tool }
        let fallback = named ? "Read" : call.tool
        guard call.argumentsSummary.utf8.count <= 8192,
              let input = try? JSONSerialization.jsonObject(with: Data(call.argumentsSummary.utf8)) as? [String: Any],
              let path = ["filePath", "file_path", "path", "target_file"].compactMap({ input[$0] as? String }).first
        else { return fallback }
        let label = fileLabel(path, workspace: workspace)
        return label.isEmpty ? fallback : "Read \(label)"
    }

    static func mobileItem(_ item: VPItem, workspace: String? = nil) -> VPItem {
        func basename(_ path: String) -> String { String(path.split(separator: "/").last ?? "") }
        return .with { row in
            row.id = item.id
            row.threadID = item.threadID
            row.turnID = item.turnID
            row.ordinal = item.ordinal
            row.kind = item.kind
            row.status = item.status
            if carriesText(item) {
                row.text = item.text
                row.textTruncated = item.textTruncated
            }
            row.historyAnswers = item.historyAnswers.map { pair in
                .with { $0.question = pair.question; $0.answer = pair.answer }
            }
            switch item.kind {
            case .reasoning:
                row.createdAtMs = item.createdAtMs
                row.updatedAtMs = item.updatedAtMs
            case .userMessage:
                row.attachments = item.attachments.map { file in
                    .with { $0.fileName = basename(file.fileName); $0.byteSize = file.byteSize; $0.mediaType = file.mediaType }
                }
            case .command:
                // Never include shell arguments, working directories or terminal output.
                row.command = .with {
                    if let first = invocation(item.command.command).first {
                        let name = basename(String(first))
                        if !name.isEmpty, name.utf8.count <= 64,
                           name.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }) {
                            $0.command = name
                        }
                    }
                    if item.command.hasExitCode { $0.exitCode = item.command.exitCode }
                    $0.durationMs = item.command.durationMs
                    let tests = Self.testRun(item.command, completed: item.status == .completed)
                    $0.testRun = tests.detected
                    if let count = tests.passed { $0.passedTests = count }
                }
            case .fileChange:
                row.fileChanges = item.fileChanges.map { file in
                    .with {
                        $0.path = fileLabel(file.path, workspace: workspace)
                        $0.movedFrom = fileLabel(file.movedFrom, workspace: workspace)
                        $0.kind = file.kind
                        $0.additions = file.additions
                        $0.deletions = file.deletions
                    }
                }
            case .toolCall:
                row.toolCall = .with {
                    $0.tool = mobileToolTitle(item.toolCall, workspace: workspace)
                    if item.toolCall.hasSubagent {
                        let child = item.toolCall.subagent
                        $0.subagent = .with {
                            $0.name = child.name
                            $0.driver = child.driver
                            $0.toolCount = child.toolCount
                            $0.stepCount = child.stepCount
                            $0.reportedOutcome = child.reportedOutcome
                        }
                    }
                }
            case .plan:
                row.plan = .with {
                    $0.explanation = item.plan.explanation
                    $0.steps = item.plan.steps.map { step in .with { $0.text = step.text; $0.status = step.status } }
                }
            case .notice, .agentSwitch:
                row.notice = .with {
                    $0.code = item.notice.code
                    if ["agent.switched", "context.sync"].contains(item.notice.code) {
                        $0.args = item.notice.args.filter { ["from", "to"].contains($0.key) }
                    }
                }
            case .error:
                row.error = VPVeilError(code: item.error.code)
            default: break
            }
        }
    }

    // Only the presenting conversation receives the card. A resolution is
    // just a removal, never a copy of the user's answers or decline feedback.
    static func mobileRequest(_ request: VPRuntimeRequest, presenter: String,
                              grant: MobilePairingWire.Grant, workspace: String? = nil) -> VPRuntimeRequest? {
        guard grant.canSend, request.presentThreadID == presenter,
              grant.permits(presenter), grant.permits(request.threadID) else { return nil }
        return .with { row in
            row.id = request.id
            row.presentThreadID = presenter
            row.status = request.status
            guard request.status == .open else { return }
            row.threadID = request.threadID
            row.kind = request.kind
            if request.kind == .fileChangeApproval { row.itemID = request.itemID }
            row.risk = request.risk
            row.sourceLabel = request.sourceLabel
            row.command = request.command
            row.cwd = request.cwd
            row.reason = request.reason
            row.paths = request.paths
            // Display aliases once without changing the underlying approval
            // or risk evaluation. Preserve patterns and delegated paths.
            if request.kind == .fileChangeApproval, request.threadID == presenter,
               let root = workspace, root.hasPrefix("/"), request.paths.count > 1 {
                let prefix = root.hasSuffix("/") ? root : root + "/"
                let targets = Set(request.paths.filter { $0.hasPrefix("/") }.map { Data($0.utf8) })
                row.paths.removeAll { path in
                    !path.hasPrefix("/") && !path.isEmpty &&
                    !path.contains(where: { "*?[]{}!()\\".contains($0) }) &&
                    targets.contains(Data((prefix + path).utf8))
                }
            }
            row.options = request.options
            if request.hasThreadReadScope { row.threadReadScope = request.threadReadScope }
            row.questions = request.questions.map { question in
                var copy = question
                if copy.secret { copy.prefill = "" }
                return copy
            }
        }
    }

    private static func summary(_ thread: VPThreadSummary) -> VPThreadSummary {
        .with {
            $0.id = thread.id
            $0.title = thread.title
            $0.pinned = thread.pinned
            $0.workMode = thread.workMode
            $0.runtimeMode = thread.runtimeMode
            $0.driver = thread.driver
            $0.selection = mobileSelection(thread.selection)
            $0.lifecycle = thread.lifecycle
            $0.status = thread.status
            if thread.hasStatusError, thread.status == .cannotRun ||
                (thread.status == .failed && thread.statusError.code == VPErrorCode.providerModelUnavailable) {
                $0.statusError.code = thread.statusError.code
            }
            $0.pendingRequests = thread.pendingRequests
        }
    }

    static func mobileUpdate(_ update: VPThreadUpdate, visibleItems: inout Set<String>,
                             workspace: String? = nil) -> VPThreadUpdate {
        switch update.kind {
        case let .snapshot(snapshot):
            visibleItems = Set(snapshot.items.filter(carriesText).map(\.id))
            return .with { $0.snapshot = .with {
                $0.thread = summary(snapshot.thread)
                $0.items = snapshot.items.map { mobileItem($0, workspace: workspace) }
                $0.hasMoreBefore_p = snapshot.hasMoreBefore_p
            } }
        case let .delta(delta):
            for item in delta.items {
                if carriesText(item) { visibleItems.insert(item.id) }
                else { visibleItems.remove(item.id) }
            }
            let appends = delta.appends.filter { visibleItems.contains($0.itemID) }
            return .with { $0.delta = .with {
                if delta.hasThread { $0.thread = summary(delta.thread) }
                $0.items = delta.items.map { mobileItem($0, workspace: workspace) }
                $0.appends = appends.map { op in
                    .with { $0.itemID = op.itemID; $0.text = op.text; $0.replace = op.replace }
                }
            } }
        case nil: return VPThreadUpdate()
        }
    }
}
