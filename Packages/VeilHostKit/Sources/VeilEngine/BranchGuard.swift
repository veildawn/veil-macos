import Foundation

/// A switch affects every thread using the same checkout. Warn on contention
/// without changing the normal approval policy for project work.
public enum BranchGuard {
    public static let instructions = """
        This is the project's shared main checkout. You may create and switch local branches here as needed for the user's task. \
        Check the current branch and working tree first, preserve uncommitted changes, and verify the target branch before committing or pushing. \
        A switch affects other threads using this directory. Do not delete branches unless requested.
        """

    /// Group members integrate reviewed work on the checked-out branch only.
    public static func blocksGroupSwitch(_ command: String, in thread: ThreadRecord) -> Bool {
        thread.chat?.kind == .group && thread.workspaceMode == .main && switchesBranch(command: command)
    }

    public static let groupFeedback = "Group members must leave the shared checkout on its current branch. Use a task worktree for separate work."

    /// Ambiguous checkout targets may name a branch or a file. An explicit
    /// path list disambiguates file restoration.
    public static func switchesBranch(command: String) -> Bool {
        guard let segments = ShellLexer.segments(command) else { return false }
        return segments.contains { switchesBranch(words: $0.words) }
    }

    static func switchesBranch(words: [String]) -> Bool {
        var remaining = words
        while let first = remaining.first, ["(", ")", "{", "}"].contains(first) || (!first.hasPrefix("-") && first.contains("=")) {
            remaining.removeFirst()
        }
        guard let first = remaining.first else { return false }
        let tool = (first as NSString).lastPathComponent
        let arguments = Array(remaining.dropFirst())
        // `zsh -lc '…'` or `bash -e -c '…'` → judge the inner command line.
        if ["sh", "bash", "zsh"].contains(tool) {
            var idx = 0
            while idx < arguments.count {
                let flag = arguments[idx]
                if flag == "-c" || (flag.hasPrefix("-") && !flag.hasPrefix("--") && flag.dropFirst().contains("c")) {
                    if idx + 1 < arguments.count {
                        return switchesBranch(command: arguments[idx + 1])
                    }
                    return false
                }
                if flag.hasPrefix("-") {
                    idx += 1
                    continue
                }
                break
            }
        }
        if tool == "env" || tool == "command" {
            let inner = Array(arguments.drop { $0.contains("=") || $0.hasPrefix("-") })
            guard !inner.isEmpty, inner != arguments else { return false }
            return switchesBranch(words: inner)
        }
        guard tool == "git", let (subcommand, rest) = gitSubcommand(arguments) else { return false }
        switch subcommand {
        case "switch":
            // Switching branches is the entire purpose of the subcommand.
            return true
        case "checkout":
            return checkoutSwitches(rest)
        default:
            return false
        }
    }

    /// The subcommand after git's global options, and its own arguments.
    /// `-C`, `-c`, `--git-dir`, `--work-tree` and `--namespace` take values.
    static func gitSubcommand(_ arguments: [String]) -> (sub: String, rest: [String])? {
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            if ["-C", "-c", "--git-dir", "--work-tree", "--namespace"].contains(word) {
                index += 2
                continue
            }
            if word.hasPrefix("-") {
                index += 1
                continue
            }
            return (word, Array(arguments[(index + 1)...]))
        }
        return nil
    }

    static func checkoutSwitches(_ arguments: [String]) -> Bool {
        for word in arguments.prefix(while: { $0 != "--" }) {
            // Create-or-move flags in any spelling: separate, combined short, long.
            if ["-b", "-B", "-c", "-C", "-d", "--detach", "--orphan"].contains(word) { return true }
            if word.hasPrefix("-"), !word.hasPrefix("--"), word.dropFirst().contains(where: { "bBcCd".contains($0) }) { return true }
        }
        if arguments.contains("--") {
            // `git checkout <tree-ish> -- <paths>` restores files; it does not switch.
            return false
        }
        // No `--` disambiguation: any target (including `-` for `@{-1}`) is
        // ambiguous between branch and path, and git prefers the branch.
        return arguments.contains { $0 == "-" || !$0.hasPrefix("-") }
    }
}

extension DecisionContext {
    func hasOtherActiveThread(in thread: ThreadRecord) -> Bool {
        guard thread.workspaceMode == .main, let path = thread.workspace.path else { return false }
        return state.threads.values.contains {
            $0.id != thread.id && $0.activeTurnID != nil && $0.workspace.path == path
        }
    }

    mutating func warnAboutBranchSwitch(_ request: RequestRecord, in thread: ThreadRecord) {
        guard thread.workspaceMode == .main, let command = request.command,
              BranchGuard.switchesBranch(command: command), hasOtherActiveThread(in: thread) else { return }
        var notice = newItem(thread: thread.id, turn: request.turnID, kind: .notice, status: .completed)
        notice.notice = NoticeRecord(code: "workspace.branch_switch_shared")
        put(notice)
    }
}
