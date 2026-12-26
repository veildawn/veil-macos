import CryptoKit
import Darwin
import Foundation
import VeilEngine
import VeilProtocol

/// Non-secret proxy configuration persisted in `AgentLibrary.State` per instance.
/// Credentials and custom header values live exclusively in the Keychain vault.
public struct CustomProxyConfig: Codable, Sendable, Equatable {
    public var source: ProxyConfigSource
    public var baseURL: String
    public var authStyle: ProxyAuthStyle
    public var wireAPI: String?
    public var defaultModel: String?
    public var modelIDs: [String]
    public var tierModels: [String: String]
    public var headerNames: [String]

    public init(
        source: ProxyConfigSource,
        baseURL: String = "",
        authStyle: ProxyAuthStyle = .none,
        wireAPI: String? = nil,
        defaultModel: String? = nil,
        modelIDs: [String] = [],
        tierModels: [String: String] = [:],
        headerNames: [String] = []
    ) {
        self.source = source
        self.baseURL = baseURL
        self.authStyle = authStyle
        self.wireAPI = wireAPI
        self.defaultModel = defaultModel
        self.modelIDs = modelIDs
        self.tierModels = tierModels
        self.headerNames = headerNames
    }
}

/// In-memory resolved proxy configuration, including transient credentials read
/// from local CLI config or Keychain. Never serialized to SQLite, logs, or RPC.
public struct ResolvedCustomProxy: Sendable, Equatable {
    public var detectedSource: String
    public var sourcePath: String?
    public var baseURL: String
    public var authStyle: ProxyAuthStyle
    public var secret: String?
    public var wireAPI: String?
    public var defaultModel: String?
    public var reasoningEffort: String?
    public var serviceTier: String?
    public var modelIDs: [String]
    public var tierModels: [String: String]
    public var customHeaders: [String: String]
    public var extraEnv: [String: String]
    public var catalogFilePath: String?
    public var modelPicker: JSONValue?

    public init(
        detectedSource: String,
        sourcePath: String? = nil,
        baseURL: String,
        authStyle: ProxyAuthStyle = .none,
        secret: String? = nil,
        wireAPI: String? = nil,
        defaultModel: String? = nil,
        reasoningEffort: String? = nil,
        serviceTier: String? = nil,
        modelIDs: [String] = [],
        tierModels: [String: String] = [:],
        customHeaders: [String: String] = [:],
        extraEnv: [String: String] = [:],
        catalogFilePath: String? = nil,
        modelPicker: JSONValue? = nil
    ) {
        self.detectedSource = detectedSource
        self.sourcePath = sourcePath
        self.baseURL = baseURL
        self.authStyle = authStyle
        self.secret = secret
        self.wireAPI = wireAPI
        self.defaultModel = defaultModel
        self.reasoningEffort = reasoningEffort
        self.serviceTier = serviceTier
        self.modelIDs = modelIDs
        self.tierModels = tierModels
        self.customHeaders = customHeaders
        self.extraEnv = extraEnv
        self.catalogFilePath = catalogFilePath
        self.modelPicker = modelPicker
    }

    public var hasSecret: Bool {
        secret?.isEmpty == false
    }

    public func summary(source: ProxyConfigSource) -> ProxyConfigSummary {
        ProxyConfigSummary(
            source: source,
            detectedSource: source == .localSync ? detectedSource : nil,
            baseURL: baseURL,
            authStyle: authStyle,
            wireAPI: wireAPI,
            defaultModel: defaultModel,
            modelIDs: modelIDs,
            tierModels: tierModels,
            headerNames: customHeaders.keys.sorted(),
            hasSecret: hasSecret
        )
    }
}

/// Shared validation, URL normalization, loopback NO_PROXY injection, and
/// isolated file projection helpers for custom proxy adapters.
public enum CustomProxyValidation {
    static let maxLocalConfigBytes = 2 * 1024 * 1024
    static let maxModelCount = 200
    static let maxHeaderCount = 32
    static let forbiddenHeaders: Set<String> = [
        "host", "content-length", "connection", "transfer-encoding", "keep-alive", "upgrade",
        "authorization", "proxy-authorization",
    ]

