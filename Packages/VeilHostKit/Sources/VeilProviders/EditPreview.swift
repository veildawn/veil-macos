import Foundation
import VeilEngine
import VeilProtocol

extension FileChangeRecord {
    func previewing(input: JSONValue?, write: Bool = false) -> Self {
        guard let input else { return self }
        if write, let content = input["content"]?.string { return previewing(old: "", new: content) }
        let edits = input["edits"]?.array ?? [input]
        var sections: [String] = []
        var partial = false
        var countsKnown = input["replace_all"]?.bool != true && input["replaceAll"]?.bool != true
        var additions = 0, deletions = 0
        for edit in edits {
            guard let old = edit["old_string"]?.string ?? edit["oldString"]?.string ?? edit["oldText"]?.string,
                  let new = edit["new_string"]?.string ?? edit["newString"]?.string ?? edit["newText"]?.string else {
                partial = true
                continue
            }
            let piece = previewing(old: old, new: new)
            if let text = piece.preview {
                sections.append(text)
                for line in text.split(separator: "\n") {
                    if line.first == "+" { additions += 1 }
                    if line.first == "-" { deletions += 1 }
                }
            } else if !old.utf8.elementsEqual(new.utf8) { partial = true }
            if edit["replace_all"]?.bool == true || edit["replaceAll"]?.bool == true ||
                old.hasSuffix("\n") != new.hasSuffix("\n") { countsKnown = false }
            if piece.previewTruncated == true { partial = true }
        }
        var change = previewing(sections.joined(separator: "\n@@\n"))
        if partial, change.preview != nil { change.previewTruncated = true }
        // Fragment counts describe just this edit. A replace-all may affect
        // an unknown number of occurrences. Never override native counts.
        if countsKnown, !partial, change.preview != nil, change.additions == nil, change.deletions == nil {
            change.additions = additions
            change.deletions = deletions
        }
        return change
    }

    /// A provider may send a fragment, not the entire file. Use fragment-relative
    /// offsets and omit unchanged regions. Bound the cost of CollectionDifference.
    func previewing(old: String, new: String) -> Self {
        guard !old.utf8.elementsEqual(new.utf8) else { return self }
        guard old.utf8.count + new.utf8.count <= 1024 * 1024 else { return self }
        func lines(_ value: String) -> [String] {
            if value.isEmpty { return [] }
            var parts = value.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            if parts.last == "" { parts.removeLast() }
            return parts
        }
        let before = lines(old), after = lines(new)
        var start = 0, end = 0
        let shorter = min(before.count, after.count)
        while start < shorter, before[start].utf8.elementsEqual(after[start].utf8) { start += 1 }
        while end < shorter - start, before[before.count - 1 - end].utf8.elementsEqual(after[after.count - 1 - end].utf8) { end += 1 }
        let a = before.dropFirst(start).dropLast(end), b = after.dropFirst(start).dropLast(end)
        var output = [String]()
        if !a.isEmpty && !b.isEmpty && a.count + b.count <= 1500 {
            let edits = Array(b).difference(from: Array(a)) { $0.utf8.elementsEqual($1.utf8) }
            let removed = Set(edits.removals.compactMap { if case let .remove(i, _, _) = $0 { i } else { nil } })
            let added = Set(edits.insertions.compactMap { if case let .insert(i, _, _) = $0 { i } else { nil } })
            var i = 0, j = 0
            while i < a.count || j < b.count {
                if removed.contains(i) { output.append("-" + a[start + i]); i += 1 }
                else if added.contains(j) { output.append("+" + b[start + j]); j += 1 }
                else {
                    if output.last != "@@" { output.append("@@") }
                    i += 1; j += 1
                }
            }
        } else {
            output = a.map { "-" + $0 } + b.map { "+" + $0 }
        }
        if old.hasSuffix("\n") != new.hasSuffix("\n"), !before.isEmpty, !after.isEmpty {
            output.append(new.hasSuffix("\n") ? "+\\ Newline at end of file" : "-\\ Newline at end of file")
        }
        return previewing(output.joined(separator: "\n"))
    }
}
