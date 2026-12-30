import Foundation
import VeilEngine

/// CodeBuddy Code 2.192.0 sends argument fragments, a typed call, then a
/// partial result. Keep this projection separate from the approval payload.
enum WorkBuddyTools {
    static func nativeName(_ call: JSONValue) -> String? {
        guard let name = call["_meta"]?["codebuddy.ai/toolName"]?.string,
              call["_meta"]?["is_mcp_tool_call"] != true, call["_meta"]?["codebuddy.ai/memberEvent"] == nil,
              call["rawInput"]?["ServerName"] == nil, call["rawInput"]?["ToolName"] == nil,
              ACPMapping.mcpToolTarget(call) == nil else { return nil }
        return name
    }

    static func presentation(_ call: JSONValue, previousContent: JSONValue?) -> JSONValue? {
        // The first item fixes the timeline kind. Wait for the typed call
        // instead of recording "other" and a stream of partial JSON arguments.
        if call["kind"] == "other", call["status"] == "in_progress",
           call["_meta"]?["codebuddy.ai/toolName"]?.string != nil,
           call["_meta"]?["codebuddy.ai/toolArgumentsComplete"] != true,
           call["input"] == [:] { return nil }

        guard let name = nativeName(call), var fields = call.object else { return call }
        let response = call["_meta"]?["codebuddy.ai/rawResponse"]
        if call["status"] == "completed" {
            if response?["interrupted"] == true { fields["status"] = "cancelled" }
            else if response?["is_error"] == true || response?["sandboxDenied"] == true { fields["status"] = "failed" }
        }
        switch name {
        case "AskUserQuestion" where call["kind"] == "other" && fields["status"] != "failed":
            // The question card already records the interaction. Tool output
            // echoes the answers, including any free-form text.
            return nil
        case "Bash" where call["kind"] == "execute":
            // The pending content is the command's description, never stdout.
            let raw = call["rawOutput"]
            if let text = raw?["text"]?.string {
                var output = raw?.object ?? [:]
                output["output"] = .string(terminalOutput(text, response: response))
                fields["rawOutput"] = .object(output)
                fields["content"] = nil
            } else if call["content"] == previousContent {
                fields["content"] = nil
            }
            if let code = response?["exitCode"]?.int {
                var output = fields["rawOutput"]?.object ?? [:]
                output["exitCode"] = .int(code)
                fields["rawOutput"] = .object(output)
            }
        case "Write", "Edit", "MultiEdit":
            // A success message replaces the proposed diff in content.
            if fields["status"] == "completed", call["kind"] == "edit",
               call["content"]?.array?.contains(where: { $0["type"] == "diff" }) != true,
               let diffs = previousContent?.array?.filter({ $0["type"] == "diff" }), !diffs.isEmpty,
               diffs.allSatisfy({ $0["path"] == call["rawInput"]?["file_path"] }) {
                fields["content"] = .array(diffs)
            }
        case "Read", "Glob", "Grep", "WebSearch", "WebFetch":
            // Human titles contain a variable path/query. The shared UI uses
            // the stable name plus structured arguments to link the target.
            fields["title"] = .string(name)
        default: break
        }
        return .object(fields)
    }

    static func commandDuration(_ call: JSONValue) -> Int64? {
        guard nativeName(call) == "Bash", let duration = call["_meta"]?["codebuddy.ai/rawResponse"]?["wallTimeMs"]?.int,
              duration >= 0 else { return nil }
        return duration
    }

    private static func terminalOutput(_ text: String, response: JSONValue?) -> String {
        // Split from the end so command output containing a label is retained.
        // Unknown envelopes, signals and unstructured errors stay readable.
        guard let code = response?["exitCode"]?.int, text.hasPrefix("Stdout: "),
              let footer = text.range(of: "\nExit Code: \(code)\nSignal: (none)\nWall Time: ", options: .backwards),
              let separator = text[..<footer.lowerBound].range(of: "\nStderr: ", options: .backwards),
              let start = text.index(text.startIndex, offsetBy: "Stdout: ".count, limitedBy: separator.lowerBound) else { return text }
        func stream(_ part: Substring, bytes: JSONValue?) -> String {
            if part == "(empty)", bytes?.int == 0 { return "" }
            return part.replacingOccurrences(of: "\r\n", with: "\n")
        }
        let stdout = stream(text[start..<separator.lowerBound], bytes: response?["stdout_bytes"])
        let stderr = stream(text[separator.upperBound..<footer.lowerBound], bytes: response?["stderr_bytes"])
        return stdout + (stdout.isEmpty || stdout.hasSuffix("\n") || stderr.isEmpty ? "" : "\n") + stderr
    }

