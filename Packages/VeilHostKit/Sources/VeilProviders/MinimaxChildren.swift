import Foundation
import VeilEngine

/// MiniMax Code `task` family tools plus `mcode/session/delegation_update`.
/// Snapshots and tool receipts race on the wire: snapshots may report an idle
/// `completed` status before the launch receipt binds `sub_session_id`, and
/// repeat every snapshot many times. Buffer unmatched members, pair them with
/// unbound `task` calls by title first, and let receipts carry results.
struct MinimaxChildren: Sendable {
    private struct Entry: Sendable {
        var child: NativeChild
        var turn: String?
        var emitted = false
        var seq: Int
        var sids: Set<String> = []
        var launchToolSeen = false
        var launchToolFinished = false
        var foregroundResultReceived = false
    }

    private var entries: [String: Entry] = [:]
    private var aliases: [String: String] = [:]
    private var callNames: [String: String] = [:]
    private var unboundMembers: [String: (member: JSONValue, sightings: Int)] = [:]
    private var nextSeq = 0

    func owns(callID: String) -> Bool { callNames[callID] != nil || aliases["c:\(callID)"] != nil }

    static func toolName(_ call: JSONValue) -> String? {
        guard call["_meta"]?["is_mcp_tool_call"]?.bool != true else { return nil }
        let raw = call["name"]?.string ?? call["title"]?.string ?? ""
        return raw.isEmpty ? nil : raw.lowercased()
    }

    mutating func toolCall(call: JSONValue, turn: String, activeTurn: String?) -> (handled: Bool, changes: [SubagentChange]) {
        guard let callID = call["toolCallId"]?.string, !callID.isEmpty else { return (false, []) }
        pruneIfNeeded()
        let explicitName = Self.toolName(call)
        guard let name = explicitName ?? callNames[callID] else { return (false, []) }
        if name == "task" {
            // Updates for an already-owned launch call may omit name/title (and rawInput).
            if explicitName == nil {
                guard aliases["c:\(callID)"] != nil else { return (false, []) }
                return (true, launchTask(call: call, callID: callID, turn: turn, activeTurn: activeTurn))
            }
            guard ACPSubagentFormat.minimax.isLaunch(call) else { return (false, []) }
            callNames[callID] = "task"
            return (true, launchTask(call: call, callID: callID, turn: turn, activeTurn: activeTurn))
        }
        guard ["task_append", "task_output", "task_stop"].contains(name) else { return (false, []) }
        let taskID = call["rawInput"]?["task_id"]?.string ?? call["rawInput"]?["taskId"]?.string
        // The initial frame may precede rawInput. Do not start an ordinary
        // tool card whose completion will be consumed by the child tracker.
        if taskID == nil, !owns(callID: callID), call["status"] == nil || call["status"] == "in_progress" || call["status"] == "pending" {
            return (true, [])
        }
        let key = (taskID.flatMap { aliases["t:\($0)"] }) ?? aliases["c:\(callID)"]
        guard let key, entries[key] != nil else { return (false, []) }
        callNames[callID] = name
        return (true, auxiliary(name: name, call: call, key: key, turn: turn, activeTurn: activeTurn))
    }

    private mutating func pruneIfNeeded() {
        guard entries.count > 256 else { return }
        for (key, entry) in entries.sorted(by: { $0.value.seq < $1.value.seq }) where entries.count > 128 {
            guard entry.emitted, entry.child.status != .inProgress else { continue }
            entries.removeValue(forKey: key)
        }
        let live = Set(entries.keys)
        aliases = aliases.filter { live.contains($0.value) }
        callNames = callNames.filter { aliases["c:\($0.key)"] != nil }
    }

