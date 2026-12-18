import Foundation

/// The registry binds each one-time enrollment code to a canonical HTTPS origin.
public struct MobileRelayConfiguration: Equatable, Sendable {
    public let origin: String
    public let enrollmentCode: String

    public init(address: String, code: String) throws {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 512, !value.contains("%"), !value.contains("\\"),
              var parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              var host = parts.host?.lowercased(), !host.isEmpty, !value.hasSuffix(":"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { throw MobilePairingWire.Failure.malformed }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, !host.hasSuffix("."), !host.contains("..") else {
            throw MobilePairingWire.Failure.malformed
        }
        parts.scheme = "https"
        parts.host = host
        parts.path = "/"
        if parts.port == 443 { parts.port = nil }
        guard let url = parts.url?.absoluteString else { throw MobilePairingWire.Failure.malformed }
        origin = try MobilePairingWire.Relay(url: url).url
        if !code.isEmpty {
            let fields = code.split(separator: ".", omittingEmptySubsequences: false)
            let encoded = Data(origin.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            guard fields.count == 3, fields[0] == "veil1", fields[1] == encoded, fields[2].utf8.count == 43,
                  Data(base64Encoded: fields[2].replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/") + "=")?.count == 32
            else { throw MobilePairingWire.Failure.unauthorized }
        }
        enrollmentCode = code
    }
}
