import Foundation
import VeilEngine
import VeilProviders
import VeilProtocol

extension HostContext {
    /// Plan quota and/or prepaid balance of one configured model provider inside a
    /// harness instance. Never exposes the API key itself; returns an empty payload
    /// when there is no key or no matching Plan so the client can hide the card.
    func accountModelProviderUsage(instanceID: InstanceID, modelProviderID: String) async throws -> VPProviderUsageResponse {
        guard let record = await processor.read({ $0.instances[instanceID] }) else {
            throw DomainError(VPErrorCode.providerNotFound)
        }
        guard record.state.isRunnable else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }

        let env = (try? await library.variables(record)) ?? [:]
        var customBaseURL: String?
        var customVariable: String?
        if let json = env[PiCustomProvider.catalogVariable], !json.isEmpty,
           let providers = try? JSONDecoder().decode([PiCustomProvider].self, from: Data(json.utf8)),
           let match = providers.first(where: { $0.id == modelProviderID }) {
            customBaseURL = match.config.baseURL
            customVariable = match.variable
        } else if let option = record.capabilities.modelProviders.first(where: { $0.id == modelProviderID }), option.custom != nil {
            customBaseURL = option.custom?.baseURL
        }

        let kind: ModelProviderQuotaKind?
        var keys: [String] = []
        func appendKey(_ raw: String?) {
            let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !key.isEmpty && !keys.contains(key) { keys.append(key) }
        }

        if let customBaseURL {
            kind = ModelProviderQuotaKind(baseURL: customBaseURL)
            if let customVariable { appendKey(env[customVariable]) }
        } else if let builtIn = ModelProviderQuotaKind(builtInProviderID: modelProviderID) {
            kind = builtIn
            keys = ModelProviderQuota.builtInKeys(kind: builtIn, environment: env)
        } else {
            kind = nil
        }

        guard let resolvedKind = kind else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
        }
        guard !keys.isEmpty else {
            return .with { $0.checkedAtMs = VPMap.millis(Date()) }
        }

        var sawAuthFailure = false
        var hadNonAuthResult = false
        for key in keys {
            do {
                if let account = try await ModelProviderQuota.fetch(kind: resolvedKind, apiKey: key) {
                    return .with {
                        $0.account = VPMap.account(account)
                        $0.checkedAtMs = VPMap.millis(Date())
                    }
                }
                hadNonAuthResult = true
            } catch let failure as ProviderFailure where failure.error.code == VPErrorCode.providerNotLoggedIn {
                sawAuthFailure = true
            } catch {
                throw DomainError(VPErrorCode.providerUsageNetwork, ["driver": record.driver])
            }
        }
        if sawAuthFailure && !hadNonAuthResult {
            throw DomainError(VPErrorCode.providerNotLoggedIn, ["driver": record.driver])
        }
        return .with { $0.checkedAtMs = VPMap.millis(Date()) }
    }
}