    private mutating func launchTask(call: JSONValue, callID: String, turn: String,
                                    activeTurn: String?) -> [SubagentChange] {
        let callAlias = "c:\(callID)"
        let key: String
        if let existing = aliases[callAlias] {
            key = existing
        } else {
            key = callAlias
            nextSeq += 1
            entries[key] = Entry(child: NativeChild(id: key, tool: "subagent", driver: "minimax"), turn: turn, seq: nextSeq)
        }
        aliases[callAlias] = key
        guard var entry = entries[key] else { return [] }

        let input = call["rawInput"]
        let text = Self.textOutput(call)
        let sid = Self.field(call, ["sub_session_id", "subSessionId", "session_id", "sessionId", "agentId"])?.string
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.xmlAttribute("session_id", in: text)
        let taskID = Self.field(call, ["task_id", "taskId"])?.string ?? Self.xmlAttribute("task_id", in: text)
        if let sid {
            aliases["s:\(sid)"] = key
            entry.sids.insert(sid)
        }
        if let taskID { aliases["t:\(taskID)"] = key }

        let previousInfo = entry.child.info
        let previousStatus = entry.child.status
        entry.launchToolSeen = true
        entry.child.describe(name: input?["agent_name"]?.string ?? Self.field(call, ["agent_display_name", "agent_name"])?.string,
                             task: input?["description"]?.string ?? input?["prompt"]?.string,
                             model: input?["model"]?.string)

        // Apply a buffered snapshot first so the newer tool frame wins conflicts.
        if let sid, let buffered = unboundMembers.removeValue(forKey: sid)?.member {
            applyMember(buffered, to: &entry)
        }

        let status = call["status"]?.string
        let details = call["rawOutput"]?["details"] ?? call["rawOutput"]
        let detailStatus = details?["status"]?.string?.lowercased()
        let finalText = Self.field(call, ["final_text", "finalText"])?.string
            ?? Self.tag("task_result", in: text)
        let terminalDetail = ["failed", "error", "succeeded", "completed"].contains(detailStatus)
        let isBackgroundAck = !terminalDetail && finalText == nil && (
            text?.contains("<task_background") == true || detailStatus == "async_launched"
            || (status == "completed" && input?["run_in_background"]?.bool == true))
        let errorText = Self.errorString(call) ?? Self.tag("task_error", in: text)

        if status == "failed" || (!isBackgroundAck && (detailStatus == "failed" || detailStatus == "error" || Self.tag("task_error", in: text) != nil)) {
            entry.launchToolFinished = true
            entry.foregroundResultReceived = true
            if entry.child.status != .failed || entry.child.result == nil {
                entry.child.finish(.failed, result: errorText ?? text)
            }
        } else if status == "cancelled" {
            entry.launchToolFinished = true
            entry.foregroundResultReceived = true
            if entry.child.status != .interrupted { entry.child.finish(.interrupted, result: nil) }
        } else if isBackgroundAck {
            // Launch receipt only: the background task itself keeps running.
            entry.launchToolFinished = true
            if entry.child.status != .inProgress { entry.child.reopen() }
        } else if status == "completed" || detailStatus == "succeeded" || detailStatus == "completed" {
            entry.launchToolFinished = true
            entry.foregroundResultReceived = true
            let result = finalText ?? text
            if entry.child.status != .completed || (entry.child.result == nil && result?.isEmpty == false) {
                entry.child.finish(.completed, result: result)
            }
        }

        let changed = previousInfo != entry.child.info || previousStatus != entry.child.status
            || !entry.child.changes.isEmpty
        if !entry.emitted && entry.child.task == nil && entry.sids.isEmpty { entries[key] = entry; return [] }
        let changes = flushSubagent(child: &entry.child, turn: entry.turn, emitted: &entry.emitted,
                                    activeTurn: activeTurn, changed: changed).map { [$0] } ?? []
        entries[key] = entry
        return changes
    }

