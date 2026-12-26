import Foundation
import VeilProtocol

extension HostStore {
    func detectLocalProxyConfig(instance: String) async throws -> VPProviderLocalProxyDetectResponse {
        try await request(.providerLocalProxyDetect, VPProviderLocalProxyDetectRequest.with {
            $0.instanceID = instance
        })
    }

    func setProviderProxyConfig(_ payload: VPProviderProxyConfigPutRequest) async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerProxyConfigPut, payload)
        return response.provider
    }

    func removeProviderProxyConfig(instance: String) async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerProxyConfigDelete, VPProviderProxyConfigDeleteRequest.with {
            $0.instanceID = instance
        })
        return response.provider
    }
}
