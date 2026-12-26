import Foundation

/// How an agent instance obtains its custom API proxy configuration.
public enum ProxyConfigSource: String, Codable, Sendable, Equatable {
    /// Dynamically reads and sanitizes the user's local CLI proxy configuration (e.g. Magpie).
    case localSync
    /// User-entered endpoint and credentials stored in Veil (secrets in Keychain only).
    case manual
}

/// How an agent instance authenticates to a custom API proxy.
public enum ProxyAuthStyle: String, Codable, Sendable, Equatable {
    case none
    case bearerToken
    case apiKey
}

/// Non-secret summary of an instance's active custom proxy configuration,
/// persisted on `InstanceRecord` and projected to clients. Never contains tokens or header values.
/// Heap-backed (8 bytes inline) to keep `InstanceRecord` and `Decider` stack frames small in debug builds.
public struct ProxyConfigSummary: Codable, Sendable, Equatable {
    private final class Storage: Codable, Sendable, Equatable {
        let source: ProxyConfigSource
        let detectedSource: String?
        let baseURL: String
        let authStyle: ProxyAuthStyle
        let wireAPI: String?
        let defaultModel: String?
        let modelIDs: [String]
        let tierModels: [String: String]
        let headerNames: [String]
        let hasSecret: Bool

        init(
            source: ProxyConfigSource,
            detectedSource: String?,
            baseURL: String,
            authStyle: ProxyAuthStyle,
            wireAPI: String?,
            defaultModel: String?,
            modelIDs: [String],
            tierModels: [String: String],
            headerNames: [String],
            hasSecret: Bool
        ) {
            self.source = source
            self.detectedSource = detectedSource
            self.baseURL = baseURL
            self.authStyle = authStyle
            self.wireAPI = wireAPI
            self.defaultModel = defaultModel
            self.modelIDs = modelIDs
            self.tierModels = tierModels
            self.headerNames = headerNames
            self.hasSecret = hasSecret
        }

        static func == (lhs: Storage, rhs: Storage) -> Bool {
            if lhs === rhs { return true }
            return lhs.source == rhs.source
                && lhs.detectedSource == rhs.detectedSource
                && lhs.baseURL == rhs.baseURL
                && lhs.authStyle == rhs.authStyle
                && lhs.wireAPI == rhs.wireAPI
                && lhs.defaultModel == rhs.defaultModel
                && lhs.modelIDs == rhs.modelIDs
                && lhs.tierModels == rhs.tierModels
                && lhs.headerNames == rhs.headerNames
                && lhs.hasSecret == rhs.hasSecret
        }
    }

    private var storage: Storage

    public var source: ProxyConfigSource {
        get { storage.source }
        set { update(source: newValue) }
    }
    /// Detected local tool/source identifier, e.g. "magpie" or "local".
    public var detectedSource: String? {
        get { storage.detectedSource }
        set { update(detectedSource: .some(newValue)) }
    }
    public var baseURL: String {
        get { storage.baseURL }
        set { update(baseURL: newValue) }
    }
    public var authStyle: ProxyAuthStyle {
        get { storage.authStyle }
        set { update(authStyle: newValue) }
    }
    public var wireAPI: String? {
        get { storage.wireAPI }
        set { update(wireAPI: .some(newValue)) }
    }
    public var defaultModel: String? {
        get { storage.defaultModel }
        set { update(defaultModel: .some(newValue)) }
    }
    public var modelIDs: [String] {
        get { storage.modelIDs }
        set { update(modelIDs: newValue) }
    }
    public var tierModels: [String: String] {
        get { storage.tierModels }
        set { update(tierModels: newValue) }
    }
    public var headerNames: [String] {
        get { storage.headerNames }
        set { update(headerNames: newValue) }
    }
    public var hasSecret: Bool {
        get { storage.hasSecret }
        set { update(hasSecret: newValue) }
    }

    public init(
        source: ProxyConfigSource,
        detectedSource: String? = nil,
        baseURL: String,
        authStyle: ProxyAuthStyle = .none,
        wireAPI: String? = nil,
        defaultModel: String? = nil,
        modelIDs: [String] = [],
        tierModels: [String: String] = [:],
        headerNames: [String] = [],
        hasSecret: Bool = false
    ) {
        storage = Storage(
            source: source,
            detectedSource: detectedSource,
            baseURL: baseURL,
            authStyle: authStyle,
            wireAPI: wireAPI,
            defaultModel: defaultModel,
            modelIDs: modelIDs,
            tierModels: tierModels,
            headerNames: headerNames,
            hasSecret: hasSecret
        )
    }

