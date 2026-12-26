import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders

extension HostContext {
    // MARK: Custom Proxy Configuration (No-Login Proxy Support)

    func detectLocalProxyConfig(
        _ request: VPProviderLocalProxyDetectRequest
    ) async throws -> VPProviderLocalProxyDetectResponse {
        let (_, _, driver) = try await resolveProxyTarget(instanceID: request.instanceID, allowWhileRunningSetup: true)
        guard let local = driver.detectLocalProxy(baseEnvironment: environment.current) else {
            return VPProviderLocalProxyDetectResponse.with { $0.detected = false }
        }
        let summary = local.summary(source: .localSync)
        return VPProviderLocalProxyDetectResponse.with {
            $0.detected = true
            $0.sourceKind = summary.detectedSource ?? ""
            $0.sourcePath = local.sourcePath ?? ""
            $0.baseURL = summary.baseURL
            $0.authStyle = VPMap.proxyAuthStyle(summary.authStyle)
            $0.wireApi = summary.wireAPI ?? ""
            $0.defaultModel = summary.defaultModel ?? ""
            $0.modelIds = summary.modelIDs
            $0.tierModels = summary.tierModels
            $0.headerNames = summary.headerNames
            $0.hasSecret_p = summary.hasSecret
        }
    }

    func putProviderProxyConfig(
        _ request: VPProviderProxyConfigPutRequest,
        commandID: String,
        origin: Origin
    ) async throws -> VPProviderUpdateResponse {
        let (id, record, driver) = try await resolveProxyTarget(instanceID: request.instanceID, allowWhileRunningSetup: false)
        guard let source = VPMap.proxyConfigSource(request.source) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "source"])
        }

        let summary: ProxyConfigSummary
        switch source {
        case .localSync:
            guard let local = driver.detectLocalProxy(baseEnvironment: environment.current) else {
                throw DomainError(VPErrorCode.providerProxyConfigMissing, ["driver": record.driver])
            }
            try await library.setProxyConfig(CustomProxyConfig(source: .localSync), secret: nil, headers: [:], for: id)
            summary = local.summary(source: .localSync)

        case .manual:
            let normalizedBaseURL = try CustomProxyValidation.normalizeBaseURL(request.baseURL)
            let authStyle = VPMap.proxyAuthStyle(request.authStyle)
            let existing = await library.proxyConfig(for: id)
            let sameBaseURL = (existing?.source == .manual && existing?.baseURL == normalizedBaseURL)
            let localForImport = request.importFromLocal ? driver.detectLocalProxy(baseEnvironment: environment.current) : nil

            let resolvedSecret: String?
            let rawSecret = request.secret.trimmingCharacters(in: .whitespacesAndNewlines)
            if authStyle == .none || request.clearSecret_p {
                resolvedSecret = nil
            } else if !rawSecret.isEmpty {
                resolvedSecret = try CustomProxyValidation.validateSecret(rawSecret)
            } else if let imported = localForImport?.secret, !imported.isEmpty {
                resolvedSecret = imported
            } else if sameBaseURL {
                resolvedSecret = await library.proxySecret(for: id)
            } else {
                resolvedSecret = nil
            }

            let resolvedHeaders: [String: String]
            if request.clearHeaders_p {
                resolvedHeaders = [:]
            } else if !request.customHeaders.isEmpty {
                resolvedHeaders = try CustomProxyValidation.validateHeaders(request.customHeaders)
            } else if let imported = localForImport?.customHeaders, !imported.isEmpty {
                resolvedHeaders = imported
            } else if sameBaseURL {
                resolvedHeaders = await library.proxyHeaders(for: id)
            } else {
                resolvedHeaders = [:]
            }

            let rawConfig = CustomProxyConfig(
                source: .manual,
                baseURL: normalizedBaseURL,
                authStyle: authStyle,
                wireAPI: request.wireApi.isEmpty ? nil : request.wireApi,
                defaultModel: request.defaultModel.isEmpty ? nil : request.defaultModel,
                modelIDs: request.modelIds,
                tierModels: request.tierModels,
                headerNames: resolvedHeaders.keys.sorted()
            )
            let validated = try driver.validateCustomProxy(rawConfig, secret: resolvedSecret, headers: resolvedHeaders)
            try await library.setProxyConfig(validated, secret: resolvedSecret, headers: resolvedHeaders, for: id)
            summary = ProxyConfigSummary(
                source: .manual,
                detectedSource: nil,
                baseURL: validated.baseURL,
                authStyle: validated.authStyle,
                wireAPI: validated.wireAPI,
                defaultModel: validated.defaultModel,
                modelIDs: validated.modelIDs,
                tierModels: validated.tierModels,
                headerNames: resolvedHeaders.keys.sorted(),
                hasSecret: validated.authStyle != .none && (resolvedSecret?.isEmpty == false)
            )
        }

        _ = try await submit(
            .setInstanceAuthMode(id: id, authMode: .customProxy, cloudProvider: nil, proxyConfig: summary),
            commandID: commandID,
            origin: origin
        )
        return try await finishProxyConfigMutation(id: id, driver: driver)
    }

    func deleteProviderProxyConfig(
        _ request: VPProviderProxyConfigDeleteRequest,
        commandID: String,
        origin: Origin
    ) async throws -> VPProviderUpdateResponse {
        let (id, _, driver) = try await resolveProxyTarget(instanceID: request.instanceID, allowWhileRunningSetup: false)
        try await library.removeProxyConfig(for: id, driver: driver)
        _ = try await submit(
            .setInstanceAuthMode(id: id, authMode: .vendorCLI, cloudProvider: nil, proxyConfig: nil),
            commandID: commandID,
            origin: origin
        )
        return try await finishProxyConfigMutation(id: id, driver: driver)
    }

    private func resolveProxyTarget(
        instanceID rawID: String,
        allowWhileRunningSetup: Bool
    ) async throws -> (InstanceID, InstanceRecord, any ProviderDriver) {
        let id: InstanceID = try Self.id(rawID, "instance_id")
        guard let record = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        guard let driver = drivers[record.driver],
              !driver.descriptor.isPlaceholder,
              !driver.descriptor.isSynthetic,
              driver.descriptor.customProxy != nil else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        if !allowWhileRunningSetup, await setup.isRunning(id) {
            throw DomainError(VPErrorCode.setupAlreadyRunning, ["instance": id.rawValue])
        }
        return (id, record, driver)
    }

    private func finishProxyConfigMutation(id: InstanceID, driver: any ProviderDriver) async throws -> VPProviderUpdateResponse {
        let revision = try await library.invalidate(id)
        try await processor.submit(.environmentRevisions([id: revision]))
        await driver.closeInstance(id)
        try? await probe(only: id)
        if driver.descriptor.supportsCatalogHarvest,
           let current = await processor.read({ $0.instances[id] }),
           current.state.isRunnable {
            try? await harvester.refresh(id)
        }
        guard let updated = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        return VPProviderUpdateResponse.with { $0.provider = VPMap.instance(updated) }
    }
}
