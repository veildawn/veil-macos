import Foundation

/// Where the host's local socket lives (§3.1): inside the user's Application
/// Support directory, in a folder only the user can access.
public enum LocalEndpoint {
    /// Match the installed app and its helper by identity, not by the Swift
    /// compilation mode. The CLI continues to target the release by default.
    public enum Installation: String, Sendable {
        case release = "com.veildawn.veil"
        case debug = "com.veildawn.veil.debug"

        init(bundleID: String?) {
            self = bundleID == Self.debug.rawValue || bundleID == Self.debug.hostID ? .debug : .release
        }

        public var hostID: String { rawValue + ".veild" }
        public var dataFolder: String { self == .debug ? "Veil Debug" : "Veil" }
        public var workspaceFolder: String { self == .debug ? ".veil-debug" : ".veil" }
        public var urlScheme: String { self == .debug ? "veil-debug" : "veil" }
    }

    public static let installation = Installation(bundleID: Bundle.main.bundleIdentifier)

    public static var dataDirectory: String {
        let support = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first
            ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support")
        return (support as NSString).appendingPathComponent(installation.dataFolder)
    }

    public static func socketPath(dataDirectory: String = LocalEndpoint.dataDirectory) -> String {
        ((dataDirectory as NSString).appendingPathComponent("run") as NSString).appendingPathComponent("veild.sock")
    }

    /// Lets development builds point at a host with its own data directory.
    public static var resolvedSocketPath: String {
        ProcessInfo.processInfo.environment["VEIL_SOCKET"] ?? socketPath()
    }
}
