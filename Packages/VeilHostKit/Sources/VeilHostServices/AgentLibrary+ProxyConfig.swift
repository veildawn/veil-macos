import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders

extension AgentLibrary {
    private func proxySecretKey(for id: InstanceID) -> String { "\(id.rawValue)/proxy_secret" }
    private func proxyHeadersKey(for id: InstanceID) -> String { "\(id.rawValue)/proxy_headers" }

    func proxyConfig(for id: InstanceID) -> CustomProxyConfig? {
        state.proxyConfigs?[id.rawValue]
    }

    func proxySecret(for id: InstanceID) -> String? {
        guard let raw = try? apiKeys.get(proxySecretKey(for: id)), !raw.isEmpty else { return nil }
        return raw
    }

    func proxyHeaders(for id: InstanceID) -> [String: String] {
        guard let raw = try? apiKeys.get(proxyHeadersKey(for: id)),
              !raw.isEmpty,
              let decoded = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)) else {
            return [:]
        }
        return decoded
    }

    func setProxyConfig(
        _ config: CustomProxyConfig,
        secret: String?,
        headers: [String: String],
        for id: InstanceID
    ) throws {
        var next = state
        var configs = next.proxyConfigs ?? [:]
        configs[id.rawValue] = config
        next.proxyConfigs = configs

        let secretKey = proxySecretKey(for: id)
        let headersKey = proxyHeadersKey(for: id)
        let previousSecret = try? apiKeys.get(secretKey)
        let previousHeaders = try? apiKeys.get(headersKey)

        if let secret, !secret.isEmpty {
            try apiKeys.set(secretKey, value: secret)
        } else {
            try? apiKeys.delete(secretKey)
        }
        if !headers.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let encoded = try encoder.encode(headers)
            guard let json = String(data: encoded, encoding: .utf8) else {
                throw DomainError(VPErrorCode.hostInternal)
            }
            try apiKeys.set(headersKey, value: json)
        } else {
            try? apiKeys.delete(headersKey)
        }

        do {
            try commit(next)
        } catch {
            if let previousSecret { try? apiKeys.set(secretKey, value: previousSecret) } else { try? apiKeys.delete(secretKey) }
            if let previousHeaders { try? apiKeys.set(headersKey, value: previousHeaders) } else { try? apiKeys.delete(headersKey) }
            throw error
        }
    }

    func removeProxyConfig(for id: InstanceID, driver: (any ProviderDriver)?) throws {
        var next = state
        next.proxyConfigs?.removeValue(forKey: id.rawValue)
        try commit(next)
        try? apiKeys.delete(proxySecretKey(for: id))
        try? apiKeys.delete(proxyHeadersKey(for: id))
        driver?.cleanupCustomProxy(isolatedHome: environment.home(id))
    }

    func applyProxyConfig(for record: InstanceRecord, into env: inout [String: String]) throws {
        guard let driver = drivers[record.driver], driver.descriptor.customProxy != nil else { return }
        let saved = state.proxyConfigs?[record.id.rawValue]
        let config: CustomProxyConfig
        if let saved {
            config = saved
        } else if record.proxyConfig?.source == .localSync {
            config = CustomProxyConfig(source: .localSync)
        } else {
            throw DomainError(VPErrorCode.providerProxyConfigMissing, ["driver": record.driver])
        }
        let secret = config.source == .manual ? proxySecret(for: record.id) : nil
        let headers = config.source == .manual ? proxyHeaders(for: record.id) : [:]
        _ = try driver.applyCustomProxy(
            config,
            secret: secret,
            headers: headers,
            baseEnvironment: environment.base(),
            isolatedHome: environment.home(record.id),
            into: &env
        )
    }

    func resolvedProxySummary(for record: InstanceRecord) -> ProxyConfigSummary? {
        guard record.authMode == .customProxy,
              let driver = drivers[record.driver],
              driver.descriptor.customProxy != nil else {
            return nil
        }
        let config = state.proxyConfigs?[record.id.rawValue]
            ?? (record.proxyConfig?.source == .localSync ? CustomProxyConfig(source: .localSync) : nil)
        guard let config else { return record.proxyConfig }
        switch config.source {
        case .localSync:
            if let local = driver.detectLocalProxy(baseEnvironment: environment.base()) {
                return local.summary(source: .localSync)
            }
            return ProxyConfigSummary(source: .localSync, baseURL: "")
        case .manual:
            let hasSecret = config.authStyle != .none && (proxySecret(for: record.id)?.isEmpty == false)
            let headers = proxyHeaders(for: record.id)
            return ProxyConfigSummary(
                source: .manual,
                detectedSource: nil,
                baseURL: config.baseURL,
                authStyle: config.authStyle,
                wireAPI: config.wireAPI,
                defaultModel: config.defaultModel,
                modelIDs: config.modelIDs,
                tierModels: config.tierModels,
                headerNames: headers.keys.sorted(),
                hasSecret: hasSecret
            )
        }
    }
}
