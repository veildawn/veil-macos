import Foundation
import VeilEngine
import VeilProtocol

/// A single local Kimi server owns the conversation and every prompt in it.
/// The catalog still comes from ACP. Never open the same session in both.
actor KimiSession: ProviderSession {
    nonisolated let capabilities = ACPProfile.kimi.capabilities
    nonisolated let events: AsyncStream<SessionEvent>
    private let output: AsyncStream<SessionEvent>.Continuation
    private let transport: KimiTransport
    private let id: String
    private let workspace: String
    private let defaultModel: String?
    private var instructions: String?
    private var turn: String?
    private var pending = Set<String>()
    private var started = false
    private var idle = false
    private var todos = TodoUpdates()
    private var streaming: [String: ItemKind] = [:]
    private var kimiChildren = KimiChildren()
    private var agentToolIDs = Set<String>()
    private var lastActiveTurn: String?
    private var requests: [String: JSONValue] = [:]
    private var outcome: TurnOutcome = .completed
    private var compacting = false
    private var closed = false

    private init(_ transport: KimiTransport, id: String, request: SessionRequest) {
        self.transport = transport
        self.id = id
        workspace = request.workspacePath
        defaultModel = request.defaultModelID
        instructions = request.systemInstructions
        (events, output) = AsyncStream.makeStream()
        output.yield(SessionEvent(.sessionReady(nativeSessionID: id)))
    }

    static func profile(_ mode: RuntimeMode, selection: ModelSelection? = nil, defaultModel: String? = nil) -> JSONValue {
        // The local server calls ACP's "default" mode "manual".
        let permission = mode == .supervised ? "manual" : ACPProfile.kimi.sessionModes[mode] ?? "manual"
        var config: [String: JSONValue] = ["permission_mode": .string(permission)]
        if let selection {
            if let model = selection.model ?? defaultModel, model != "default", !model.isEmpty { config["model"] = .string(model) }
            if let effort = selection.options[VPSelectionOption.effort], !effort.isEmpty, effort != "default" {
                config["thinking"] = .string(effort)
            }
        }
        return .object(config)
    }

    static func open(_ transport: KimiTransport, request: SessionRequest) async throws -> KimiSession {
        do {
            let id: String
            if let stored = request.resumeNativeSessionID {
                id = stored
            } else {
                let data = try await transport.call("", [
                    "cwd": .string(request.workspacePath),
                    "agent_config": profile(request.runtimeMode, selection: request.selection, defaultModel: request.defaultModelID),
                ])
                guard let created = data["id"]?.string else { throw ProviderFailure(VPErrorCode.providerProtocolError) }
                id = created
            }
            guard id.wholeMatch(of: /[a-zA-Z0-9_-]+/) != nil else { throw ProviderFailure(VPErrorCode.providerSessionLost) }
            try await transport.subscribe(id)
            let session = KimiSession(transport, id: id, request: request)
            Task { await session.readEvents() }
            return session
        } catch {
            await transport.close()
            throw error
        }
    }

    private func emit(_ event: AgentEvent) { output.yield(SessionEvent(event, nativeTurnID: turn)) }

    private func readEvents() async {
        do {
            while !closed {
                let frame = try await transport.read()
                if frame["type"] == "ping" {
                    try await transport.socket.send(.string(#"{"type":"pong"}"#))
                } else if frame["session_id"]?.string == id {
                    await receive(frame)
                }
            }
        } catch {
            guard !closed else { return }
            emit(.sessionExited(DomainError(VPErrorCode.providerProcessExited, ["driver": "kimi"])))
            await close()
        }
    }

    func startTurn(_ start: TurnStart) async throws {
        guard turn == nil, !closed else { throw ProviderFailure(VPErrorCode.threadBusy) }
        try await transport.call("/" + id + "/profile", [
            "agent_config": Self.profile(start.runtimeMode, selection: start.selection, defaultModel: defaultModel),
        ])
        let key = start.input.last?.itemID.rawValue ?? start.turnID.rawValue
        turn = start.turnID.rawValue
        lastActiveTurn = turn
        do {
            try await submit(start.input, key: key, steer: false)
            instructions = nil
        } catch {
            turn = nil
            throw error
        }
    }

    func steer(_ input: TurnInput) async throws {
        guard turn != nil, !compacting, !closed else { throw ProviderFailure(VPErrorCode.threadNotRunning) }
        try await submit([input], key: input.itemID.rawValue, steer: true)
    }

    private func submit(_ inputs: [TurnInput], key: String, steer: Bool) async throws {
        var content: [JSONValue] = []
        let skillLeads = !steer && inputs.first(where: { $0.handoffFrom == nil })?.skillInput == .leading
        let instructionBlock: JSONValue? = (!steer && instructions?.isEmpty == false)
            ? ["type": "text", "text": .string(ProviderMapping.annotatedInstructions(instructions!))] : nil
        if !skillLeads, let instructionBlock { content.append(instructionBlock) }
        for input in inputs {
            if !input.text.isEmpty { content.append(["type": "text", "text": .string(input.text)]) }
            for file in input.attachments {
                guard let path = file.path else { throw ProviderFailure(VPErrorCode.invalidArgument) }
                if file.isImage || file.mediaType.hasPrefix("video/") {
                    content.append(["type": file.isImage ? "image" : "video", "source": ["kind": "path", "path": .string(path)]])
                } else {
                    content.append(["type": "file", "path": .string(path)])
                }
            }
        }
        if skillLeads, let instructionBlock { content.append(instructionBlock) }
        pending.insert(key)
        do {
            let result = try await transport.call("/" + id + "/prompts/" + key, [
                "content": .array(content), "delivery": steer ? "steer" : "queue",
            ], method: "PUT")
            guard result["prompt_id"]?.string == key, ["turn", "queue", "steer"].contains(result["accepted_as"]?.string)
            else { throw SteeringError.unconfirmed }
        } catch {
            pending.remove(key)
            if steer { finishIfIdle() }
            throw error
        }
    }

    func setRuntimeMode(_ mode: RuntimeMode) async throws {
        try await transport.call("/" + id + "/profile", ["agent_config": Self.profile(mode)])
    }

    func interrupt() async throws {
        guard turn != nil else { return }
        try await transport.call("/" + id + ":cancel")
        pending.removeAll()
        finishIfIdle()
    }

    static func rollbackID(_ boundary: String?) -> String? {
        guard let boundary, boundary.hasPrefix("kimi:"), boundary.count > 5 else { return nil }
        return String(boundary.dropFirst(5))
    }

    func rollback(_ target: ProviderRollback) async throws -> String? {
        guard !closed, turn == nil, !compacting, let native = Self.rollbackID(target.nativeTurnID) else {
            throw ProviderFailure(VPErrorCode.turnRollbackUnsupported, ["driver": "kimi"])
        }
        let result = try await transport.call("/" + id + ":undo", ["turn_id": .string(native)])
        guard result["removed_turn_ids"]?.array?.contains(.string(native)) == true else {
            throw ProviderFailure(VPErrorCode.turnRollbackUnsupported, ["driver": "kimi"])
        }
        return nil
    }

    func compact() async throws {
        guard turn == nil else { throw ProviderFailure(VPErrorCode.threadBusy) }
        turn = UUID().uuidString
        compacting = true
        started = true
        emit(.turnStarted(nativeTurnID: turn))
        do { try await transport.call("/" + id + ":compact") }
        catch { compacting = false; started = false; turn = nil; throw error }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        output.finish()
        await transport.close()
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        guard let request = requests[nativeRequestID] else { throw DecisionSendError.notPending }
        let reply = Self.reply(request, decision)
        try await transport.call("/" + id + "/interactions/" + nativeRequestID, reply)
        requests[nativeRequestID] = nil
    }

    private func finishIfIdle() {
        guard turn != nil, started, idle, pending.isEmpty else { return }
        emit(.turnCompleted(outcome))
        turn = nil
        compacting = false
        started = false
        idle = false
        outcome = .completed
        requests = [:]
        streaming = [:]
        todos = TodoUpdates()
    }

    private func emitChildChanges(_ changes: [SubagentChange]) {
        for change in changes {
            let event: AgentEvent
            switch change.kind {
            case .started: event = .itemStarted(change.item)
            case .updated: event = .itemUpdated(change.item)
            case .completed: event = .itemCompleted(change.item)
            }
            output.yield(SessionEvent(event, nativeTurnID: change.turn))
        }
    }

    private func subscribeChildAgents(_ agentIDs: [String]) async {
        guard !agentIDs.isEmpty else { return }
        try? await transport.subscribeAgents(id, agentIDs: agentIDs)
    }

    private func receive(_ frame: JSONValue) async {
        let agentID = frame["agent_id"]?.string ?? "main"
        let isMain = agentID == "main"
        if frame["type"] == "context" {
            if isMain, let used = frame["context_tokens"]?.tokenCount {
                emit(.contextUpdated(ContextUsage(usedTokens: used, windowTokens: frame["max_context_tokens"]?.tokenCount)))
            }
            return
        }
        if frame["type"]?.string == "task" {
            let result = kimiChildren.task(frame, turn: turn ?? lastActiveTurn, activeTurn: turn)
            emitChildChanges(result.changes)
            await subscribeChildAgents(result.subscribe)
            return
        }
        if !isMain {
            switch frame["type"]?.string {
            case "item.started", "item.ended", "item.delta":
                emitChildChanges(kimiChildren.childFrame(agentID: agentID, frame: frame, activeTurn: turn))
            case "interaction":
                if let key = frame["interaction_id"]?.string {
                    if frame["status"] == "pending", let request = Self.interaction(frame, id: key) {
                        requests[key] = frame
                        emit(.requestOpened(request))
                    } else if requests.removeValue(forKey: key) != nil {
                        emit(.requestWithdrawn(nativeRequestID: key))
                    }
                }
            default: break
            }
            return
        }
        guard turn != nil else { return }
        switch frame["type"]?.string {
        case "item.started", "item.ended":
            guard let item = frame["item"], let key = item["item_id"]?.string else { return }
            if item["type"] == "user_message" {
                for id in item["prompt_ids"]?.array?.compactMap(\.string) ?? [key] {
                    if pending.remove(id) != nil {
                        idle = false
                        if !started {
                            started = true
                            // Steering can create more native turns. Anchor only
                            // the first consumed prompt, never a later steer.
                            let boundary = frame["turn_id"]?.string.map { "kimi:" + $0 }
                            emit(.turnStarted(nativeTurnID: boundary))
                        }
                    }
                }
            } else if item["type"] == "tool_call", let toolName = item["name"]?.string,
                      KimiChildren.isLaunchTool(toolName) || agentToolIDs.contains(key) {
                agentToolIDs.insert(key)
                let failed = item["outcome"]?.string == "failed" || item["error"]?.string != nil
                let result = kimiChildren.mainTool(id: key, patch: item, failed: failed, turn: turn, activeTurn: turn)
                emitChildChanges(result.changes)
                await subscribeChildAgents(result.subscribe)
            } else if item["kind"] == "compaction", frame["type"] == "item.ended" {
                emit(.compaction(.init(item["outcome"] == "completed" ? .completed : .failed,
                                       beforeTokens: item["tokens_before"]?.tokenCount, afterTokens: item["tokens_after"]?.tokenCount)))
            } else if let value = Self.item(item, workspace: workspace) {
                let ended = frame["type"] == "item.ended"
                if value.kind == .assistantMessage || value.kind == .reasoning {
                    streaming[key] = ended ? nil : value.kind
                }
                if let plan = todos.receive(item, ended: ended) { emit(.planUpdated(plan)) }
                emit(ended ? .itemCompleted(value) : .itemStarted(value))
            }
        case "item.updated":
            if let key = frame["item_id"]?.string, agentToolIDs.contains(key), let set = frame["set"] {
                let result = kimiChildren.mainTool(id: key, patch: set, failed: false, turn: turn, activeTurn: turn)
                emitChildChanges(result.changes)
                await subscribeChildAgents(result.subscribe)
            }
        case "item.delta":
            guard let key = frame["item_id"]?.string, let kind = streaming[key],
                  let text = frame["delta"]?.string, ["text", "thinking"].contains(frame["field"]?.string) else { return }
            emit(.textDelta(nativeItemID: key, kind: kind, text: text))
        case "interaction":
            guard let key = frame["interaction_id"]?.string else { return }
            if frame["status"] == "pending", let request = Self.interaction(frame, id: key) {
                requests[key] = frame
                emit(.requestOpened(request))
            } else if requests.removeValue(forKey: key) != nil {
                emit(.requestWithdrawn(nativeRequestID: key))
            }
        case "turn.ended":
            if let usage = frame["turn"]?["usage"] {
                let cached = usage["input_cache_read"]?.tokenCount ?? 0
                emit(.usageUpdated(Usage(inputTokens: (usage["input_other"]?.tokenCount ?? 0) + cached,
                                         cachedInputTokens: cached, outputTokens: usage["output"]?.tokenCount ?? 0)))
            }
            outcome = Self.turnOutcome(frame["turn"])
        case "agent":
            // Steering can end a generation step and open another native turn.
            // Only idle after the last prompt has been consumed releases Veil's queue.
            idle = frame["status"] == "idle" && frame["compacting"] != true
            finishIfIdle()
        default: break
        }
    }
}