    static func changes(_ call: JSONValue, workspace: String) -> [FileChangeRecord]? {
        guard call["kind"] == "edit", let name = nativeName(call) else { return nil }
        if name == "Write", let path = call["rawInput"]?["file_path"]?.string,
           call["rawOutput"]?["text"]?.string == "Successfully overwrote file: \(path)" {
            // Write proposes oldText: null for overwrites too. The old file
            // contents are unknown, so don't report a full file of additions.
            return [FileChangeRecord(path: ACPMapping.relative(path, workspace), kind: .modify)]
        }
        guard name == "Edit", call["rawInput"]?["replace_all"] == true else { return nil }
        return ACPMapping.changes(call, workspace: workspace).map { change in
            var fragment = change
            fragment.additions = nil
            fragment.deletions = nil
            return fragment
        }
    }

    /// A Write proposal has no old contents, and replace_all gives just one
    /// fragment. Use the final patch only for a single successful edit of this
    /// path in this request. Never attach a combined patch to one of many edits.
    static func diffUpdates(_ params: JSONValue, calls: [String: [String: JSONValue]], workspace: String) -> [AgentItem] {
        guard let request = params["requestId"]?.string, !request.isEmpty,
              let diff = params["diff"], let changes = diff["changes"]?.array,
              let patch = diff["patch"], patch["format"] == "git_patch",
              let text = patch["text"]?.string, text.hasPrefix("diff --git "), !text.utf8.contains(0) else { return [] }
        var edits: [String: [JSONValue]] = [:]
        for fields in calls.values {
            let call = JSONValue.object(fields)
            guard call["kind"] == "edit", call["status"] == "completed",
                  call["_meta"]?["codebuddy.ai/requestId"]?.string == request,
                  let path = call["rawInput"]?["file_path"]?.string else { continue }
            edits[path, default: []].append(call)
        }
        var targets: [String: (id: String, path: String)] = [:]
        for change in changes {
            guard change["operation"] == "modify", change["fileType"] == "text",
                  let path = change["path"]?.string, !path.isEmpty, !path.contains(where: \.isNewline),
                  let matches = edits[path], matches.count == 1, let call = matches.first,
                  let id = call["toolCallId"]?.string, let name = nativeName(call),
                  name == "Write" || (name == "Edit" && call["rawInput"]?["replace_all"] == true),
                  call["_meta"]?["codebuddy.ai/rawResponse"]?["is_error"] != true,
                  call["_meta"]?["codebuddy.ai/rawResponse"]?["interrupted"] != true,
                  call["_meta"]?["codebuddy.ai/rawResponse"]?["sandboxDenied"] != true else { continue }
            targets[path] = (id, path)
            targets[quotedPatchPath(path)] = (id, path)
        }
        guard !targets.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let sections = normalized.dropFirst("diff --git ".count).components(separatedBy: "\ndiff --git ")
        return sections.compactMap { section in
            let lines = section.split(separator: "\n", omittingEmptySubsequences: false)
            guard lines.count > 4, lines[1].hasPrefix("--- "), lines[3].hasPrefix("@@ -") else { return nil }
            let name = String(lines[1].dropFirst(4))
            guard let target = targets[name], lines[0] == "\(name) \(name)", lines[2] == "+++ \(name)" else { return nil }
            let hunks = lines.dropFirst(3)
            let additions = hunks.count { $0.first == "+" }, deletions = hunks.count { $0.first == "-" }
            guard additions + deletions > 0 else { return nil }
            let change = FileChangeRecord(path: ACPMapping.relative(target.path, workspace), kind: .modify,
                                          additions: additions, deletions: deletions)
                .previewing(hunks.joined(separator: "\n"))
            return AgentItem(nativeID: target.id, kind: .fileChange, status: .completed, fileChanges: [change])
        }
    }

