import Foundation
import VeilProtocol

public struct CustomModelProvider: Codable, Sendable, Equatable {
    /// The default route stays in the original fields for existing stores and drivers.
    public struct Route: Codable, Sendable, Equatable {
        public let api: String
        public let baseURL: String
        public let anthropicBearer: Bool

        public init(api: String, baseURL: String, anthropicBearer: Bool = false) {
            self.api = api
            self.baseURL = baseURL
            self.anthropicBearer = anthropicBearer
        }
    }

    public var displayName: String?
    public var baseURL: String
    public var api: String
    public var anthropicBearer: Bool
    public var alternateRoutes: [Route] = []
    /// Manual addresses are exhaustive. Never discover extra destinations on promotion.
    package var explicitEndpoints = false
    package var automaticRoutes = false
    package var routes: [Route] {
        [Route(api: api, baseURL: baseURL, anthropicBearer: anthropicBearer)] + alternateRoutes
    }
    package var apiBaseURLs: [String: String] {
        Dictionary(routes.map { ($0.api, $0.baseURL) }, uniquingKeysWith: { first, _ in first })
    }
    /// A successful protocol may use a different path from the one the user entered.
    package var discoveryBaseURL: String?
    package var connectionBaseURL: String { discoveryBaseURL ?? baseURL }
    public var manualModelIDs: [String]
    public var manualOnly: Bool = false
    public var skipCertificateVerification: Bool
    /// Catalog hints are scoped to this connection. Missing means unknown,
    /// an empty list means the catalog only advertises unsupported protocols.
    public var modelAPIs: [String: [String]] = [:]
    public var modelAPIOverrides: [String: String] = [:]

    package func apis(for model: String) -> [String]? {
        modelAPIOverrides[model].map { [$0] } ?? modelAPIs[model]
    }

    /// User-declared model parameters are independent of routing.
    public var models: [CustomModelSettings] = []

    public init(baseURL: String, api: String, manualModelIDs: [String], models: [CustomModelSettings] = [],
                skipCertificateVerification: Bool = false, displayName: String? = nil, anthropicBearer: Bool = false) {
        self.displayName = displayName
        self.baseURL = baseURL
        self.api = api
        self.anthropicBearer = anthropicBearer
        self.manualModelIDs = manualModelIDs
        self.skipCertificateVerification = skipCertificateVerification
        self.models = models
    }

    // Older setups predate display names, model overrides and certificate exceptions.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        displayName = try values.decodeIfPresent(String.self, forKey: .displayName)
        baseURL = try values.decode(String.self, forKey: .baseURL)
        api = try values.decode(String.self, forKey: .api)
        anthropicBearer = try values.decodeIfPresent(Bool.self, forKey: .anthropicBearer) ?? false
        alternateRoutes = try values.decodeIfPresent([Route].self, forKey: .alternateRoutes) ?? []
        explicitEndpoints = try values.decodeIfPresent(Bool.self, forKey: .explicitEndpoints) ?? false
        discoveryBaseURL = try values.decodeIfPresent(String.self, forKey: .discoveryBaseURL)
        // Earlier presets only recorded their verified subset. Reopen
        // OpenCode with its other same-product routes available on refresh.
        let original = discoveryBaseURL ?? baseURL
        let mayRestore = !explicitEndpoints
        automaticRoutes = try values.decodeIfPresent(Bool.self, forKey: .automaticRoutes) ?? (mayRestore &&
            AnthropicEndpoint.presets.contains { ($0.slug == "opencode" || $0.slug == "opencode-go") && $0.completions == original })
        manualModelIDs = try values.decode([String].self, forKey: .manualModelIDs)
        manualOnly = try values.decodeIfPresent(Bool.self, forKey: .manualOnly) ?? false
        modelAPIs = try values.decodeIfPresent([String: [String]].self, forKey: .modelAPIs) ?? [:]
        modelAPIOverrides = try values.decodeIfPresent([String: String].self, forKey: .modelAPIOverrides) ?? [:]
        skipCertificateVerification = try values.decodeIfPresent(Bool.self, forKey: .skipCertificateVerification) ?? false
        models = try values.decodeIfPresent([CustomModelSettings].self, forKey: .models) ?? []
    }
}

/// Declared capabilities of one model on a custom endpoint. Unset fields keep
/// the agent's defaults.
public struct CustomModelSettings: Codable, Sendable, Equatable {
    public static let levels = VPCustomModelSettings.agentLevels

    /// The id sent to the endpoint, without the provider prefix.
    public var id: String
    /// Offered levels in `levels` order. Empty means no reasoning effort.
    public var efforts: [String]
    /// Wire spelling per offered level; a level left out is sent by its name.
    public var effortValues: [String: String]
    /// Old saved configurations have no names and use localized agent defaults.
    public var effortNames: [String: String]?
    public var imageInput: Bool
    public var contextWindow: Int?
    public var maxOutputTokens: Int?

    public init(id: String, efforts: [String] = [], effortValues: [String: String] = [:],
                effortNames: [String: String] = [:], imageInput: Bool = false,
                contextWindow: Int? = nil, maxOutputTokens: Int? = nil) {
        self.id = id
        self.efforts = efforts
        self.effortValues = effortValues
        self.effortNames = effortNames.isEmpty ? nil : effortNames
        self.imageInput = imageInput
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
    }

    public var isDefault: Bool {
        efforts.isEmpty && !imageInput && contextWindow == nil && maxOutputTokens == nil
    }
}

public struct ModelProviderOption: Codable, Sendable, Equatable {
    public var id: String
    public var displayName: String
    public var accountLogin: Bool
    public var apiKeyEnvVar: String?
    public var custom: CustomModelProvider?
    public var isOfficial: Bool

    public init(id: String, displayName: String, accountLogin: Bool = false, apiKeyEnvVar: String? = nil,
                isOfficial: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.accountLogin = accountLogin
        self.apiKeyEnvVar = apiKeyEnvVar
        self.isOfficial = isOfficial
    }

    // Older saved provider options predate `isOfficial`.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        displayName = try values.decode(String.self, forKey: .displayName)
        accountLogin = try values.decodeIfPresent(Bool.self, forKey: .accountLogin) ?? false
        apiKeyEnvVar = try values.decodeIfPresent(String.self, forKey: .apiKeyEnvVar)
        custom = try values.decodeIfPresent(CustomModelProvider.self, forKey: .custom)
        isOfficial = try values.decodeIfPresent(Bool.self, forKey: .isOfficial) ?? false
    }
}