    private mutating func auxiliary(name: String, call: JSONValue, key: String, turn: String,
                                   activeTurn: String?) -> [SubagentChange] {
        guard var entry = entries[key] else { return [] }
        if let callID = call["toolCallId"]?.string { aliases["c:\(callID)"] = key }
        let input = call["rawInput"]
        let text = Self.textOutput(call)
        if name == "task_append" {
            // An append is a new round only after the runtime admits it.
            // A pending or refused request must not reopen a finished child.
            let raw = call["rawOutput"]
            let accepted = (raw?["details"] ?? raw)?["accepted"]?.bool
            guard call["status"] == "completed", accepted != false,
                  text?.contains("<task_append_error") != true else { return [] }
        }
        let sid = Self.field(call, ["sub_session_id", "session_id"])?.string ?? Self.xmlAttribute("session_id", in: text)
        let taskID = Self.field(call, ["task_id"])?.string
        if let sid { aliases["s:\(sid)"] = key; entry.sids.insert(sid) }
        if let taskID { aliases["t:\(taskID)"] = key }

        let previousInfo = entry.child.info
        let previousStatus = entry.child.status

        switch name {
        case "task_append":
            if activeTurn != nil { entry.turn = turn }
            entry.foregroundResultReceived = false
            entry.launchToolFinished = true
            if entry.child.status != .inProgress { entry.child.reopen() }
            if let briefing = input?["content"]?.string ?? input?["prompt"]?.string {
                entry.child.activity(briefing)
            }
        case "task_stop":
            entry.foregroundResultReceived = true
            if entry.child.status != .interrupted { entry.child.finish(.interrupted, result: nil) }
        default:
            // Read the task status from the tool output, never from the ACP tool-call
            // status (call["status"] becomes "completed" even for a still-running task).
            let raw = call["rawOutput"]
            let details = raw?["details"] ?? raw
            let detailStatus = details?["status"]?.string?.lowercased()
            let finalText = Self.field(call, ["final_text", "finalText"])?.string
            if detailStatus == "failed" || detailStatus == "canceled" || detailStatus == "cancelled" || detailStatus == "lost" {
                if entry.child.status != .failed { entry.child.finish(.failed, result: text ?? finalText) }
            } else if detailStatus == "succeeded" || detailStatus == "completed" {
                entry.foregroundResultReceived = true
                if entry.child.status != .completed || entry.child.result == nil {
                    entry.child.finish(.completed, result: finalText)
                }
            } else if let finalText, !finalText.isEmpty {
                entry.child.message(finalText)
            }
        }

        let changed = previousInfo != entry.child.info || previousStatus != entry.child.status
            || !entry.child.changes.isEmpty
        let changes = flushSubagent(child: &entry.child, turn: entry.turn, emitted: &entry.emitted,
                                    activeTurn: activeTurn, changed: changed).map { [$0] } ?? []
        entries[key] = entry
        return changes
    }

    mutating func receiveDelegationUpdate(_ params: JSONValue, activeTurn: String?) -> [SubagentChange] {
        pruneIfNeeded()
        guard let members = params["snapshot"]?["members"]?.array else { return [] }
        var out: [SubagentChange] = []
        var present = Set<String>()

        for member in members {
            guard let sid = member["sessionId"]?.string, !sid.isEmpty else { continue }
            present.insert(sid)
            let sidAlias = "s:\(sid)"
            if let key = aliases[sidAlias], var entry = entries[key] {
                let changes = applyAndFlush(&entry, member: member, activeTurn: activeTurn)
                entries[key] = entry
                out += changes
                continue
            }

            if let key = matchUnboundTaskEntry(to: member, activeTurn: activeTurn) {
                aliases[sidAlias] = key
                unboundMembers.removeValue(forKey: sid)
                guard var entry = entries[key] else { continue }
                entry.sids.insert(sid)
                let changes = applyAndFlush(&entry, member: member, activeTurn: activeTurn)
                entries[key] = entry
                out += changes
                continue
            }

            let sightings = (unboundMembers[sid]?.sightings ?? 0) + 1
            if sightings >= 2 {
                // No `task` tool call owns this member (e.g. dispatched outside ACP stream).
                let key = "delegation:\(sid)"
                aliases[sidAlias] = key
                unboundMembers.removeValue(forKey: sid)
                nextSeq += 1
                var entry = entries[key] ?? Entry(child: NativeChild(id: key, tool: "subagent", driver: "minimax"),
                                                 turn: activeTurn, seq: nextSeq)
                entry.sids.insert(sid)
                let changes = applyAndFlush(&entry, member: member, activeTurn: activeTurn)
                entries[key] = entry
                out += changes
            } else {
                if unboundMembers.count >= 64, unboundMembers[sid] == nil,
                   let oldest = unboundMembers.min(by: { $0.value.sightings < $1.value.sightings })?.key {
                    unboundMembers.removeValue(forKey: oldest)
                }
                unboundMembers[sid] = (member, sightings)
            }
        }
        unboundMembers = unboundMembers.filter { present.contains($0.key) }
        return out
    }

