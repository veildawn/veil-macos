import Darwin
import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

extension AgentEnvironment {
    /// macOS gh can find hosts.yml via GH_CONFIG_DIR but cannot use the
    /// login keychain under a different HOME. Git also invokes gh by absolute
    /// path. Scope the login HOME to these commands and their children.
    static func installGitCommands(in root: URL, explicitConfig: Bool, environment: inout [String: String]) throws {
        let bin = root.appendingPathComponent("git-bin")
        let path = environment["PATH"] ?? ""
        guard !bin.path.contains(":") else { throw DomainError(VPErrorCode.isolationFailed) }
        try directory(bin)
        let fm = FileManager.default
        let commands = ["git", "gh"]
        guard try fm.contentsOfDirectory(atPath: bin.path).allSatisfy(commands.contains) else {
            throw DomainError(VPErrorCode.isolationFailed)
        }
        for command in commands {
            let target = bin.appendingPathComponent(command)
            guard let executable = ExecutableLocator.find(command, path: path) else {
                guard unlink(target.path) == 0 || errno == ENOENT else { throw DomainError(VPErrorCode.isolationFailed) }
                continue
            }
            // Both global config locations participate in native Git discovery.
            let reset = command == "git" && !explicitConfig ? "unset GIT_CONFIG_GLOBAL" : ""
            let script = """
            #!/bin/sh
            export HOME="${VEIL_GIT_HOME:?}" XDG_CONFIG_HOME="${VEIL_GIT_XDG:?}"
            \(reset)
            exec '\(executable.replacingOccurrences(of: "'", with: "'\\''"))' "$@"
            """
            try install(script, at: target)
        }
        environment["PATH"] = bin.path + ":" + path

        // macOS path_helper prepends system paths in /etc/zprofile and
        // /etc/profile. Restore the two granted commands after login startup.
        // Keep all generated files outside the provider's own dotfiles.
        let shell = root.appendingPathComponent("git-shell")
        try directory(shell)
        let restorePath = """
        if [ -n "${VEIL_GIT_BIN:-}" ] && [ "${PATH%%:*}" != "$VEIL_GIT_BIN" ]; then
            export PATH="$VEIL_GIT_BIN:$PATH"
        fi
        """
        try install(restorePath, at: shell.appendingPathComponent("bash-env"))
        try install("""
        if [[ ! -o login ]]; then export ZDOTDIR="$VEIL_AGENT_ZDOTDIR"; fi
        if [[ -r "$VEIL_AGENT_ZDOTDIR/.zshenv" ]]; then source "$VEIL_AGENT_ZDOTDIR/.zshenv"; fi
        """, at: shell.appendingPathComponent(".zshenv"))
        try install("""
        export ZDOTDIR="$VEIL_AGENT_ZDOTDIR"
        if [[ -r "$ZDOTDIR/.zprofile" ]]; then source "$ZDOTDIR/.zprofile"; fi
        \(restorePath)
        """, at: shell.appendingPathComponent(".zprofile"))
        environment["VEIL_GIT_BIN"] = bin.path
        environment["VEIL_GIT_SHELL"] = shell.path
        environment["VEIL_AGENT_ZDOTDIR"] = environment["ZDOTDIR"]
        environment["ZDOTDIR"] = shell.path
        // Bash expands this value, so never embed a literal directory name.
        environment["BASH_ENV"] = "${VEIL_GIT_SHELL}/bash-env"
    }

    private static func install(_ script: String, at target: URL) throws {
        let temp = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { _ = unlink(temp.path) }
        guard FileManager.default.createFile(atPath: temp.path, contents: Data(script.utf8),
                                             attributes: [.posixPermissions: 0o700]),
              rename(temp.path, target.path) == 0 else {
            throw DomainError(VPErrorCode.isolationFailed)
        }
    }
}