    public static func normalizeBaseURL(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 2048,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
        else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "base_url"])
        }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil
        else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "base_url"])
        }
        components.scheme = scheme
        while components.path.count > 1 && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        if components.path == "/" {
            components.path = ""
        }
        guard let normalized = components.string, !normalized.isEmpty else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "base_url"])
        }
        return normalized
    }

    public static func isLoopbackBaseURL(_ baseURL: String) -> Bool {
        guard let host = URLComponents(string: baseURL)?.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]" || host.hasPrefix("127.")
    }

    public static func isFirstPartyBaseURL(_ baseURL: String?, hosts: Set<String>) -> Bool {
        guard let raw = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased() else {
            return false
        }
        return hosts.contains(host)
    }

    public static func appendLoopbackNoProxy(to environment: inout [String: String]) {
        var entries: [String] = []
        for key in ["NO_PROXY", "no_proxy"] {
            for item in (environment[key] ?? "").split(separator: ",") {
                let clean = item.trimmingCharacters(in: .whitespaces)
                if !clean.isEmpty && !entries.contains(clean) {
                    entries.append(clean)
                }
            }
        }
        for host in ["127.0.0.1", "localhost", "::1"] where !entries.contains(host) {
            entries.append(host)
        }
        let joined = entries.joined(separator: ",")
        environment["NO_PROXY"] = joined
        environment["no_proxy"] = joined
    }

    public static func validateSecret(_ raw: String?, field: String = "secret") throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count <= 8192,
              !trimmed.contains("\0"), !trimmed.contains("\r"), !trimmed.contains("\n") else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": field])
        }
        return trimmed
    }

    public static func validateSingleModelID(_ raw: String?, field: String = "default_model") throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count <= 256,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
        else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": field])
        }
        return trimmed
    }

    public static func validateModelIDs(_ raw: [String], field: String = "model_ids") throws -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for entry in raw {
            guard let clean = try validateSingleModelID(entry, field: field) else { continue }
            if seen.insert(clean).inserted {
                result.append(clean)
            }
            guard result.count <= maxModelCount else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": field])
            }
        }
        return result
    }

    public static func validateHeaders(_ raw: [String: String]) throws -> [String: String] {
        guard raw.count <= maxHeaderCount else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "custom_headers"])
        }
        var result: [String: String] = [:]
        var lowerNames: Set<String> = []
        for (rawKey, rawValue) in raw.sorted(by: { $0.key < $1.key }) {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, key.utf8.count <= 128,
                  key.wholeMatch(of: /[A-Za-z0-9-]+/) != nil,
                  !forbiddenHeaders.contains(key.lowercased()),
                  lowerNames.insert(key.lowercased()).inserted,
                  !value.isEmpty, value.utf8.count <= 8192,
                  !value.contains("\0"), !value.contains("\r"), !value.contains("\n")
            else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "custom_headers"])
            }
            result[key] = value
        }
        return result
    }

    static func realHomeDirectory(from baseEnvironment: [String: String]) -> String {
        if let home = baseEnvironment["HOME"], home.hasPrefix("/") {
            return home
        }
        return NSHomeDirectory()
    }

    static func expandTilde(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + String(path.dropFirst()) }
        return path
    }

    /// Reads a bounded regular file from the user's local CLI config directory.
    /// Rejects directories, FIFOs, sockets, and oversized files. Never writes to the source path.
    static func readLocalRegularFile(at path: String, maxBytes: Int = maxLocalConfigBytes) -> Data? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0,
              info.st_size <= maxBytes else {
            return nil
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try? handle.readToEnd() ?? Data()
    }

    /// Writes a non-secret projected file strictly inside the instance's isolated home
    /// with 0600 permissions, verifying all ancestor directories against symlink escape.
    static func writeIsolatedFile(_ data: Data, to target: URL, inside isolatedHome: URL) throws {
        try IsolatedStorage.verifyAncestors(target, inside: isolatedHome, isolated: true)
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try IsolatedStorage.verifyAncestors(target, inside: isolatedHome, isolated: true)
        // Skip rewrite when identical to preserve file mtime and minimize disk churn.
        if let existing = try? IsolatedStorage.readRegularFile(target), existing == data {
            return
        }
        let temp = parent.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw DomainError(VPErrorCode.isolationFailed)
        }
        do {
            if FileManager.default.fileExists(atPath: target.path) {
                _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: target)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw DomainError(VPErrorCode.isolationFailed)
        }
    }

    static func removeIsolatedFile(_ target: URL, inside isolatedHome: URL) {
        guard (try? IsolatedStorage.verifyAncestors(target, inside: isolatedHome, isolated: true)) != nil else {
            return
        }
        try? FileManager.default.removeItem(at: target)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
