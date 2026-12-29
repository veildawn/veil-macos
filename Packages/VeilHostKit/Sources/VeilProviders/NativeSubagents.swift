import Foundation
import VeilEngine

/// MA-33. One stable timeline item per native launch. Only named fields
/// intended for display cross the provider boundary, never a raw tool payload.
struct NativeChild: Sendable {
    let id: String
    let tool: String
    var info: NativeSubagent
    var task: String?
    var result: String?
    var status: ItemStatus = .inProgress
    private var tools: Set<String> = []
    private var reply = ""
    private(set) var changes: [SubagentContent] = []

    // Only the outgoing event carries writes. A later frame must never replay
    // text deltas from the previous frame.
    var settled: Self {
        var value = self
        value.changes = []
        return value
    }

    init(id: String, tool: String, driver: String) {
        self.id = id
        self.tool = tool
        info = NativeSubagent(driver: driver)
    }

    static func summary(_ value: String?, limit: Int = 1024) -> String? {
        guard let value else { return nil }
        let text = String(decoding: value.utf8.prefix(limit), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    mutating func describe(name: String?, task: String?, model: String? = nil) {
        info.name = Self.summary(name, limit: 160) ?? info.name
        info.model = Self.summary(model, limit: 160) ?? info.model
        if let task, !task.isEmpty, self.task != task {
            self.task = task
            changes.append(.init(.task, task))
        }
    }

    mutating func activity(_ text: String?, toolID: String? = nil) {
        let newTool = toolID.map { tools.insert($0).inserted } ?? false
        if newTool { info.toolCount = max(info.toolCount, UInt32(clamping: tools.count)) }
        guard let text, let label = Self.summary(text, limit: 512), newTool || label != info.progress else { return }
        info.progress = label
        reply = ""
        info.stepCount += 1
        changes.append(.init(.action, text, ordinal: info.stepCount))
    }

    mutating func append(_ text: String) {
        guard !text.isEmpty else { return }
        let continuing = !reply.isEmpty
        if !continuing { info.stepCount += 1 }
        changes.append(.init(.message, text, ordinal: info.stepCount, append: continuing))
        reply = String(decoding: (reply + text).utf8.suffix(512), as: UTF8.self)
        info.progress = Self.summary(reply, limit: 512) ?? info.progress
    }

    /// A complete block confirms (and can correct) the preceding stream.
    mutating func message(_ text: String) {
        guard !text.isEmpty else { return }
        if reply.isEmpty { info.stepCount += 1 }
        changes.append(.init(.message, text, ordinal: info.stepCount))
        info.progress = Self.summary(text, limit: 512)
        reply = ""
    }

    mutating func finish(_ status: ItemStatus, result: String?) {
        self.status = status
        info.reportedOutcome = true
        if let result, !result.isEmpty {
            self.result = Self.summary(result, limit: 512)
            changes.append(.init(.result, result))
        }
    }

    /// A follow-up or a later background round reuses the same child card.
    mutating func reopen() {
        status = .inProgress
        result = nil
        reply = ""
        info.reportedOutcome = false
    }

    var item: AgentItem {
        var details = ToolCallDetails(tool: tool, argumentsSummary: Self.summary(task, limit: 512), resultSummary: result)
        details.subagent = info
        var value = AgentItem(nativeID: id, kind: .toolCall, status: status, toolCall: details)
        value.subagentContext = changes
        return value
    }
}

/// ACP flavors identify the native launch. Ordinary MCP calls remain tools.
public enum ACPSubagentFormat: Sendable {
    case kiro, antigravity, kimi, grok, opencode, minimax

    func nestedTask(_ update: JSONValue) -> String? {
        guard self == .kiro, let meta = update["_meta"]?["kiro"], meta["kind"] != "agent-subtask" else { return nil }
        return meta["agentSubtaskId"]?.string
    }

    func isLaunch(_ call: JSONValue) -> Bool {
        guard call["_meta"]?["is_mcp_tool_call"]?.bool != true else { return false }
        if self == .opencode {
            // OpenCode 2.x ACP sends tool name `subagent` (legacy `task`), kind `think`.
            if call["_meta"]?["opencode/child-session"] != nil { return false }
            if let rawName = call["name"]?.string, !rawName.isEmpty {
                let name = rawName.lowercased()
                return name == "subagent" || name == "task"
            }
            let title = call["title"]?.string?.lowercased()
            return title == "subagent" || title == "task"
        }
        if self == .kiro {
            if call["_meta"]?["kiro"]?["serverName"] != nil { return false }
            if call["_meta"]?["kiro"]?["kind"] == "agent-subtask" { return true }
        }
        guard call["kind"] == nil || call["kind"] == "other" else { return false }
        let title = call["title"]?.string ?? ""
        switch self {
        case .opencode:
            return false
        case .kiro:
            return title == "Sub-agent execution" || title.hasPrefix("Sub-agent: ")
        case .antigravity:
            let native = ["Running start_subagent", "Run start_subagent?", "Running invoke_subagent", "Run invoke_subagent?", "Run invoke_subagent"]
            if native.contains(title) { return true }
            if let swarm = call["_meta"]?["antigravity"]?["swarm"],
               swarm["tool"]?.string == "swarm" || call["rawInput"]?["action"] == "add" {
                return true
            }
            return ["swarm", "Run swarm", "Run swarm?", "Running swarm"].contains(title)
                && call["rawInput"]?["action"] == "add"
        case .kimi:
            return title == "Agent" || title == "AgentSwarm"
        case .grok:
            return title == "spawn_subagent"
        case .minimax:
            return (call["name"]?.string ?? title) == "task"
        }
    }
}

struct ACPChildren: Sendable {
    func owns(_ id: String) -> Bool { sessions[id] != nil }

    private var launches: [String: NativeChild] = [:]
    private var launchByTask: [String: String] = [:]
    private var sessions: [String: (child: NativeChild, turn: String)] = [:]

    mutating func endPrompt() {
        launches.removeAll()
        launchByTask.removeAll()
    }

    /// A spawn acknowledgement can precede work in a different ACP session.
    /// Bind only an id reported by the launch, never a foreign notification.
    mutating func receive(_ update: JSONValue, session: String) -> (AgentItem, String)? {
        guard var entry = sessions[session] else { return nil }
        let status = update["status"]?.string
        if update["toolCallId"]?.string == entry.child.id,
           status == "completed" || status == "failed" || status == "cancelled" {
            let output = update["rawOutput"]
            let text = output?.string ?? output?["content"]?.string ?? output?["text"]?.string ?? ACPMapping.text(update["content"])
            let itemStatus: ItemStatus = status == "failed" ? .failed : (status == "cancelled" ? .interrupted : .completed)
            entry.child.finish(itemStatus, result: text)
            sessions[session] = nil
        } else {
            guard Self.progress(update, child: &entry.child) else { return nil }
            sessions[session] = (entry.child.settled, entry.turn)
        }
        return (entry.child.item, entry.turn)
    }

    /// Kiro multiplexes child work into the parent's ACP session. Even when a
    /// child frame precedes the launch or follows its result it cannot become
    /// parent text, a parent plan, or an independent tool in the parent turn.
    mutating func route(_ update: JSONValue, task: String) -> AgentItem? {
        guard let id = launchByTask[task], var child = launches[id], child.status == .inProgress else { return nil }
        guard Self.progress(update, child: &child) else { return nil }
        launches[id] = child.settled
        return child.item
    }

    private static func progress(_ update: JSONValue, child: inout NativeChild) -> Bool {
        let previous = child.info
        switch update["sessionUpdate"]?.string {
        case "agent_message_chunk":
            guard let text = update["content"]?["text"]?.string, !text.isEmpty else { return false }
            child.append(text)
        case "tool_call", "tool_call_update":
            child.activity(update["title"]?.string, toolID: update["toolCallId"]?.string)
        default: return false
        }
        return previous != child.info || !child.changes.isEmpty
    }

    mutating func launch(_ call: JSONValue, update: JSONValue, format: ACPSubagentFormat, driver: String, turn: String) -> AgentItem? {
        guard let id = call["toolCallId"]?.string, launches[id] != nil || format.isLaunch(call) else { return nil }
        let title = call["title"]?.string ?? ""
        var child = launches[id] ?? NativeChild(id: id, tool: title, driver: driver)
        let input = call["rawInput"]
        let output = call["rawOutput"] ?? update["rawOutput"]
        let mergedContent = call["content"] ?? update["content"]
        var name = input?["name"]?.string ?? input?["subagent_type"]?.string
        var task = input?["prompt"]?.string ?? input?["description"]?.string
        switch format {
        case .opencode, .minimax:
            // ACPSession routes these calls to provider-specific child trackers.
            return nil
        case .kiro:
            if let key = call["_meta"]?["kiro"]?["agentSubtaskId"]?.string { launchByTask[key] = id }
            if name == nil, title.hasPrefix("Sub-agent: ") { name = String(title.dropFirst("Sub-agent: ".count)) }
        case .antigravity:
            name = input?["Role"]?.string ?? call["_meta"]?["antigravity"]?["swarm"]?["role"]?.string ?? name
            task = input?["Prompt"]?.string ?? input?["brief"]?.string ?? task
            if let batch = input?["Subagents"]?.array {
                name = batch.prefix(32).compactMap { $0["Role"]?.string }.joined(separator: ", ")
                task = batch.prefix(32).compactMap { $0["Prompt"]?.string }.joined(separator: "\n")
            }
        case .kimi, .grok:
            // Kimi replaces the launch title with status updates on the same id.
            if title != child.tool { child.activity(title) }
        }
        child.describe(name: name, task: task, model: output?["model"]?.string ?? input?["model"]?.string)
        let status = call["status"]?.string
        if status == "completed" || status == "failed" || status == "cancelled" {
            let result = output?.string ?? output?["text"]?.string ?? output?["content"]?.string ?? ACPMapping.text(mergedContent)
            var session = output?["conversation_id"]?.string
            if format == .grok, let text = output?["text"]?.string,
               let line = text.split(separator: "\n").first(where: { $0.hasPrefix("subagent_id:") }) {
                session = line.dropFirst("subagent_id:".count).trimmingCharacters(in: .whitespaces)
            }
            if let session, !session.isEmpty, status == "completed" {
                sessions[session] = (child.settled, turn)
            } else if output?["status"] == "async_launched", status == "completed" {
                child.activity(result)
            } else {
                let itemStatus: ItemStatus = status == "failed" ? .failed : (status == "cancelled" ? .interrupted : .completed)
                child.finish(itemStatus, result: result)
            }
        }
        launches[id] = child.settled
        return child.item
    }
}

/// Codex calls wait and close with their own call ids, sometimes for several
/// receivers. A successful spawn only says a child was started.
struct CodexChildren: Sendable {
    var driver = "codex"
    struct Entry: Sendable {
        var child: NativeChild
        let turn: String
        var finalMessage: String?

        var settled: Self {
            var entry = self
            entry.child = child.settled
            if child.status != .inProgress { entry.finalMessage = nil }
            return entry
        }
    }
    private var byReceiver: [String: Entry] = [:]
    private var pending: [String: Entry] = [:]
    private var earlyNotifications: [String: [(method: String, params: JSONValue)]] = [:]

    func owns(_ receiver: String) -> Bool { byReceiver[receiver] != nil }
    func turnForReceiver(_ receiver: String) -> String? { byReceiver[receiver]?.turn }

    mutating func subagentActivity(_ item: JSONValue, turn: String, completed: Bool) -> [Entry] {
        guard let id = item["id"]?.string else { return [] }
        let receiver = item["threadId"]?.string ?? item["receiverThreadId"]?.string
        var entry = (receiver.flatMap { byReceiver[$0] })
            ?? pending[id]
            ?? Entry(child: NativeChild(id: id, tool: "subAgentActivity", driver: driver), turn: turn)
        let name = item["agentPath"]?.string ?? item["agentNickname"]?.string ?? item["agentType"]?.string
        entry.child.describe(name: name, task: item["prompt"]?.string, model: item["model"]?.string)
        let statusStr = item["status"]?.string
        if statusStr == "interrupted" {
            entry.child.finish(.interrupted, result: item["message"]?.string)
        } else if statusStr == "failed" || statusStr == "errored" {
            entry.child.finish(.failed, result: item["message"]?.string)
        } else if completed || statusStr == "completed" {
            entry.child.finish(.completed, result: item["message"]?.string ?? entry.finalMessage)
        }
        if let receiver { byReceiver[receiver] = entry.settled } else { pending[id] = entry.settled }
        return [entry]
    }

    mutating func collaboration(_ call: JSONValue, turn: String, completed: Bool) -> [Entry] {
        guard let id = call["id"]?.string, let tool = call["tool"]?.string else { return [] }
        let states = call["agentsStates"]?.object ?? [:]
        let receivers = Set((call["receiverThreadIds"]?.array ?? []).compactMap(\.string)).union(states.keys).sorted()
        let spawning = tool == "spawnAgent"
        let reopening = ["sendInput", "sendMessage", "followupTask", "resumeAgent"].contains(tool)
        var launch = pending[id] ?? Entry(child: NativeChild(id: id, tool: tool, driver: driver), turn: turn)
        if spawning {
            launch.child.describe(name: nil, task: call["prompt"]?.string, model: call["model"]?.string)
            if completed { pending[id] = nil } else { pending[id] = launch.settled }
            if call["status"] == "failed" { launch.child.finish(.failed, result: nil) }
            if receivers.isEmpty { return [launch] }
        }
        var changes: [Entry] = []
        for (index, receiver) in receivers.enumerated() {
            var entry: Entry
            if let known = byReceiver[receiver] {
                entry = known
                if reopening && entry.child.status != .inProgress {
                    entry.child.status = .inProgress
                    entry.child.result = nil
                }
            } else if spawning && index == 0 {
                entry = launch
            } else {
                guard spawning || states[receiver] != nil else { continue }
                entry = Entry(child: NativeChild(id: "child-\(receiver)", tool: tool, driver: driver), turn: turn)
            }
            if spawning { entry.child.describe(name: nil, task: launch.child.task, model: launch.child.info.model) }
            byReceiver[receiver] = entry.settled
            if let buffered = earlyNotifications.removeValue(forKey: receiver) {
                for note in buffered {
                    if let updated = applyNotification(note.method, params: note.params, receiver: receiver) {
                        entry = updated
                    }
                }
            }
            let report = states[receiver]
            let result = report?["message"]?.string
            switch report?["status"]?.string {
            case "completed": entry.child.finish(.completed, result: result ?? entry.finalMessage)
            case "errored", "notFound": entry.child.finish(.failed, result: result ?? entry.finalMessage)
            case "interrupted", "shutdown":
                if entry.child.status == .inProgress { entry.child.finish(.interrupted, result: result ?? entry.finalMessage) }
            case "pendingInit", "running":
                if entry.child.status != .inProgress {
                    entry.child.status = .inProgress
                    entry.child.result = nil
                }
                entry.child.activity(result)
            default:
                if tool == "closeAgent", completed, call["status"] == "completed", entry.child.status == .inProgress {
                    entry.child.finish(.interrupted, result: nil)
                }
            }
            byReceiver[receiver] = entry.settled
            changes.append(entry)
        }
        return changes
    }

    mutating func notification(_ method: String, params: JSONValue, receiver: String) -> Entry? {
        if byReceiver[receiver] == nil {
            if method != "turn/completed" && earlyNotifications.count < 32 {
                var queue = earlyNotifications[receiver] ?? []
                if queue.count < 64 {
                    queue.append((method, params))
                    earlyNotifications[receiver] = queue
                }
            }
            return nil
        }
        return applyNotification(method, params: params, receiver: receiver)
    }

    private mutating func applyNotification(_ method: String, params: JSONValue, receiver: String) -> Entry? {
        guard var entry = byReceiver[receiver] else { return nil }
        if method == "turn/started" {
            if entry.child.status != .inProgress {
                entry.child.status = .inProgress
                entry.child.result = nil
                byReceiver[receiver] = entry.settled
                return entry
            }
            return nil
        }
        guard entry.child.status == .inProgress else { return nil }
        switch method {
        case "thread/tokenUsage/updated":
            guard let total = params["tokenUsage"]?["total"]?["totalTokens"]?.tokenCount,
                  total != entry.child.info.reportedTokens else { return nil }
            entry.child.info.reportedTokens = total
        case "item/agentMessage/delta":
            guard let delta = params["delta"]?.string else { return nil }
            entry.child.append(delta)
        case "item/completed":
            guard let item = params["item"], item["type"] == "agentMessage", let text = item["text"]?.string else { return nil }
            entry.child.message(text)
            if item["phase"] != "commentary" { entry.finalMessage = text }
        case "item/started":
            guard let item = params["item"], let kind = item["type"]?.string,
                  ["commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch"].contains(kind) else { return nil }
            entry.child.activity(item["tool"]?.string ?? item["command"]?.string ?? item["query"]?.string, toolID: item["id"]?.string)
        case "turn/completed":
            switch params["turn"]?["status"]?.string {
            case "completed": entry.child.finish(.completed, result: entry.finalMessage)
            case "interrupted": entry.child.finish(.interrupted, result: nil)
            case "failed": entry.child.finish(.failed, result: params["turn"]?["error"]?["message"]?.string)
            default: return nil
            }
        default: return nil
        }
        byReceiver[receiver] = entry.settled
        return entry
    }
}

/// Claude and ZCode expose one Agent tool and tag the nested work with the
/// parent's tool id. Shell tasks sharing the task notification API are ignored.
struct AgentTools: Sendable {
    var children: [String: NativeChild] = [:]
    private var taskCalls: [String: String] = [:]

    mutating func start(id: String, tool: String, input: JSONValue?, driver: String) -> AgentItem {
        var child = children[id] ?? NativeChild(id: id, tool: tool, driver: driver)
        child.describe(name: input?["name"]?.string ?? input?["subagent_type"]?.string,
                       task: input?["prompt"]?.string ?? input?["description"]?.string, model: input?["model"]?.string)
        children[id] = child.settled
        return child.item
    }

    mutating func result(id: String, text: String?, failed: Bool, background: Bool) -> AgentItem? {
        guard var child = children[id] else { return nil }
        if child.status == .inProgress {
            if background && !failed { child.activity(text) }
            else { child.finish(failed ? .failed : .completed, result: text) }
            children[id] = child.settled
        }
        return child.item
    }

    mutating func pruneCompleted() {
        children = children.filter { $0.value.status == .inProgress }
        let activeIDs = Set(children.keys)
        taskCalls = taskCalls.filter { activeIDs.contains($0.value) }
    }

    mutating func claude(_ frame: JSONValue) -> AgentItem? {
        if frame["type"] == "system" {
            let task = frame["task_id"]?.string
            let knownID = frame["tool_use_id"]?.string ?? task.flatMap { taskCalls[$0] }
            if let knownID, var child = children[knownID], child.status == .inProgress {
                if let task { taskCalls[task] = knownID }
                if let total = frame["usage"]?["total_tokens"]?.tokenCount {
                    child.info.reportedTokens = total
                }
                if let count = frame["usage"]?["tool_uses"]?.int {
                    child.info.toolCount = max(child.info.toolCount, UInt32(clamping: count))
                }
                switch frame["subtype"]?.string {
                case "task_started", "task_progress":
                    child.activity(frame["description"]?.string ?? frame["last_tool_name"]?.string)
                case "task_notification":
                    let status: ItemStatus
                    switch frame["status"]?.string {
                    case "completed": status = .completed
                    case "failed": status = .failed
                    case "stopped": status = .interrupted
                    default: return nil
                    }
                    child.finish(status, result: frame["summary"]?.string)
                default: return nil
                }
                children[knownID] = child.settled
                return child.item
            }
            if frame["subtype"]?.string == "task_started",
               frame["tool_use_id"]?.string != nil,
               frame["task_type"]?.string == nil || frame["task_type"]?.string == "local_agent" {
                // Only pre-register if it's an agent subtask or wait — bash tasks must be ignored!
                // Note: NativeSubagentTests passes task_started with tool_use_id: "bash" expecting nil when not started via Agent.
                return nil
            }
            return nil
        }
        guard let id = frame["parent_tool_use_id"]?.string ?? frame["agent_id"]?.string,
              var child = children[id], child.status == .inProgress else { return nil }
        let frameType = frame["type"]?.string
        if frameType == "stream_event" || (frameType == nil && frame["event"] != nil) {
            if let text = frame["event"]?["delta"]?["text"]?.string
                ?? frame["event"]?["content_block"]?["text"]?.string, !text.isEmpty {
                child.append(text)
            } else {
                return nil
            }
        } else if frameType == "assistant" || (frameType == nil && frame["message"] != nil) {
            guard let blocks = frame["message"]?["content"]?.array else { return nil }
            var changed = false
            for block in blocks {
                if block["type"] == "tool_use" {
                    child.activity(block["name"]?.string, toolID: block["id"]?.string)
                    changed = true
                } else if block["type"] == "text", let text = block["text"]?.string, !text.isEmpty {
                    child.message(text)
                    changed = true
                }
            }
            if let model = frame["message"]?["model"]?.string, model != "<synthetic>" {
                child.describe(name: nil, task: nil, model: model)
                changed = true
            }
            guard changed else { return nil }
        } else {
            return nil
        }
        children[id] = child.settled
        return child.item
    }

    mutating func zcode(_ payload: JSONValue) -> AgentItem? {
        guard let id = payload["parentToolCallId"]?.string, var child = children[id], child.status == .inProgress else { return nil }
        child.describe(name: payload["agentType"]?.string, task: nil)
        child.activity(payload["description"]?.string ?? payload["toolName"]?.string,
                       toolID: payload["childToolCallId"]?.string ?? payload["toolCallId"]?.string)
        children[id] = child.settled
        return child.item
    }
}

struct SubagentChange: Sendable {
    enum Kind: Sendable { case started, updated, completed }
    let item: AgentItem
    let turn: String
    let kind: Kind
}

/// Decider drops started/updated items once their turn is terminal and only
/// accepts a completion for an item that already landed in the store. Hold
/// in-progress context while the launch turn is closed and flush it with the
/// final completion. A completion for an already emitted item keeps its kind.
func flushSubagent(child: inout NativeChild, turn: String?, emitted: inout Bool,
                           activeTurn: String?, changed: Bool) -> SubagentChange? {
    guard let turn else { return nil }
    let wasEmitted = emitted
    if wasEmitted && !changed { return nil }
    let turnActive = turn == activeTurn
    if child.status != .inProgress {
        guard turnActive || wasEmitted else {
            emitted = true
            return nil
        }
        let item = child.item
        child = child.settled
        emitted = true
        return SubagentChange(item: item, turn: turn, kind: .completed)
    }
    guard turnActive else { return nil }
    let kind: SubagentChange.Kind = wasEmitted ? .updated : .started
    let item = child.item
    child = child.settled
    emitted = true
    return SubagentChange(item: item, turn: turn, kind: kind)
}

/// OpenCode 2.x `subagent` always launches a child session in the background:
/// the tool call itself finishes immediately with an acknowledgement carrying
/// `metadata.sessionID` and `metadata.status == "running"`, while child progress
/// and lifecycle arrive via the `opencode/session/child_update` notification.
/// Follow-up calls pass `sessionID` and continue the same child card.
struct OpenCodeChildren: Sendable {
    private struct Entry: Sendable {
        var child: NativeChild
        let turn: String
        var currentReply = ""
        var emitted = false
        var sessions: Set<String> = []
    }

    private var entries: [String: Entry] = [:]
    private var callKey: [String: String] = [:]
    private var sessionKey: [String: String] = [:]
    private var early: [String: [JSONValue]] = [:]

    func owns(callID: String) -> Bool { callKey[callID] != nil }

    mutating func launch(call: JSONValue, turn: String, activeTurn: String?) -> [SubagentChange] {
        guard let callID = call["toolCallId"]?.string, !callID.isEmpty else { return [] }
        let input = call["rawInput"]
        let metadata = call["rawOutput"]?["metadata"] ?? call["metadata"]
        let ackText = ACPMapping.text(call["content"])
        let sid = Self.nonEmpty(metadata?["sessionID"]?.string)
            ?? Self.nonEmpty(metadata?["sessionId"]?.string)
            ?? Self.nonEmpty(call["rawOutput"]?["sessionID"]?.string)
            ?? Self.nonEmpty(input?["sessionID"]?.string)
            ?? Self.sessionIDInText(ackText)

        let priorCallKey = callKey[callID]
        let priorSessionKey = (input?["sessionID"]?.string).flatMap { sessionKey[$0] }
            ?? sid.flatMap { sessionKey[$0] }
        let key = priorCallKey ?? priorSessionKey ?? callID
        let isNewCall = priorCallKey == nil
        callKey[callID] = key

        var entry = entries[key] ?? Entry(
            child: NativeChild(id: key, tool: "subagent", driver: "opencode"), turn: turn
        )
        let previousInfo = entry.child.info
        let previousStatus = entry.child.status
        let statusText = call["status"]?.string

        if entry.child.status != .inProgress && isNewCall {
            entry.child.reopen()
        }
        let name = input?["agent"]?.string ?? input?["subagent_type"]?.string ?? input?["name"]?.string
        let task = input?["prompt"]?.string ?? input?["description"]?.string
        entry.child.describe(name: name, task: task, model: input?["model"]?.string)

        if let sid {
            sessionKey[sid] = key
            entry.sessions.insert(sid)
        }

        if statusText == "failed", entry.child.status == .inProgress {
            let errorText = call["rawOutput"]?["error"]?.string
                ?? call["rawOutput"]?["error"]?["message"]?.string ?? ackText
            entry.child.finish(.failed, result: errorText)
        } else if statusText == "completed" {
            let metaStatus = metadata?["status"]?.string
            let isAsync = metaStatus == "running" || (ackText?.contains("(sessionID:") ?? false)
            if !isAsync, entry.child.status == .inProgress {
                entry.child.finish(.completed, result: ackText)
            }
        }

        for bound in entry.sessions.sorted() {
            guard let payloads = early.removeValue(forKey: bound) else { continue }
            for payload in payloads { Self.apply(payload, to: &entry) }
        }

        // Avoid a blank card from a bare `tool_call` before arguments stream in.
        if !entry.emitted && entry.child.task == nil && sid == nil { return [] }
        let changed = previousInfo != entry.child.info || previousStatus != entry.child.status || !entry.child.changes.isEmpty
        let change = flushSubagent(child: &entry.child, turn: entry.turn, emitted: &entry.emitted,
                                   activeTurn: activeTurn, changed: changed)
        entries[key] = entry
        return change.map { [$0] } ?? []
    }

    mutating func receive(_ params: JSONValue, activeTurn: String?) -> [SubagentChange] {
        guard let sid = params["childSessionId"]?.string, !sid.isEmpty,
              params["type"]?.string != nil else { return [] }
        guard let key = sessionKey[sid], var entry = entries[key] else {
            if early.count < 32 || early[sid] != nil {
                var queue = early[sid] ?? []
                if queue.count < 64 { queue.append(params); early[sid] = queue }
            }
            return []
        }
        let previousInfo = entry.child.info
        let previousStatus = entry.child.status
        Self.apply(params, to: &entry)
        let changed = previousInfo != entry.child.info || previousStatus != entry.child.status || !entry.child.changes.isEmpty
        let change = flushSubagent(child: &entry.child, turn: entry.turn, emitted: &entry.emitted,
                                   activeTurn: activeTurn, changed: changed)
        entries[key] = entry
        return change.map { [$0] } ?? []
    }

    private static func apply(_ payload: JSONValue, to entry: inout Entry) {
        switch payload["type"]?.string {
        case "status":
            switch payload["status"]?.string {
            case "running":
                if entry.child.status != .inProgress { entry.child.reopen() }
            case "completed":
                if entry.child.status == .inProgress {
                    entry.child.finish(.completed, result: entry.currentReply.isEmpty ? nil : entry.currentReply)
                }
            case "interrupted":
                if entry.child.status == .inProgress { entry.child.finish(.interrupted, result: nil) }
            case "failed":
                if entry.child.status == .inProgress {
                    let message = payload["error"]?["message"]?.string ?? payload["error"]?.string
                    entry.child.finish(.failed, result: message)
                }
            default: break
            }
        case "update":
            guard entry.child.status == .inProgress, let update = payload["update"] else { return }
            switch update["sessionUpdate"]?.string {
            case "agent_message_chunk":
                guard let text = update["content"]?["text"]?.string, !text.isEmpty else { return }
                entry.child.append(text)
                entry.currentReply = String((entry.currentReply + text).suffix(16384))
            case "tool_call":
                entry.currentReply = ""
                entry.child.activity(update["title"]?.string, toolID: update["toolCallId"]?.string)
            case "tool_call_update":
                entry.child.activity(update["title"]?.string, toolID: update["toolCallId"]?.string)
            default: break
            }
        default: break
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func sessionIDInText(_ text: String?) -> String? {
        guard let text, let match = text.firstMatch(of: /sessionID:\s*([A-Za-z0-9_]+)/) else { return nil }
        return String(match.1)
    }
}

/// Kimi local server emits `task` frames (`kind == "subagent"`, `child_agent_id`,
/// `parent_tool_call_id`, status/outcome/result_summary) plus `agent_refs` on the
/// launching `Agent`/`AgentSwarm` tool item, and per-child conversation frames
/// keyed by top-level `agent_id` when that child agent is subscribed.
struct KimiChildren: Sendable {
    private struct Entry: Sendable {
        var child: NativeChild
        var turn: String?
        var currentReply = ""
        var emitted = false
    }

    private var entries: [String: Entry] = [:]
    private var byAgentID: [String: String] = [:]
    private var byTaskID: [String: String] = [:]
    private var toolFields: [String: [String: JSONValue]] = [:]
    private var parentChildren: [String: [String]] = [:]
    private var subscribedAgents: Set<String> = []
    private var openMessages: Set<String> = []

    static func isLaunchTool(_ name: String) -> Bool { name == "Agent" || name == "AgentSwarm" }

    mutating func mainTool(id: String, patch: JSONValue, failed: Bool,
                           turn: String?, activeTurn: String?) -> (changes: [SubagentChange], subscribe: [String]) {
        var fields = toolFields[id] ?? [:]
        for (key, value) in patch.object ?? [:] where !value.isNull {
            switch value {
            case .string(let s) where s.isEmpty: continue
            case .object(let o) where o.isEmpty: continue
            case .array(let a) where a.isEmpty: continue
            default: break
            }
            fields[key] = value
        }
        toolFields[id] = fields
        let merged = JSONValue.object(fields)
        let input = KimiSession.toolInput(merged)
        let refs = merged["agent_refs"]?.array ?? []

        var changes: [SubagentChange] = []
        var subscriptions: [String] = []
        for ref in refs {
            guard let agentID = Self.nonEmpty(ref["agent_id"]?.string) else { continue }
            let key = agentID
            byAgentID[agentID] = key
            if let taskID = Self.nonEmpty(ref["task_id"]?.string) { byTaskID[taskID] = key }
            var known = parentChildren[id] ?? []
            if !known.contains(key) { known.append(key); parentChildren[id] = known }
            if subscribedAgents.insert(agentID).inserted { subscriptions.append(agentID) }
            upsertFromTool(key: key, input: input, swarmIndex: ref["swarm_index"]?.int,
                           turn: turn, activeTurn: activeTurn, changes: &changes)
        }

        if failed {
            for key in parentChildren[id] ?? [] {
                guard var entry = entries[key], entry.child.status == .inProgress else { continue }
                entry.child.finish(.failed, result: merged["error"]?.string ?? merged["output"]?.string)
                if let change = flushSubagent(child: &entry.child, turn: entry.turn, emitted: &entry.emitted,
                                              activeTurn: activeTurn, changed: true) {
                    changes.append(change)
                }
                entries[key] = entry
            }
        }
        return (changes, subscriptions)
    }

    mutating func task(_ frame: JSONValue, turn: String?, activeTurn: String?) -> (changes: [SubagentChange], subscribe: [String]) {
        guard frame["kind"]?.string == "subagent" else { return ([], []) }
        let childAgentID = Self.nonEmpty(frame["child_agent_id"]?.string)
        let taskID = Self.nonEmpty(frame["task_id"]?.string)
        let parentCallID = Self.nonEmpty(frame["parent_tool_call_id"]?.string)
        guard let key = childAgentID.flatMap({ byAgentID[$0] }) ?? taskID.flatMap({ byTaskID[$0] })
            ?? childAgentID ?? taskID else { return ([], []) }

        if let childAgentID { byAgentID[childAgentID] = key }
        if let taskID { byTaskID[taskID] = key }
        if let parentCallID {
            var known = parentChildren[parentCallID] ?? []
            if !known.contains(key) { known.append(key); parentChildren[parentCallID] = known }
        }
        var subscriptions: [String] = []
        if let childAgentID, subscribedAgents.insert(childAgentID).inserted {
            subscriptions.append(childAgentID)
        }

        var entry = entries[key] ?? Entry(child: NativeChild(id: key, tool: "Agent", driver: "kimi"), turn: turn ?? activeTurn)
        if entry.turn == nil { entry.turn = turn ?? activeTurn }
        let previousInfo = entry.child.info
        let previousStatus = entry.child.status

        let parentFields = parentCallID.flatMap { toolFields[$0] } ?? [:]
        let parentInput = KimiSession.toolInput(.object(parentFields))
        let name = parentInput?["subagent_type"]?.string
        let task: String? = entry.child.task == nil ? (parentInput?["prompt"]?.string ?? frame["description"]?.string) : nil
        entry.child.describe(name: name, task: task, model: frame["model"]?.string)

        if frame["status"]?.string == "ended", entry.child.status == .inProgress {
            let outcome: ItemStatus = switch frame["outcome"]?.string {
            case "completed", nil: .completed
            case "killed": .interrupted
            default: .failed
            }
            let result = frame["result_summary"]?.string ?? frame["error"]?.string
                ?? (entry.currentReply.isEmpty ? nil : entry.currentReply)
            entry.child.finish(outcome, result: result)
        } else if frame["status"]?.string == "running", entry.child.status != .inProgress {
            entry.child.reopen()
        }

        let changed = previousInfo != entry.child.info || previousStatus != entry.child.status || !entry.child.changes.isEmpty
        let change = flushSubagent(child: &entry.child, turn: entry.turn, emitted: &entry.emitted,
                                   activeTurn: activeTurn, changed: changed)
        entries[key] = entry
        return (change.map { [$0] } ?? [], subscriptions)
    }

    mutating func childFrame(agentID: String, frame: JSONValue, activeTurn: String?) -> [SubagentChange] {
        guard let key = byAgentID[agentID], var entry = entries[key],
              entry.child.status == .inProgress else { return [] }
        let previousInfo = entry.child.info
        switch frame["type"]?.string {
        case "item.started", "item.ended":
            guard let item = frame["item"] else { return [] }
            let ended = frame["type"]?.string == "item.ended"
            switch item["type"]?.string {
            case "tool_call":
                entry.currentReply = ""
                entry.child.activity(item["name"]?.string, toolID: item["item_id"]?.string)
            case "assistant_message":
                if ended {
                    if let text = Self.nonEmpty(item["text"]?.string) {
                        entry.child.message(text)
                        entry.currentReply = text
                    }
                    if let itemID = item["item_id"]?.string { openMessages.remove(itemID) }
                } else if let itemID = item["item_id"]?.string {
                    openMessages.insert(itemID)
                    return []
                } else {
                    return []
                }
            default: return []
            }
        case "item.delta":
            guard frame["field"]?.string == "text",
                  let itemID = frame["item_id"]?.string, openMessages.contains(itemID),
                  let delta = frame["delta"]?.string, !delta.isEmpty else { return [] }
            entry.child.append(delta)
            entry.currentReply = String((entry.currentReply + delta).suffix(16384))
        default: return []
        }
        let changed = previousInfo != entry.child.info || !entry.child.changes.isEmpty
        let change = flushSubagent(child: &entry.child, turn: entry.turn, emitted: &entry.emitted,
                                   activeTurn: activeTurn, changed: changed)
        entries[key] = entry
        return change.map { [$0] } ?? []
    }

    private mutating func upsertFromTool(key: String, input: JSONValue?, swarmIndex: Int64?,
                                         turn: String?, activeTurn: String?,
                                         changes: inout [SubagentChange]) {
        var entry = entries[key] ?? Entry(child: NativeChild(id: key, tool: "Agent", driver: "kimi"), turn: turn ?? activeTurn)
        if entry.turn == nil { entry.turn = turn ?? activeTurn }
        let previousInfo = entry.child.info
        var task = input?["prompt"]?.string ?? input?["description"]?.string
        if let index = swarmIndex, let items = input?["items"]?.array, index >= 0, index < Int64(items.count),
           let itemText = items[Int(index)].string {
            if let template = input?["prompt_template"]?.string {
                task = template.replacingOccurrences(of: "{{item}}", with: itemText)
            } else {
                task = itemText
            }
        }
        entry.child.describe(name: input?["subagent_type"]?.string, task: task, model: input?["model"]?.string)
        let changed = previousInfo != entry.child.info || !entry.child.changes.isEmpty
        if let change = flushSubagent(child: &entry.child, turn: entry.turn, emitted: &entry.emitted,
                                      activeTurn: activeTurn, changed: changed) {
            changes.append(change)
        }
        entries[key] = entry
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
