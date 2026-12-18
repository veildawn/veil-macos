import Foundation

/// The versioned, transport-independent phone pairing exchange. iroh is
/// responsible for peer authentication before either side parses these bytes.
public enum MobilePairingWire {
    public static let version = 1
    public static let pairingALPN = "veil/pair/1"
    public static let messagingALPN = "veil/vp/1"
    public static let qrPrefix = "veilpair1:"
    public static let secretLength = 32
    public static let maxInviteBytes = 4_096
    public static let maxFrameBytes = 16_384

    public enum Failure: String, Error, Sendable, Equatable {
        case malformed, unsupportedVersion, expired, denied, unavailable, unauthorized
    }

    public struct Relay: Codable, Equatable, Sendable {
        public enum Credential: String, Codable, Sendable { case ticket, sharedToken }
        public let url: String
        public let discoveryPort: UInt16?
        public let credential: Credential?
        public let token: String?

        public init(url: String, discoveryPort: UInt16? = nil,
                    credential: Credential? = nil, token: String? = nil) throws {
            guard let parsed = URLComponents(string: url), parsed.scheme == "https",
                  let host = parsed.host, !host.isEmpty, parsed.user == nil, parsed.password == nil,
                  parsed.query == nil, parsed.fragment == nil,
                  parsed.path.isEmpty || parsed.path == "/",
                  (parsed.port.map { (1...65_535).contains($0) } ?? true),
                  (credential == nil) == (token == nil),
                  token.map({ !$0.isEmpty && $0.utf8.count <= 1_024 && $0.utf8.allSatisfy { (33...126).contains($0) } }) ?? true
            else { throw Failure.malformed }
            self.url = url
            self.discoveryPort = discoveryPort
            self.credential = credential
            self.token = token
        }

        func validated() throws -> Relay {
            try Relay(url: url, discoveryPort: discoveryPort, credential: credential, token: token)
        }
    }

    public struct Invite: Codable, Equatable, Sendable {
        public let version: Int
        public let hostID: String
        public let hostName: String
        /// Coarse device family for the phone icon, never a serial number.
        public let hostModel: String?
        public let secret: Data
        public let addresses: [String]
        public let relay: Relay?

        public init(hostID: String, hostName: String, secret: Data, addresses: [String], relay: Relay? = nil, hostModel: String? = nil) {
            version = MobilePairingWire.version
            self.hostID = hostID
            self.hostName = hostName
            self.hostModel = hostModel
            self.secret = secret
            self.addresses = addresses
            self.relay = relay
        }

        public func validated() throws -> Invite {
            guard version == MobilePairingWire.version else { throw Failure.unsupportedVersion }
            guard endpointID(hostID), label(hostName), hostModel.map(label) ?? true, secret.count == secretLength,
                  addresses.count <= 12, addresses.allSatisfy(address),
                  !addresses.isEmpty || relay != nil
            else { throw Failure.malformed }
            _ = try relay?.validated()
            return self
        }
    }

    public struct Request: Codable, Equatable, Sendable {
        public let version: Int
        public let inviteSecret: Data
        public let deviceName: String

        /// Absent on older phones, which use the ticket whenever one is present.
        public let directOnly: Bool?

        public init(inviteSecret: Data, deviceName: String, directOnly: Bool? = nil) {
            version = MobilePairingWire.version
            self.inviteSecret = inviteSecret
            self.deviceName = deviceName
            self.directOnly = directOnly
        }

        public func validated() throws -> Request {
            guard version == MobilePairingWire.version else { throw Failure.unsupportedVersion }
            guard inviteSecret.count == secretLength, label(deviceName) else { throw Failure.malformed }
            return self
        }
    }

    public struct Grant: Codable, Equatable, Sendable {
        /// Only an explicit wildcard grants access to current and future threads.
        /// Existing single-thread grants retain their original scope.
        public static let allThreads = "*"
        public var coversAllThreads: Bool { threadID == Self.allThreads }
        public var isValid: Bool { coversAllThreads || TypeID.isValid(threadID, prefix: "thr") }

        public func permits(_ id: String) -> Bool {
            TypeID.isValid(id, prefix: "thr") && (coversAllThreads || id == threadID)
        }

        public let threadID: String
        public let canSend: Bool

        // Existing texts-only grants never acquire project creation on upgrade.
        private let createProjectThreads: Bool?
        public var canCreate: Bool { coversAllThreads && canSend && createProjectThreads == true }

        // Older grants have no management bit. Only the local access picker can add it.
        private let manageConversations: Bool?
        public var canManage: Bool { canCreate && manageConversations == true }

