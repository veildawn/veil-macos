import Darwin
import Foundation
import VeilProtocol
import VeilSystem

/// Only role sessions opt into this restriction. Ordinary supervised turns
/// can still write with approval. Child processes inherit the same sandbox.
package enum SessionFileAccess: Hashable, Sendable {
    case standard
    case readOnly(workspace: String, instance: String, temporary: String)

    private static let launcher = "/usr/bin/sandbox-exec"
    static let available = FileManager.default.isExecutableFile(atPath: launcher)

    package init(workspace: String, instanceRoot: URL, socketDirectory: URL?) throws {
        // Foundation can abbreviate /private/var to /var. Seatbelt matches
        // kernel paths, so use realpath and refuse missing or invalid roots.
        func canonical(_ path: String) throws -> String {
            guard path.hasPrefix("/"), !path.utf8.contains(0), let resolved = realpath(path, nil) else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
            defer { free(resolved) }
            guard let result = String(validatingCString: resolved), result != "/" else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
            return result
        }
        let instance = try canonical(instanceRoot.path)
        let temporary = try socketDirectory.map { try canonical($0.path) } ?? instance
        self = .readOnly(workspace: try canonical(workspace), instance: instance, temporary: temporary)
    }

    // Keep the agent's private state and socket directory writable. Pass paths
    // as data, never as profile source. The workspace deny takes precedence
    // even if a project overlaps an allowed directory.
    private static let profile = """
    (version 1)
    (allow default)
    (deny file-write*)
    (allow file-write* (subpath (param "INSTANCE")) (subpath (param "TEMP")) (literal "/dev/null"))
    (deny file-write* (subpath (param "WORKSPACE")))
    """

    func launch(executable: String, arguments: [String], environment: [String: String],
                directory: String, pipeStdin: Bool = true) throws -> ChildProcess {
        switch self {
        case .standard:
            return try ChildProcess(executable: executable, arguments: arguments, environment: environment,
                                    directory: directory, pipeStdin: pipeStdin)
        case let .readOnly(workspace, instance, temporary):
            guard Self.available, executable.hasPrefix("/") else { throw ProviderFailure(VPErrorCode.isolationFailed) }
            let args = ["-D", "INSTANCE=" + instance, "-D", "TEMP=" + temporary,
                        "-D", "WORKSPACE=" + workspace, "-p", Self.profile, executable]
            return try ChildProcess(executable: Self.launcher, arguments: args + arguments, environment: environment,
                                    directory: directory, pipeStdin: pipeStdin)
        }
    }
}
