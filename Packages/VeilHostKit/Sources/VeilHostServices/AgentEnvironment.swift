import CryptoKit
import Darwin
import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

/// PRV-08, PRV-14. Only discovery and installation use the login shell.
/// Never point a provider home at the user's real home, even on I/O failure.
struct AgentEnvironment: Sendable {
    let data: URL
    let base: @Sendable () -> [String: String]

    func root(_ id: InstanceID) -> URL {
        data.appendingPathComponent(DataDirectory.agents, isDirectory: true).appendingPathComponent(id.rawValue, isDirectory: true)
    }

    func home(_ id: InstanceID) -> URL {
        root(id).appendingPathComponent("home", isDirectory: true)
    }

    func socketDirectory(_ id: InstanceID) -> URL {
        let digest = SHA256.hash(data: Data(home(id).path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: "/private/tmp/veil-" + digest)
    }

    func remove(_ id: InstanceID) {
        let fm = FileManager.default
        let agents = data.appendingPathComponent(DataDirectory.agents, isDirectory: true)
        if agents.resolvingSymlinksInPath().standardizedFileURL.path == agents.standardizedFileURL.path {
            let instanceRoot = root(id)
            if fm.fileExists(atPath: instanceRoot.path) { try? fm.removeItem(at: instanceRoot) }
        }
        let sockets = socketDirectory(id)
        if fm.fileExists(atPath: sockets.path) { try? fm.removeItem(at: sockets) }
    }

    static func directory(_ url: URL) throws {
        let fm = FileManager.default
        let path = url.path
        let failure = DomainError(VPErrorCode.isolationFailed)
        let parent = url.deletingLastPathComponent()
        guard path != "/", parent.path != path else { throw failure }
        if !fm.fileExists(atPath: parent.path) { try directory(parent) }
        // Check every pre-existing ancestor BEFORE creating anything below it.
        guard parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.standardizedFileURL.path else { throw failure }
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw failure }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), fchmod(fd, 0o700) == 0 else { throw failure }
    }

    /// GUI launches can lack the socket inherited by an interactive terminal.
    /// Prefer the user's configured agent (including third-party agents).
    static func loginEnvironment() async -> [String: String] {
        var resolved = await LoginShellEnvironment.resolve()
        resolved["SSH_AUTH_SOCK"] = await sshSocket(resolved["SSH_AUTH_SOCK"]) {
            let result = try? await CommandRunner.run("/bin/launchctl", ["getenv", "SSH_AUTH_SOCK"],
                                                      environment: [:], timeout: .seconds(2))
            return result?.succeeded == true ? result?.trimmedStdout : nil
        }
        return resolved
    }

    static func sshSocket(_ configured: String?, launchd: () async -> String?) async -> String? {
        if let configured, !configured.isEmpty { return configured }
        guard let socket = await launchd(), socket.hasPrefix("/") else { return nil }
        return socket
    }

    static func searchPath(_ source: [String: String]) -> String {
        let path = (source["PATH"] ?? "").split(separator: ":").filter { $0.first == "/" }.joined(separator: ":")
        return path.isEmpty ? "/usr/bin:/bin:/usr/sbin:/sbin" : path
    }

    /// PRV-14. Resolve overrides against the login environment, never the
    /// isolated HOME or a workspace-relative path.
    private static func applyGrants(_ grants: VPAgentEnvironment, source: [String: String],
                                    root: URL, to env: inout [String: String]) throws {
        let home = source["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? NSHomeDirectory()
        func path(_ key: String) -> String? {
            guard let value = source[key] else { return nil }
            if value.hasPrefix("~/") { return home + value.dropFirst() }
            return value.hasPrefix("/") ? value : nil
        }
        if grants.sshAgent {
            env["SSH_AUTH_SOCK"] = path("SSH_AUTH_SOCK")
        }
        if grants.npmConfig {
            env["NPM_CONFIG_USERCONFIG"] = path("npm_config_userconfig") ?? path("NPM_CONFIG_USERCONFIG") ?? home + "/.npmrc"
            env["NPM_CONFIG_GLOBALCONFIG"] = path("npm_config_globalconfig") ?? path("NPM_CONFIG_GLOBALCONFIG")
        }
        guard grants.gitConfig else { return }
        let xdg = path("XDG_CONFIG_HOME") ?? home + "/.config"
        let git = path("GIT_CONFIG_GLOBAL")
        let dotfile = home + "/.gitconfig"
        let alternate = xdg + "/git/config"
        env["GIT_CONFIG_GLOBAL"] = git ?? (!FileManager.default.fileExists(atPath: dotfile)
            && FileManager.default.fileExists(atPath: alternate) ? alternate : dotfile)
        env["GH_CONFIG_DIR"] = path("GH_CONFIG_DIR") ?? xdg + "/gh"
        env["VEIL_GIT_HOME"] = home
        env["VEIL_GIT_XDG"] = xdg
        try installGitCommands(in: root, explicitConfig: git != nil, environment: &env)
    }

    func make(_ record: InstanceRecord, isolation: AgentIsolation? = nil, grants: VPAgentEnvironment = .init()) throws -> [String: String] {
        let source = base()
        let home = home(record.id), root = home.deletingLastPathComponent()
        let config = root.appendingPathComponent("config"), cache = root.appendingPathComponent("cache")
        let runtime = root.appendingPathComponent("runtime"), share = root.appendingPathComponent("data")
        for dir in [home, config, cache, runtime, share] { try Self.directory(dir) }
        var env = ["PATH": Self.searchPath(source), "HOME": home.path, "XDG_CONFIG_HOME": config.path,
                   "XDG_DATA_HOME": share.path, "XDG_STATE_HOME": share.appendingPathComponent("state").path,
                   "XDG_CACHE_HOME": cache.path, "XDG_RUNTIME_DIR": runtime.path, "TMPDIR": runtime.path + "/",
                   "LANG": source["LANG"] ?? "en_US.UTF-8", "SHELL": "/bin/zsh", "ZDOTDIR": home.path,
                   "VEIL_AGENT_INSTANCE": record.id.rawValue, "VEIL_SUBPROCESS": "1"]
        for key in ["USER", "LOGNAME", "LC_ALL", "LC_CTYPE", "TERM", "COLORTERM", "TZ", "DEVELOPER_DIR", "SDKROOT"] {
            env[key] = source[key]
        }
        try Self.applyGrants(grants, source: source, root: root, to: &env)

        guard let isolation else { return env }
        for subdirectory in isolation.homeDirectories {
            try Self.directory(home.appendingPathComponent(subdirectory))
        }
        for (key, subdirectory) in isolation.homePathVariables {
            env[key] = subdirectory.isEmpty ? home.path : home.appendingPathComponent(subdirectory).path
        }
        for (key, subdirectory) in isolation.cachePathVariables {
            env[key] = cache.appendingPathComponent(subdirectory).path
        }
        for (key, value) in isolation.staticVariables {
            env[key] = value
        }
        // Darwin sun_path is 104 bytes; drivers that open domain sockets under
        // TMPDIR or a socket path get an instance-private short temp root.
        if isolation.usesShortSocketTempDir {
            let sockets = socketDirectory(record.id)
            try Self.directory(sockets)
            env["TMPDIR"] = sockets.path + "/"
            for (key, filename) in isolation.socketFileVariables {
                env[key] = sockets.appendingPathComponent(filename).path
            }
        }
        return env
    }
}
