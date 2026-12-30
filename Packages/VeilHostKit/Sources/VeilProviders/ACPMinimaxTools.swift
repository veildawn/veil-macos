import Foundation
import VeilEngine

/// mcode 0.9.3 puts native results under rawOutput. Project them onto ACP's
/// display fields after merging updates, leaving the permission payload intact.
enum MinimaxTools {
    static func presentation(_ call: JSONValue, previousContent: JSONValue?) -> JSONValue? {
        guard let result = call["rawOutput"], var fields = call.object else { return call }
        let details = result["details"]
        if ACPMapping.mcpToolTarget(call) != nil {
            // mcode also embeds a duplicate copy of the result in details.mcp.
            if details?["mcp"] != nil, ACPMapping.text(result["content"]) != nil {
                fields["content"] = result["content"]
            }
            return .object(fields)
        }
        let name = call["name"]?.string ?? call["title"]?.string
        switch name {
        case "bash" where call["kind"] == "execute":
            guard var raw = result.object else { return call }
            let process = details?["processOutput"]
            if let code = details?["execution"]?["exitCode"]?.int ?? process?["exitCode"]?.int {
                raw["exitCode"] = .int(code)
            }
            if process?["interrupted"] == true { fields["status"] = "cancelled" }
            let out = process?["stdout"]?.string ?? ""
            let err = process?["stderr"]?.string ?? ""
            // A truncated stream may be empty while the other stream still
            // has bytes. The combined head/tail is the only complete preview.
            if details?["truncation"]?["truncated"] == true,
               let preview = details?["truncation"]?["content"]?.string, !preview.isEmpty {
                raw["output"] = .string(preview)
                fields["content"] = nil
            } else if !out.isEmpty || !err.isEmpty {
                let separator = out.isEmpty || err.isEmpty || out.last?.isNewline == true ? "" : "\n"
                raw["output"] = .string(out + separator + err)
                fields["content"] = nil
            } else if process?["stdout"] == "", process?["stderr"] == "", details?["output"]?["rawBytes"] == 0 {
                // The CLI's "(no output)" placeholder isn't terminal output.
                fields["content"] = nil
            } else if let content = result["content"]?.array {
                fields["content"] = .array(content)
            }
            fields["rawOutput"] = .object(raw)
        case "ask_user" where details?["waiting_for_user"] == true:
            // The question has its own request lifecycle. This interim
            // instruction would still say "waiting" after an answer or cancel.
            fields["content"] = nil
            fields["rawOutput"] = nil
        case "read", "grep", "glob", "todowrite":
            if let text = ACPMapping.text(result["content"]) {
                let source = name == "read" && call["status"] == "completed"
                    ? readSource(text, details: details) : text
                fields["content"] = [["type": "text", "text": .string(source)]]
            }
        default: break
        }
        return .object(fields)
    }

    /// Only strip a complete run of CLI line numbers starting at the reported offset.
    private static func readSource(_ text: String, details: JSONValue?) -> String {
        guard let file = details?["textFile"], var next = file["startLine"]?.int, next > 0 else { return text }
        if file["numLines"] == 0, text.hasPrefix("<system-reminder>") { return "" }
        var lines = [Substring]()
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.isEmpty {
                if line.startIndex == text.endIndex { lines.append(line); break }
                // Both read pagination and the desktop byte limit append a
                // bracketed notice after the last numbered line.
                let suffix = text[line.startIndex...].drop(while: \.isNewline)
                let pageEnd = file["numLines"]?.int == Int64(lines.count)
                let byteLimit = details?["desktop_output_truncation"]?["next_offset"]?.int == next
                guard !lines.isEmpty, pageEnd || byteLimit, suffix.first == "[", suffix.last == "]",
                      !suffix.contains(where: \.isNewline) else { return text }
                lines.append("…")
                break
            }
            guard let prefix = line.prefixMatch(of: /\x20*([0-9]+)→/),
                  Int64(prefix.1) == next, next < Int64.max else { return text }
            lines.append(line[prefix.range.upperBound...])
            next += 1
        }
        return lines.joined(separator: "\n")
    }

    static func changes(_ call: JSONValue, workspace: String) -> [FileChangeRecord]? {
        guard call["kind"] == "edit", call["status"] == "completed",
              let name = call["name"]?.string ?? call["title"]?.string, name == "write" || name == "edit",
              let input = call["rawInput"], let path = input["file_path"]?.string ?? input["path"]?.string,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let details = call["rawOutput"]?["details"]
        let relative = ACPMapping.relative(path, workspace)
        if name == "write", details?["created"] == true, let content = input["content"]?.string {
            let count = ACPMapping.lineCounts(old: "", new: content).0
            return [FileChangeRecord(path: relative, kind: .add, additions: count, deletions: 0)
                .previewing(old: "", new: content)]
        }
        // The ACP diff contains display line numbers. The native unified patch
        // preserves the exact source, including repeated edits and context.
        if let patch = details?["patch"]?.string,
           let header = patch.range(of: "\n@@ -") {
            let body = patch[patch.index(after: header.lowerBound)...]
            var added = 0, removed = 0
            for line in body.split(whereSeparator: \.isNewline) {
                if line.first == "+" { added += 1 }
                if line.first == "-" { removed += 1 }
            }
            return [FileChangeRecord(path: relative, kind: .modify, additions: added, deletions: removed)
                .previewing(String(body))]
        }
        if name == "edit", input["old_string"]?.string != nil, input["new_string"]?.string != nil {
            return [FileChangeRecord(path: relative, kind: .modify).previewing(input: input)]
        }
        return nil
    }
}
