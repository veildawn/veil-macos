import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Custom proxy detection banner and active proxy summary card for `AgentAccountInspector`.
extension AgentAccountInspector {
    var proxyDetectTaskID: String {
        "\(provider.id):\(provider.state.rawValue):\(provider.authMode.rawValue):\(host.connection == .connected)"
    }

    func refreshLocalProxyDetection() async {
        guard host.connection == .connected,
              provider.capabilities.supportsCustomProxy,
              provider.state == .notLoggedIn || provider.authMode == .customProxy || provider.error.code == VPErrorCode.providerProxyConfigMissing else {
            return
        }
        if let result = try? await host.detectLocalProxyConfig(instance: provider.id) {
            detectedLocalProxy = result
        }
    }

    @ViewBuilder var localProxyDetectedBanner: some View {
        if provider.capabilities.supportsCustomProxy, let detected = detectedLocalProxy, detected.detected {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .foregroundStyle(VeilTheme.accent)
                    Text(detected.sourceKind == "magpie" ? "agents.proxy.detected.magpie_title" : "agents.proxy.detected.title")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if detected.sourceKind == "magpie" {
                        Text("agents.proxy.badge.magpie")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(VeilTheme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 1.5)
                            .background(VeilTheme.accent.opacity(0.14), in: Capsule())
                    }
                    Spacer(minLength: 0)
                }

                Text("agents.proxy.detected.body")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                FlowWrap(spacing: 8) {
                    if !detected.baseURL.isEmpty {
                        proxyInfoPill(detected.baseURL, monospaced: true)
                    }
                    if !detected.defaultModel.isEmpty {
                        proxyInfoPill(detected.defaultModel, monospaced: true)
                    }
                    if !detected.modelIds.isEmpty {
                        proxyInfoPill(String(localized: "agents.models \(detected.modelIds.count)"), monospaced: false)
                    }
                }

                if let proxyActionError {
                    Text(verbatim: proxyActionError)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }

                FlowWrap(spacing: 8) {
                    Button {
                        enableDetectedLocalProxy()
                    } label: {
                        HStack(spacing: 6) {
                            if enablingLocalProxy { ProgressView().controlSize(.mini) }
                            Text(enablingLocalProxy ? "agents.proxy.detected.enabling" : "agents.proxy.detected.enable")
                        }
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(enablingLocalProxy || host.connection != .connected)

                    Button("agents.proxy.configure") {
                        showProxyConfigSheet = true
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(enablingLocalProxy || host.connection != .connected)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VeilTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.accent.opacity(0.28)))
        }
    }

    var proxyAuthSection: some View {
        agentSectionCard {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("agents.proxy.section")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        if provider.authMode == .customProxy, provider.hasProxyConfig {
                            Text(proxyModeBadgeKey(provider.proxyConfig))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(VeilTheme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(VeilTheme.accent.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(proxyModeDescriptionKey)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    if provider.authMode == .customProxy, provider.hasProxyConfig, !provider.proxyConfig.baseURL.isEmpty {
                        Text(verbatim: provider.proxyConfig.baseURL)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(provider.proxyConfig.baseURL)
                    }
                }
                Spacer(minLength: 12)
                Button(provider.authMode == .customProxy ? "agents.proxy.manage" : "agents.proxy.use") {
                    showProxyConfigSheet = true
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(host.connection != .connected)
            }
        }
    }

    var apiKeyModeDescriptionKey: LocalizedStringKey {
        switch provider.authMode {
        case .apiKey: "agents.apikey.mode.apikey"
        case .customProxy: "agents.apikey.mode.proxy"
        case .cloudProvider: "agents.apikey.mode.cloud"
        default: "agents.apikey.mode.vendor"
        }
    }

    private var proxyModeDescriptionKey: LocalizedStringKey {
        guard provider.authMode == .customProxy else { return "agents.proxy.mode.inactive" }
        return provider.proxyConfig.source == .localSync ? "agents.proxy.mode.local_sync" : "agents.proxy.mode.manual"
    }

    private func proxyModeBadgeKey(_ config: VPProxyConfigSummary) -> LocalizedStringKey {
        if config.source == .localSync {
            return config.detectedSource == "magpie" ? "agents.proxy.badge.magpie" : "agents.proxy.badge.local_sync"
        }
        return "agents.proxy.badge.manual"
    }

    private func proxyInfoPill(_ text: String, monospaced: Bool) -> some View {
        Text(verbatim: text)
            .font(monospaced ? .system(size: 11, design: .monospaced) : .system(size: 11, weight: .medium))
            .foregroundStyle(VeilTheme.secondaryText)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(VeilTheme.background, in: Capsule())
            .overlay(Capsule().strokeBorder(VeilTheme.border))
    }

    func enableDetectedLocalProxy() {
        guard !enablingLocalProxy, host.connection == .connected else { return }
        enablingLocalProxy = true
        proxyActionError = nil
        let payload = VPProviderProxyConfigPutRequest.with {
            $0.instanceID = provider.id
            $0.source = .localSync
        }
        Task {
            defer { enablingLocalProxy = false }
            do {
                _ = try await host.setProviderProxyConfig(payload)
            } catch let error as VPRemoteError {
                proxyActionError = ErrorText.describe(error.error)
            } catch {
                proxyActionError = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}