        // Absent on legacy devices and new invitations. Independent of write access.
        private var viewDetails: Bool?
        public var canViewDetails: Bool { viewDetails == true }

        public func allowingDetails(_ enabled: Bool) -> Self {
            var grant = self
            grant.viewDetails = enabled ? true : nil
            return grant
        }

        private var viewMedia: Bool?
        public var canViewMedia: Bool { viewMedia == true }

        public func allowingMedia(_ enabled: Bool) -> Self {
            var grant = self
            grant.viewMedia = enabled ? true : nil
            return grant
        }

        public var access: VPMobileAccess {
            canManage ? .manage : canCreate ? .sendAndCreate : canSend ? .send : .readOnly
        }

        /// Changing actions never changes which conversations the phone may see.
        public func changingAccess(to access: VPMobileAccess) throws -> Self {
            let next: Self
            switch access {
            case .readOnly: next = Self(threadID: threadID, canSend: false)
            case .send: next = Self(threadID: threadID, canSend: true)
            case .manage where coversAllThreads:
                next = Self(threadID: threadID, canSend: true, allowCreation: true, allowManagement: true)
            case .sendAndCreate where coversAllThreads:
                next = Self(threadID: threadID, canSend: true, allowCreation: true)
            default: throw Failure.unauthorized
            }
            return next.allowingDetails(canViewDetails).allowingMedia(canViewMedia)
        }

        public init(threadID: String, canSend: Bool, allowCreation: Bool = false, allowManagement: Bool = false) {
            self.manageConversations = allowManagement && allowCreation && canSend && threadID == Self.allThreads ? true : nil
            self.createProjectThreads = allowCreation && canSend && threadID == Self.allThreads ? true : nil
            self.threadID = threadID
            self.canSend = canSend
        }
    }

    public enum Result: String, Codable, Sendable {
        case approved, denied, expired, unsupportedVersion, invalid, unavailable
    }

    public struct Reply: Codable, Equatable, Sendable {
        public let version: Int
        public let result: Result
        public let grant: Grant?

        public init(result: Result, grant: Grant? = nil) {
            version = MobilePairingWire.version
            self.result = result
            self.grant = grant
        }
    }

    public static func endpointID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func label(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 120 && !name.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.illegalCharacters.contains($0)
                || (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
        }
    }

    private static func address(_ value: String) -> Bool {
        guard value.utf8.count <= 70,
              let colon = value.lastIndex(of: ":"),
              let port = UInt16(value[value.index(after: colon)...]), port != 0
        else { return false }
        let host = value[..<colon]
        let bytes = host.utf8
        if host.first == "[", host.last == "]", host.contains(":") {
            return bytes.count >= 4 && bytes.allSatisfy {
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                    || $0 == 58 || $0 == 46 || $0 == 91 || $0 == 93
            }
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil && $0.utf8.allSatisfy { (48...57).contains($0) } }
    }

    public static func encodeInvite(_ invite: Invite) throws -> String {
        let bytes = try JSONEncoder().encode(invite.validated())
        let text = qrPrefix + bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        guard text.utf8.count <= maxInviteBytes else { throw Failure.malformed }
        return text
    }

    public static func decodeInvite(_ code: String) throws -> Invite {
        guard code.utf8.count <= maxInviteBytes, code.hasPrefix(qrPrefix) else { throw Failure.malformed }
        let text = code.dropFirst(qrPrefix.count)
        guard !text.isEmpty, text.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }), text.utf8.count % 4 != 1 else { throw Failure.malformed }
        let base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: base + String(repeating: "=", count: (4 - base.utf8.count % 4) % 4))
        else { throw Failure.malformed }
        do { return try JSONDecoder().decode(Invite.self, from: bytes).validated() }
        catch let failure as Failure { throw failure }
        catch { throw Failure.malformed }
    }

    public static func encodeFrame<Message: Encodable>(_ message: Message) throws -> Data {
        let payload = try JSONEncoder().encode(message)
        guard !payload.isEmpty, payload.count <= maxFrameBytes else { throw Failure.malformed }
        var length = UInt32(payload.count).bigEndian
        return withUnsafeBytes(of: &length) { Data($0) } + payload
    }

    public static func payloadLength(_ header: Data) throws -> Int {
        guard header.count == 4 else { throw Failure.malformed }
        let size = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard size > 0, size <= maxFrameBytes else { throw Failure.malformed }
        return Int(size)
    }

    public static func decodePayload<Message: Decodable>(_ type: Message.Type, from data: Data) throws -> Message {
        guard !data.isEmpty, data.count <= maxFrameBytes else { throw Failure.malformed }
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw Failure.malformed }
    }
}
