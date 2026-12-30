import Foundation

/// Results can arrive out of order. All overlapping attempts must pass.
/// After a failure or an unknown exit, require a newly started process.
struct RequiredCheckAttempts: Codable, Equatable, Sendable {
    private var pending: Set<ItemID> = []
    private var minimumOrdinal: UInt64 = 0

    /// When one process exits successfully, point the inspector at a process
    /// that is still running, not at the one which just exited.
    var pendingItem: ItemID? { pending.min() }

    /// Nil means this process was superseded and its update must be ignored.
    mutating func observe(_ item: ItemRecord, passed: Bool, nextOrdinal: UInt64) -> Bool? {
        guard item.ordinal >= minimumOrdinal || pending.contains(item.id) else { return nil }
        minimumOrdinal = max(minimumOrdinal, item.ordinal)
        if item.status == .inProgress {
            pending.insert(item.id)
            return false
        }
        pending.remove(item.id)
        guard passed else {
            minimumOrdinal = nextOrdinal
            pending.removeAll()
            return false
        }
        return pending.isEmpty
    }
}

enum OrchestrationCheck {
    /// Codex reports the full process invocation, including the login shell.
    /// Compare against a single literal argument. Parsing shell segments would
    /// lose operators, redirects and quoting which matter for exact acceptance.
    static func matches(_ line: String, required: String) -> Bool {
        guard !required.isEmpty else { return false }
        if line.utf8.elementsEqual(required.utf8) { return true }
        guard line.hasPrefix("/bin/"), let prefix = shells.first(where: { line.hasPrefix($0) }) else { return false }
        let argument = line.dropFirst(prefix.count)
        if argument.first == "'" {
            let quoted = "'" + required.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return argument.utf8.elementsEqual(quoted.utf8)
        }
        if argument.first == "\"" {
            // Allow inert double quotes, e.g. a test filter containing single
            // quotes. Never accept substitutions or escaping in this form.
            return !required.contains(where: { "\"\\$`!".contains($0) }) && argument.utf8.elementsEqual("\"\(required)\"".utf8)
        }
        return argument == required && required.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "-./_".contains($0))
        }
    }

    private static let shells = ["/bin/zsh", "/bin/bash", "/bin/sh"].flatMap { [$0 + " -lc ", $0 + " -c "] }

    /// Advisory failure tracking only. Infer checks from the executable or
    /// build tool's action, never from a search pattern, filename or log text.
    static func looksLikeCheck(_ line: String, depth: Int = 0) -> Bool {
        guard depth <= 2, line.utf8.count <= 16_384, let segments = ShellLexer.segments(line) else { return false }
        return segments.contains { segment in
            var words = segment.words[...]
            while let first = words.first, (first.contains("=") && !first.hasPrefix("-")) || first == "env" || first == "/usr/bin/env" {
                words = words.dropFirst()
            }
            guard let first = words.popFirst() else { return false }
            // Shell predicates routinely return 1 for an absent optional file.
            // A project script named ./test is still a check.
            if first == "test" || first == "/bin/test" || first == "/usr/bin/test" { return false }
            let tool = (first as NSString).lastPathComponent.lowercased()
            switch tool {
            case "sh", "bash", "zsh":
                if let flag = words.first, ["-c", "-lc", "-ec", "-lec"].contains(flag),
                   let script = words.dropFirst().first {
                    return looksLikeCheck(script, depth: depth + 1)
                }
                return words.first.map(isCheckName) == true
            case "python", "python3":
                if words.first == "-m" { words = words.dropFirst() }
                return words.first.map(isCheckName) == true
            case "npm", "pnpm", "yarn", "bun", "uv":
                if words.first == "run" { words = words.dropFirst() }
                return words.first.map(isCheckName) == true
            case "swift", "cargo", "go", "dotnet", "make", "gmake", "gradle", "gradlew", "mvn", "npx", "xcrun":
                return words.first(where: { !$0.hasPrefix("-") }).map(isCheckName) == true
            case "git":
                return words.first == "diff" && words.contains("--check")
            case "xcodebuild":
                return !words.contains("-list") && !words.contains("-showBuildSettings") && !words.contains("-version")
            default:
                return isCheckName(tool)
            }
        }
    }

    private static func isCheckName(_ name: String) -> Bool {
        let tool = (name as NSString).lastPathComponent.lowercased()
        if tool == "swift-test" { return true }
        let action = tool.prefix { !".:-".contains($0) }
        return ["test", "check", "verify", "pytest", "unittest", "lint", "build", "ctest", "jest", "vitest", "xcodebuild"].contains(action)
    }
}
