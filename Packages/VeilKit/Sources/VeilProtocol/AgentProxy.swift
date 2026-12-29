import Foundation

/// The address is visible in the public agent catalog and child process environments.
/// Only accept a proxy origin with an explicit port and no credentials.
public enum AgentProxy {
    public static func normalized(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        guard var parts = URLComponents(string: value, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https", "socks5"].contains(scheme),
              let host = parts.host, !host.isEmpty, !value.contains("%"),
              let port = parts.port, (1...65535).contains(port),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        parts.scheme = scheme
        parts.path = ""
        return parts.string
    }
}