    private func matchUnboundTaskEntry(to member: JSONValue, activeTurn: String?) -> String? {
        let candidates = entries.values.filter {
            $0.launchToolSeen && $0.sids.isEmpty && !$0.launchToolFinished
                && (activeTurn == nil || $0.turn == activeTurn)
        }.sorted { $0.seq < $1.seq }
        guard !candidates.isEmpty else { return nil }
        let task = member["task"]?.string
        let agent = member["agentName"]?.string
        let exact = candidates.filter { entry in
            let taskMatch = task != nil && entry.child.task == task
            let agentMatch = agent == nil || entry.child.info.name == nil || entry.child.info.name == agent
            return taskMatch && agentMatch
        }
        if exact.count == 1 { return exact[0].child.id }
        if candidates.count == 1, let only = candidates.first, only.child.task == nil { return only.child.id }
        return nil
    }

    private func applyAndFlush(_ entry: inout Entry, member: JSONValue, activeTurn: String?) -> [SubagentChange] {
        let previousInfo = entry.child.info
        let previousStatus = entry.child.status
        if let activeTurn, !entry.emitted { entry.turn = activeTurn }
        applyMember(member, to: &entry)
        let changed = previousInfo != entry.child.info || previousStatus != entry.child.status
            || !entry.child.changes.isEmpty
        return flushSubagent(child: &entry.child, turn: entry.turn, emitted: &entry.emitted,
                             activeTurn: activeTurn, changed: changed).map { [$0] } ?? []
    }

    private func applyMember(_ member: JSONValue, to entry: inout Entry) {
        entry.child.describe(name: member["agentName"]?.string, task: member["task"]?.string)
        switch member["status"]?.string {
        case "queued", "running":
            guard !entry.foregroundResultReceived else { return }
            if entry.child.status != .inProgress { entry.child.reopen() }
        case "waiting":
            guard !entry.foregroundResultReceived else { return }
            if entry.child.status != .inProgress { entry.child.reopen() }
            let label = member["waitingReason"]?.string == "permission"
                ? "Waiting for permission" : "Waiting for answer"
            entry.child.activity(label)
        case "completed":
            if entry.launchToolSeen && !entry.launchToolFinished { return }
            if entry.child.status != .completed {
                entry.child.finish(.completed, result: member["result"]?.string)
            }
        case "failed":
            if !entry.foregroundResultReceived || entry.child.status != .failed {
                if entry.child.status != .failed {
                    entry.child.finish(.failed, result: member["errorMessage"]?.string)
                }
            }
        case "stopped":
            if entry.child.status != .interrupted {
                entry.child.finish(.interrupted, result: nil)
            }
        default:
            break
        }
    }

    private static func field(_ call: JSONValue, _ keys: [String]) -> JSONValue? {
        let raw = call["rawOutput"]
        let details = raw?["details"]
        let input = call["rawInput"]
        for key in keys {
            for source in [details, raw, input, call] {
                if let value = source?[key], !value.isNull { return value }
            }
        }
        return nil
    }

    private static func errorString(_ call: JSONValue) -> String? {
        field(call, ["error_message", "errorMessage"])?.string
            ?? field(call, ["error"])?.string
            ?? field(call, ["error"])?["message"]?.string
            ?? field(call, ["message"])?.string
    }

    private static func textOutput(_ call: JSONValue) -> String? {
        let raw = call["rawOutput"]
        if let text = raw?["text"]?.string, !text.isEmpty { return text }
        if let blocks = raw?["content"]?.array {
            let joined = blocks.compactMap { $0["text"]?.string }.joined(separator: "\n")
            if !joined.isEmpty { return joined }
        }
        return ACPMapping.text(call["content"])
    }

    private static func xmlAttribute(_ name: String, in text: String?) -> String? {
        guard let text, let regex = try? NSRegularExpression(pattern: "\(name)=\"([^\"]+)\""),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let value = String(text[range])
        return value.isEmpty ? nil : value
    }

    private static func tag(_ name: String, in text: String?) -> String? {
        guard let text, let start = text.range(of: "<\(name)"),
              let openEnd = text[start.lowerBound...].firstIndex(of: ">"),
              let close = text.range(of: "</\(name)>", range: text.index(after: openEnd)..<text.endIndex) else { return nil }
        let inner = text[text.index(after: openEnd)..<close.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.isEmpty ? nil : inner
    }
}
