import VeilEngine

/// Each driver registry owns its session pools. Returning nil from open
/// chooses the standard, dedicated stdio connection for this request.
struct ACPTransport: Sendable {
    struct Runtime: Sendable {
        var close: @Sendable (InstanceID) async -> Void = { _ in }
        let open: @Sendable (String, ACPProfile, SessionRequest) async throws -> (any ProviderSession)?
    }

    var startupRefresh: ACPStartup.Prepare?
    /// A dedicated CLI process can take session rules before ACP starts.
    var appendSystemPromptFlag: String?
    var retryMissingCommands = true
    var sharesSessionProcess = false
    var requiresSessionProbe = false
    var rollback = false
    var refreshCatalog: (@Sendable (String, HarvestContext) async throws -> Void)?
    var makeRuntime: (@Sendable () -> Runtime)?

    static let stdio = Self()
    static let kimiServer = Self(requiresSessionProbe: true, rollback: true, refreshCatalog: KimiTransport.refreshCatalog, makeRuntime: {
        Runtime { path, _, request in
            let transport = try await KimiTransport.launch(path, request: request)
            return try await KimiSession.open(transport, request: request)
        }
    })

    static let pooledAntigravity = Self(sharesSessionProcess: true, makeRuntime: {
        let pool = AppServerPool<AntigravityServer>()
        return Runtime(close: { await pool.close(instance: $0) }) { path, profile, request in
            guard profile.providerRelays.isEmpty,
                  request.installedVersion.map({ $0 >= AntigravityServer.minimumVersion }) ?? true else { return nil }
            // The server accumulates working directories and rules. Scope
            // reuse by workspace as well as instance and environment revision.
            let settings = AntigravityServer.launchSettings(for: request)
            do {
                let server = try await pool.server(instance: request.instanceID,
                                                   stamp: AppServerPool<AntigravityServer>.fileStamp(of: path),
                                                   revision: request.environmentRevision, settings: settings) {
                    try await AntigravityServer.launch(path: path, profile: profile, settings: settings, request: request)
                }
                return try await server.open(request)
            } catch is AntigravityServer.RequiresDedicatedProcess {
                // The installed binary and the last passive probe may differ.
                return nil
            }
        }
    })
}

protocol ACPSharedServer: Sendable {
    func detach(_ id: String)
}

extension AntigravityServer: ACPSharedServer {}
