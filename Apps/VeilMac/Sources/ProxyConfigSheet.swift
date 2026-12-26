import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Capability-driven custom proxy configuration sheet supporting both
/// read-only local CLI config synchronization (e.g. Magpie) and manual proxies.
struct ProxyConfigSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    var initialDetection: VPProviderLocalProxyDetectResponse? = nil

    struct HeaderEntry: Identifiable, Equatable {
        let id = UUID()
        var name: String
        var value: String
    }

    @State private var source: VPProxyConfigSource = .localSync
    @State private var detection: VPProviderLocalProxyDetectResponse?
    @State private var detecting = false

    @State private var baseURL = ""
    @State private var authStyle: VPProxyAuthStyle = .bearerToken
    @State private var secret = ""
    @State private var clearSecret = false
    @State private var wireAPI = ""
    @State private var defaultModel = ""
    @State private var extraModelsText = ""
    @State private var customHeaders: [HeaderEntry] = []
    @State private var clearHeaders = false
    @State private var tierModels: [String: String] = [:]
    @State private var importFromLocal = false
    @State private var headersExpanded = false
    @State private var tiersExpanded = false

    @State private var saving = false
    @State private var errorText: String?
    @State private var didInitialize = false

    private var live: VPProviderInstance { host.shell.providers[provider.id] ?? provider }
    private var supportedAuthStyles: [VPProxyAuthStyle] {
        let styles = live.capabilities.proxyAuthStyles
        return styles.isEmpty ? [.bearerToken, .none] : styles
    }
    private var supportedWireAPIs: [String] { live.capabilities.proxyWireApis }
    private var tierKeys: [String] { live.capabilities.proxyTierModelKeys }
    private var supportsCustomHeaders: Bool { live.capabilities.proxySupportsCustomHeaders }
    private var hasSavedSecret: Bool {
        live.authMode == .customProxy && live.hasProxyConfig && live.proxyConfig.source == .manual && live.proxyConfig.hasSecret_p
    }
    private var savedHeaderNames: [String] {
        guard live.authMode == .customProxy, live.hasProxyConfig, live.proxyConfig.source == .manual else { return [] }
        return live.proxyConfig.headerNames
    }

    private var canSave: Bool {
        switch source {
        case .localSync:
            return detection?.detected == true
        case .manual:
            return !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sheetHeader

            Picker("agents.proxy.source", selection: $source) {
                Text("agents.proxy.source.local_sync").tag(VPProxyConfigSource.localSync)
                Text("agents.proxy.source.manual").tag(VPProxyConfigSource.manual)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity)

            if source == .localSync {
                localSyncBody
            } else {
                ScrollView {
                    manualBody
                        .padding(.vertical, 2)
                }
                .frame(minHeight: 360, maxHeight: 460)
            }

            if let errorText {
                Text(verbatim: errorText)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            footerButtons
        }
        .padding(22)
        .frame(width: 520)
        .onAppear { initializeIfNeeded() }
        .task(id: live.id) {
            if detection == nil {
                await refreshDetection()
            }
        }
    }

    private var sheetHeader: some View {
        HStack(spacing: 12) {
            AgentTile(live.driver, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text("agents.proxy.sheet.title")
                    .font(.title3.weight(.semibold))
                Text(verbatim: VeilLabels.instance(live))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - Follow Local Config Tab

    private var localSyncBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            if detecting && detection == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("agents.proxy.local.redetect")
                        .font(.callout)
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if let detected = detection, detected.detected {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(VeilTheme.added)
                        Text(detected.sourceKind == "magpie" ? "agents.proxy.detected.magpie_title" : "agents.proxy.detected.title")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 4)
                        if detected.sourceKind == "magpie" {
                            badge(Text("agents.proxy.badge.magpie"), tint: VeilTheme.accent)
                        }
                        Button {
                            Task { await refreshDetection() }
                        } label: {
                            HStack(spacing: 4) {
                                if detecting { ProgressView().controlSize(.mini) }
                                else { Image(systemName: "arrow.clockwise") }
                                Text("agents.proxy.local.redetect")
                            }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(detecting || host.connection != .connected)
                    }

                    Divider()

                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                        summaryRow("agents.proxy.field.base_url", value: detected.baseURL, monospaced: true)
                        let secretStatus = detected.hasSecret_p
                            ? String(localized: "agents.proxy.secret.present")
                            : String(localized: "agents.proxy.secret.none")
                        let authValue = detected.authStyle != .none
                            ? "\(authStyleTitle(detected.authStyle)) · \(secretStatus)"
                            : authStyleTitle(detected.authStyle)
                        summaryRow("agents.proxy.field.auth_style", value: authValue)
                        if !detected.wireApi.isEmpty {
                            summaryRow("agents.proxy.field.wire_api", value: detected.wireApi, monospaced: true)
                        }
                        if !detected.defaultModel.isEmpty {
                            summaryRow("agents.proxy.field.default_model", value: detected.defaultModel, monospaced: true)
                        }
                        if !detected.modelIds.isEmpty {
                            summaryRow("agents.proxy.field.extra_models", value: String(localized: "agents.models \(detected.modelIds.count)"))
                        }
                        if !detected.headerNames.isEmpty {
                            summaryRow("agents.proxy.field.headers", value: detected.headerNames.joined(separator: ", "), monospaced: true)
                        }
                        if !detected.sourcePath.isEmpty {
                            let displayPath = (detected.sourcePath as NSString).abbreviatingWithTildeInPath
                            summaryRow("agents.proxy.field.source_file", value: displayPath, monospaced: true)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(VeilTheme.secondaryText)
                        Text("agents.proxy.local.not_detected.title")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Button {
                            Task { await refreshDetection() }
                        } label: {
                            HStack(spacing: 4) {
                                if detecting { ProgressView().controlSize(.mini) }
                                else { Image(systemName: "arrow.clockwise") }
                                Text("agents.proxy.local.redetect")
                            }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(detecting || host.connection != .connected)
                    }
                    Text("agents.proxy.local.not_detected.body")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            }

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(.top, 1)
                Text("agents.proxy.local.isolation_note")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 4)
        }
    }

    // MARK: - Manual Proxy Tab

    private var manualBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let detected = detection, detected.detected {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(detected.sourceKind == "magpie" ? "agents.proxy.detected.magpie_title" : "agents.proxy.detected.title")
                            .font(.system(size: 12, weight: .semibold))
                        Text(verbatim: detected.baseURL)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Button("agents.proxy.import_local") {
                        fillManualFromDetected(detected)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
                .padding(10)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
            }

            if importFromLocal {
                Text("agents.proxy.import_local.active")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Form {
                TextField("agents.proxy.field.base_url", text: $baseURL, prompt: Text("agents.proxy.field.base_url.placeholder"))

                if supportedAuthStyles.count > 1 {
                    Picker("agents.proxy.field.auth_style", selection: $authStyle) {
                        ForEach(supportedAuthStyles, id: \.self) { style in
                            Text(verbatim: authStyleTitle(style)).tag(style)
                        }
                    }
                }

                if authStyle != .none {
                    SecureField(
                        String(localized: "agents.proxy.field.secret"),
                        text: $secret,
                        prompt: secretPrompt
                    )
                    .disabled(clearSecret)

                    if hasSavedSecret {
                        Toggle("agents.proxy.field.secret.clear", isOn: $clearSecret)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12))
                    }
                }

                if supportedWireAPIs.count > 1 {
                    Picker("agents.proxy.field.wire_api", selection: $wireAPI) {
                        ForEach(supportedWireAPIs, id: \.self) { api in
                            Text(verbatim: api).tag(api)
                        }
                    }
                }

                TextField("agents.proxy.field.default_model", text: $defaultModel, prompt: Text("agents.proxy.field.default_model.placeholder"))

                LabeledContent("agents.proxy.field.extra_models") {
                    VStack(alignment: .leading, spacing: 4) {
                        TextEditor(text: $extraModelsText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(height: 68)
                            .padding(4)
                            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
                        Text("agents.proxy.field.extra_models.hint")
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                }
            }

            if supportsCustomHeaders {
                DisclosureGroup("agents.proxy.field.headers", isExpanded: $headersExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        if !savedHeaderNames.isEmpty {
                            Text("agents.proxy.field.headers.saved_note")
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(verbatim: savedHeaderNames.joined(separator: ", "))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(VeilTheme.tertiaryText)
                            Toggle("agents.proxy.field.headers.clear", isOn: $clearHeaders)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 12))
                        }
                        if !clearHeaders {
                            ForEach($customHeaders) { $entry in
                                HStack(spacing: 6) {
                                    TextField("agents.proxy.field.headers.name", text: $entry.name)
                                        .textFieldStyle(.roundedBorder)
                                    SecureField(String(localized: "agents.proxy.field.headers.value"), text: $entry.value)
                                        .textFieldStyle(.roundedBorder)
                                    Button {
                                        customHeaders.removeAll { $0.id == entry.id }
                                    } label: {
                                        Image(systemName: "minus.circle")
                                            .foregroundStyle(VeilTheme.secondaryText)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            Button("agents.proxy.field.headers.add") {
                                customHeaders.append(HeaderEntry(name: "", value: ""))
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }
                    .padding(.top, 6)
                }
            }

            if !tierKeys.isEmpty {
                DisclosureGroup("agents.proxy.field.tier_models", isExpanded: $tiersExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(tierKeys, id: \.self) { key in
                            HStack(spacing: 8) {
                                Text(verbatim: key)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .frame(width: 90, alignment: .leading)
                                TextField(
                                    text: Binding(
                                        get: { tierModels[key] ?? "" },
                                        set: { tierModels[key] = $0 }
                                    ),
                                    prompt: Text("agents.proxy.field.default_model.placeholder")
                                ) {
                                    Text(verbatim: key)
                                }
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                    .padding(.top, 6)
                }
            }
        }
    }

    private var footerButtons: some View {
        HStack {
            if live.authMode == .customProxy {
                Button("agents.proxy.remove", role: .destructive) { remove() }
                    .disabled(saving || host.connection != .connected)
            }
            Spacer()
            Button("setup.confirm.cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("agents.proxy.save") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || !canSave || host.connection != .connected)
        }
    }

    // MARK: - Helpers

    private var secretPrompt: Text? {
        if importFromLocal {
            return Text("agents.proxy.field.secret.import_placeholder")
        }
        if hasSavedSecret {
            return Text("agents.proxy.field.secret.saved_placeholder")
        }
        return nil
    }

    private func summaryRow(_ label: LocalizedStringKey, value: String, monospaced: Bool = false) -> some View {
        GridRow {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Text(verbatim: value)
                .font(monospaced ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(value)
        }
    }

    private func badge(_ title: Text, tint: Color) -> some View {
        title
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func authStyleTitle(_ style: VPProxyAuthStyle) -> String {
        switch style {
        case .bearerToken: String(localized: "agents.proxy.auth.bearer_token")
        case .apiKey: String(localized: "agents.proxy.auth.api_key")
        default: String(localized: "agents.proxy.auth.none")
        }
    }

    private func initializeIfNeeded() {
        guard !didInitialize else { return }
        didInitialize = true
        if detection == nil {
            detection = initialDetection
        }
        if live.authMode == .customProxy, live.hasProxyConfig {
            let cfg = live.proxyConfig
            source = cfg.source == .manual ? .manual : .localSync
            if cfg.source == .manual {
                baseURL = cfg.baseURL
                authStyle = supportedAuthStyles.contains(cfg.authStyle) ? cfg.authStyle : (supportedAuthStyles.first ?? .bearerToken)
                wireAPI = !cfg.wireApi.isEmpty ? cfg.wireApi : (supportedWireAPIs.first ?? "")
                defaultModel = cfg.defaultModel
                let extras = cfg.modelIds.filter { $0 != cfg.defaultModel }
                extraModelsText = extras.joined(separator: "\n")
                tierModels = cfg.tierModels
                if !cfg.headerNames.isEmpty { headersExpanded = true }
                if !cfg.tierModels.isEmpty { tiersExpanded = true }
            }
        } else {
            source = (initialDetection?.detected == true) ? .localSync : .localSync
            authStyle = supportedAuthStyles.first ?? .bearerToken
            wireAPI = supportedWireAPIs.first ?? ""
        }
    }

    private func fillManualFromDetected(_ detected: VPProviderLocalProxyDetectResponse) {
        baseURL = detected.baseURL
        authStyle = supportedAuthStyles.contains(detected.authStyle) ? detected.authStyle : (supportedAuthStyles.first ?? .bearerToken)
        if !detected.wireApi.isEmpty { wireAPI = detected.wireApi }
        defaultModel = detected.defaultModel
        let extras = detected.modelIds.filter { $0 != detected.defaultModel }
        extraModelsText = extras.joined(separator: "\n")
        tierModels = detected.tierModels
        if !detected.tierModels.isEmpty { tiersExpanded = true }
        importFromLocal = true
        clearSecret = false
        clearHeaders = false
    }

    private func parsedExtraModels() -> [String] {
        extraModelsText
            .split(whereSeparator: { $0.isNewline || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func refreshDetection() async {
        guard !detecting, host.connection == .connected else { return }
        detecting = true
        defer { detecting = false }
        if let result = try? await host.detectLocalProxyConfig(instance: live.id) {
            detection = result
            if live.authMode != .customProxy && !result.detected && baseURL.isEmpty {
                source = .manual
            }
        }
    }

    private func save() {
        guard !saving, canSave else { return }
        saving = true
        errorText = nil
        let payload = VPProviderProxyConfigPutRequest.with {
            $0.instanceID = live.id
            $0.source = source
            if source == .manual {
                $0.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                $0.authStyle = authStyle
                $0.secret = clearSecret ? "" : secret.trimmingCharacters(in: .whitespacesAndNewlines)
                $0.clearSecret_p = clearSecret
                $0.wireApi = wireAPI
                $0.defaultModel = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
                $0.modelIds = parsedExtraModels()
                var headersMap: [String: String] = [:]
                for entry in customHeaders {
                    let k = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let v = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !k.isEmpty && !v.isEmpty { headersMap[k] = v }
                }
                $0.customHeaders = headersMap
                $0.clearHeaders_p = clearHeaders
                $0.tierModels = tierModels.compactMapValues {
                    let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }
                $0.importFromLocal = importFromLocal
            }
        }
        Task {
            defer { saving = false }
            do {
                _ = try await host.setProviderProxyConfig(payload)
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }

    private func remove() {
        guard !saving else { return }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                _ = try await host.removeProviderProxyConfig(instance: live.id)
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}