    // The CLI quotes spaces and octal-escapes non-ASCII UTF-8 bytes. Match
    // against the known path, never infer a file from an ambiguous header.
    private static func quotedPatchPath(_ path: String) -> String {
        var name = "\""
        for byte in path.utf8 {
            switch byte {
            case 9: name += "\\t"
            case 34, 92: name += "\\" + String(UnicodeScalar(byte))
            case 32...126: name.unicodeScalars.append(UnicodeScalar(byte))
            default: name += String(format: "\\%03o", Int(byte))
            }
        }
        return name + "\""
    }

    static func readSource(_ output: String) -> String {
        guard let footer = output.range(of: "\n<system-reminder data-role=\"tool-hint\">", options: .backwards),
              output.hasSuffix("</system-reminder>") else { return output }
        var next: Int?
        var source: [Substring] = []
        for line in output[..<footer.lowerBound].split(separator: "\n", omittingEmptySubsequences: false) {
            guard let prefix = line.prefixMatch(of: /\x20*([0-9]+)→/),
                  let n = Int(prefix.1), n > 0, n < Int.max, next == nil || next == n else { return output }
            source.append(line[prefix.range.upperBound...])
            next = n + 1
        }
        if output[footer.upperBound...].hasPrefix("[Truncated:") { source.append("…") }
        return source.joined(separator: "\n")
    }

    static func usage(_ update: JSONValue) -> (messageID: String?, usage: Usage)? {
        // The CLI emits a second, OpenAI-shaped copy. Count only the
        // camelCase report, whose nested token details still use snake_case.
        guard let meta = update["_meta"], let raw = meta["usage"], raw["inputTokens"]?.tokenCount != nil,
              var usage = ACPMapping.usage(raw) else { return nil }
        usage.cachedInputTokens = raw["inputTokensDetails"]?["cached_tokens"]?.tokenCount ?? usage.cachedInputTokens
        usage.reasoningTokens = raw["outputTokensDetails"]?["reasoning_tokens"]?.tokenCount ?? usage.reasoningTokens
        return (meta["codebuddy.ai/messageId"]?.idString, usage)
    }
}

/// WorkBuddy sends a full checklist after each successful task operation.
/// Once all tasks finish, "todos" is empty but "task" still identifies the
/// changed step. Only a complete TaskList can clear the list unconditionally.
struct WorkBuddyTasks: Sendable {
    private var entries: [(id: String, step: PlanDetails.Step)] = []

    static func writer(_ call: JSONValue) -> String? {
        guard let name = WorkBuddyTools.nativeName(call), ["TaskCreate", "TaskUpdate", "TaskList"].contains(name),
              call["kind"] == "other", !ACPMapping.hasExplicitShellCommandInput(call) else { return nil }
        return name
    }

    mutating func apply(_ name: String, call: JSONValue) -> PlanDetails? {
        guard let response = call["_meta"]?["codebuddy.ai/rawResponse"], response["is_error"] != true else { return nil }
        func entry(_ value: JSONValue) -> (id: String, step: PlanDetails.Step)? {
            guard let id = value["id"]?.idString, !id.isEmpty, let text = PlanMapping.title(value) else { return nil }
            return (id, .init(text: text, status: PlanMapping.status(value["status"])))
        }
        if let list = response["tasks"]?.array ?? response["todos"]?.array, !list.isEmpty || name == "TaskList" {
            let parsed = list.compactMap(entry)
            guard parsed.count == list.count, Set(parsed.map(\.id)).count == parsed.count else { return nil }
            entries = parsed
        } else if let task = response["task"].flatMap(entry) {
            if let index = entries.firstIndex(where: { $0.id == task.id }) { entries[index] = task }
            else { entries.append(task) }
        } else if response["deleted"] == true, let id = response["taskId"]?.idString {
            entries.removeAll { $0.id == id }
        } else { return nil }
        return PlanDetails(steps: entries.map(\.step))
    }
}
