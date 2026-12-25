import Foundation
import VeilEngine
import VeilSystem

/// Kiro-specific ACP helpers (`_meta.kiro`, permission filtering, `fetch_cloud_config`, and `whoami`).
enum ACPKiroSupport {
    static func hasAPIKey(_ environment: [String: String]) -> Bool {
        environment["KIRO_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    static func isInternalCloudConfigCall(_ update: JSONValue) -> Bool {
        update["_meta"]?["kiro"]?["toolId"]?.string == "fetch_cloud_config"
    }

    static func mcpServerName(_ call: JSONValue) -> String? {
        let server = call["_meta"]?["kiro"]?["serverName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        return server?.isEmpty == false ? server : nil
    }

    static func mcpToolID(_ call: JSONValue) -> String? {
        let toolID = call["rawInput"]?["tool_id"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        return toolID?.isEmpty == false ? toolID : nil
    }

    /// Kiro's `allow_always` persists workspace-wide consent rules across threads.
    /// Offer it only when `allow_once` is absent, and never expose `reject_always`.
    static func filteredOptions(_ options: [JSONValue]) -> [DecisionOption] {
        let hasAllowOnce = options.contains {
            $0["kind"]?.string == "allow_once"
                && !($0["optionId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        return options.compactMap { option -> DecisionOption? in
            guard let id = option["optionId"]?.string, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let rawKind = option["kind"]?.string else {
                return nil
            }
            let kind: DecisionKind
            switch rawKind {
            case "allow_once":
                kind = .accept
            case "allow_always":
                guard !hasAllowOnce else { return nil }
                kind = .acceptForSession
            case "reject_once":
                kind = .decline
            case "reject_always":
                return nil
            default:
                kind = .decline
            }
            return DecisionOption(id: id, kind: kind, label: option["name"]?.string)
        }
    }

    /// Automatic approval may only use `allow_once`; never persist workspace consent silently.
    static func canAutoApprove(_ options: [JSONValue]) -> JSONValue? {
        options.first {
            $0["kind"]?.string == "allow_once"
                && !($0["optionId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }?["optionId"]
    }

    static func approvalRequest(native: String, params: JSONValue, call: JSONValue, workspace: String) -> AgentRequest? {
        let rawOptions = params["options"]?.array ?? []
        let filtered = filteredOptions(rawOptions)
        let kiro = params["_meta"]?["kiro"]
        let item = call["toolCallId"]?.string
        let base = ACPMapping.request(native: native, call: call, options: rawOptions, workspace: workspace)

        if kiro?["type"]?.string == "turn_approval" {
            var seen = Set<String>()
            var paths: [String] = []
            for entry in kiro?["files"]?.array ?? [] {
                let raw = entry.string ?? entry["path"]?.string
                guard let raw else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let rel = ACPMapping.relative(trimmed, workspace)
                if seen.insert(rel).inserted { paths.append(rel) }
            }
            return AgentRequest(
                nativeID: native,
                kind: .fileChangeApproval,
                nativeItemID: item,
                reason: call["title"]?.string,
                paths: paths,
                options: filtered
            )
        }

        if let subject = params["subject"], subject["type"]?.string == "command",
           let cmd = subject["command"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
            return AgentRequest(
                nativeID: native,
                kind: .commandApproval,
                nativeItemID: item,
                command: cmd,
                cwd: workspace,
                options: filtered
            )
        }

        if let consent = kiro?["consent"],
           let resource = consent["resource"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !resource.isEmpty {
            let cap = consent["capability"]?.string ?? kiro?["toolId"]?.string
            let callKind = call["kind"]?.string
            if callKind == nil || !["execute", "edit", "delete", "move", "read"].contains(callKind) {
                if cap == "fs_write" {
                    return AgentRequest(
                        nativeID: native,
                        kind: .fileChangeApproval,
                        nativeItemID: item,
                        paths: [ACPMapping.relative(resource, workspace)],
                        options: filtered
                    )
                }
                if cap == "fs_read" {
                    return AgentRequest(
                        nativeID: native,
                        kind: .permissionApproval,
                        nativeItemID: item,
                        reason: "Read \(resource)",
                        options: filtered
                    )
                }
            }
        }

        var updated = base
        updated.options = filtered
        return updated
    }

    static func firstJSONLine(in output: String) -> JSONValue? {
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let parsed = try? JSONValue.parse(Data(trimmed.utf8)) else { continue }
            return parsed
        }
        return nil
    }

    /// Returns `true` when authenticated, `false` when definitively signed out,
    /// or `nil` when `whoami` could not run/timed out transiently.
    static func whoamiSignedIn(executable: String, environment: [String: String]) async -> Bool? {
        if hasAPIKey(environment) { return true }
        guard let output = try? await CommandRunner.run(executable, ["whoami", "--format", "json"], environment: environment, timeout: .seconds(20)) else {
            return nil
        }
        let parsed = firstJSONLine(in: output.stdout)
        if output.exitCode == 0 {
            if let parsed, parsed["account"]?.isNull == true, parsed["accountType"]?.string != "ApiKey" {
                return false
            }
            return true
        }
        let combined = (output.stdout + "\n" + output.stderr).lowercased()
        if combined.contains("not logged in") || combined.contains("unauthenticated")
            || combined.contains("no active") || combined.contains("not signed in") {
            return false
        }
        return false
    }
}

/// Kiro sends mutations, often with a numbered checklist in the result.
/// Keep the assigned IDs across turns, including gaps left by removals.
struct KiroTasks: Sendable {
    private var tasks: [(id: String, step: PlanDetails.Step)] = []
    private var nextID = 1

    mutating func apply(_ input: JSONValue, call: JSONValue) -> PlanDetails? {
        let output = call["rawOutput"]?.string ?? ACPMapping.text(call["content"])
        if let output, let rows = Self.checklist(output) {
            tasks = rows
            nextID = (rows.compactMap { Int32($0.id).map(Int.init) }.max() ?? 0) + 1
        } else {
            switch input["command"]?.string {
            case "create", "add":
                let create = input["command"] == "create"
                guard let entries = input[create ? "tasks" : "new_tasks"]?.array,
                      let plan = PlanMapping.snapshot(.array(entries)), plan.steps.count == entries.count else { return nil }
                if create {
                    tasks = []
                    nextID = 1
                }
                for (entry, step) in zip(entries, plan.steps) {
                    let id = entry["task_id"]?.idString ?? entry["id"]?.idString ?? String(nextID)
                    tasks.append((id, step))
                    nextID = max(nextID, Int32(id).map(Int.init) ?? 0) + 1
                }
            case "complete":
                guard let ids = input["completed_task_ids"]?.array?.compactMap(\.idString), !tasks.isEmpty else { return nil }
                for index in tasks.indices where ids.contains(tasks[index].id) { tasks[index].step.status = .completed }
            case "remove":
                guard let ids = input["remove_task_ids"]?.array?.compactMap(\.idString), !tasks.isEmpty else { return nil }
                tasks.removeAll { ids.contains($0.id) }
            default: return nil
            }
        }
        return PlanDetails(steps: tasks.map(\.step))
    }

    private static func checklist(_ text: String) -> [(id: String, step: PlanDetails.Step)]? {
        guard let progress = text.firstMatch(of: /Progress:\s*\d+\/(\d+) tasks completed/),
              let count = Int(progress.1) else { return nil }
        let rows = text.split(whereSeparator: \.isNewline).compactMap { line -> (String, PlanDetails.Step)? in
            guard let match = line.wholeMatch(of: /\s*\[([xX ])\]\s*(?:\(NEXT\)\s*)?#(\d+)\.\s+(.+)/) else { return nil }
            let status: PlanStepStatus = match.1 != " " ? .completed : (line.contains("(NEXT)") ? .inProgress : .pending)
            return (String(match.2), .init(text: String(match.3), status: status))
        }
        return rows.count == count ? rows : nil
    }
}
