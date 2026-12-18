import Foundation

/// The registry binds each one-time enrollment code to a canonical HTTPS origin.
public struct MobileRelayConfiguration: Equatable, Sendable {
    public let origin: String
    public let enrollmentCode: String

    /// A registration code contains its canonical origin. Show it for review
    /// before sending anything, and apply the same checks as a typed address.
    public init(enrollmentCode: String) throws {
        let code = enrollmentCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = code.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[1].utf8.count <= 684 else { throw MobilePairingWire.Failure.malformed }
        let encoded = fields[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = encoded + String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), let address = String(data: bytes, encoding: .utf8) else {
            throw MobilePairingWire.Failure.malformed
        }
        try self.init(address: address, code: code)
    }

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
