import Foundation
import VeilEngine
import VeilProtocol

extension VPMap {
    static func proxyConfigSource(_ value: ProxyConfigSource) -> VPProxyConfigSource {
        switch value {
        case .localSync: .localSync
        case .manual: .manual
        }
    }

    static func proxyConfigSource(_ value: VPProxyConfigSource) -> ProxyConfigSource? {
        switch value {
        case .localSync: .localSync
        case .manual: .manual
        default: nil
        }
    }

    static func proxyAuthStyle(_ value: ProxyAuthStyle) -> VPProxyAuthStyle {
        switch value {
        case .none: .none
        case .bearerToken: .bearerToken
        case .apiKey: .apiKey
        }
    }

    static func proxyAuthStyle(_ value: VPProxyAuthStyle) -> ProxyAuthStyle {
        switch value {
        case .none, .unspecified: .none
        case .bearerToken: .bearerToken
        case .apiKey: .apiKey
        case .UNRECOGNIZED: .none
        }
    }

    static func proxyConfig(_ value: ProxyConfigSummary) -> VPProxyConfigSummary {
        .with {
            $0.source = proxyConfigSource(value.source)
            $0.detectedSource = value.detectedSource ?? ""
            $0.baseURL = value.baseURL
            $0.authStyle = proxyAuthStyle(value.authStyle)
            $0.hasSecret_p = value.hasSecret
            $0.wireApi = value.wireAPI ?? ""
            $0.defaultModel = value.defaultModel ?? ""
            $0.modelIds = value.modelIDs
            $0.tierModels = value.tierModels
            $0.headerNames = value.headerNames
        }
    }

    static func applyCustomProxyCapabilities(_ proxy: CustomProxyCapabilities?, to target: inout VPCapabilities) {
        guard let proxy else { return }
        target.supportsCustomProxy = true
        target.proxyWireApis = proxy.wireAPIs
        target.proxyTierModelKeys = proxy.tierModelKeys
        target.proxySupportsCustomHeaders = proxy.supportsCustomHeaders
        target.proxyAuthStyles = proxy.authStyles.map(proxyAuthStyle)
    }
}