    private mutating func update(
        source: ProxyConfigSource? = nil,
        detectedSource: String?? = nil,
        baseURL: String? = nil,
        authStyle: ProxyAuthStyle? = nil,
        wireAPI: String?? = nil,
        defaultModel: String?? = nil,
        modelIDs: [String]? = nil,
        tierModels: [String: String]? = nil,
        headerNames: [String]? = nil,
        hasSecret: Bool? = nil
    ) {
        storage = Storage(
            source: source ?? storage.source,
            detectedSource: detectedSource ?? storage.detectedSource,
            baseURL: baseURL ?? storage.baseURL,
            authStyle: authStyle ?? storage.authStyle,
            wireAPI: wireAPI ?? storage.wireAPI,
            defaultModel: defaultModel ?? storage.defaultModel,
            modelIDs: modelIDs ?? storage.modelIDs,
            tierModels: tierModels ?? storage.tierModels,
            headerNames: headerNames ?? storage.headerNames,
            hasSecret: hasSecret ?? storage.hasSecret
        )
    }

    public init(from decoder: any Decoder) throws {
        storage = try Storage(from: decoder)
    }

    public func encode(to encoder: any Encoder) throws {
        try storage.encode(to: encoder)
    }
}

/// Driver-declared custom proxy options exposed through `Capabilities` so clients
/// adapt their proxy UI without branching on driver names (§7.2).
/// Heap-backed (8 bytes inline) to keep `Capabilities` compact on the stack.
public struct CustomProxyCapabilities: Codable, Sendable, Equatable {
    private final class Storage: Codable, Sendable, Equatable {
        let wireAPIs: [String]
        let tierModelKeys: [String]
        let supportsCustomHeaders: Bool
        let authStyles: [ProxyAuthStyle]

        init(wireAPIs: [String], tierModelKeys: [String], supportsCustomHeaders: Bool, authStyles: [ProxyAuthStyle]) {
            self.wireAPIs = wireAPIs
            self.tierModelKeys = tierModelKeys
            self.supportsCustomHeaders = supportsCustomHeaders
            self.authStyles = authStyles
        }

        static func == (lhs: Storage, rhs: Storage) -> Bool {
            if lhs === rhs { return true }
            return lhs.wireAPIs == rhs.wireAPIs
                && lhs.tierModelKeys == rhs.tierModelKeys
                && lhs.supportsCustomHeaders == rhs.supportsCustomHeaders
                && lhs.authStyles == rhs.authStyles
        }
    }

    private var storage: Storage

    public var wireAPIs: [String] {
        get { storage.wireAPIs }
        set { storage = Storage(wireAPIs: newValue, tierModelKeys: storage.tierModelKeys, supportsCustomHeaders: storage.supportsCustomHeaders, authStyles: storage.authStyles) }
    }
    public var tierModelKeys: [String] {
        get { storage.tierModelKeys }
        set { storage = Storage(wireAPIs: storage.wireAPIs, tierModelKeys: newValue, supportsCustomHeaders: storage.supportsCustomHeaders, authStyles: storage.authStyles) }
    }
    public var supportsCustomHeaders: Bool {
        get { storage.supportsCustomHeaders }
        set { storage = Storage(wireAPIs: storage.wireAPIs, tierModelKeys: storage.tierModelKeys, supportsCustomHeaders: newValue, authStyles: storage.authStyles) }
    }
    public var authStyles: [ProxyAuthStyle] {
        get { storage.authStyles }
        set { storage = Storage(wireAPIs: storage.wireAPIs, tierModelKeys: storage.tierModelKeys, supportsCustomHeaders: storage.supportsCustomHeaders, authStyles: newValue) }
    }

    public init(
        wireAPIs: [String] = [],
        tierModelKeys: [String] = [],
        supportsCustomHeaders: Bool = false,
        authStyles: [ProxyAuthStyle] = [.bearerToken, .none]
    ) {
        storage = Storage(
            wireAPIs: wireAPIs,
            tierModelKeys: tierModelKeys,
            supportsCustomHeaders: supportsCustomHeaders,
            authStyles: authStyles
        )
    }

    public init(from decoder: any Decoder) throws {
        storage = try Storage(from: decoder)
    }

    public func encode(to encoder: any Encoder) throws {
        try storage.encode(to: encoder)
    }
}
