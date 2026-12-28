import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

private struct PendingProviderLogin: Identifiable {
    let provider: VPProviderInstance
    let target: String
    let plan: VPSetupPlan
    var id: String { "\(provider.id)/\(target)" }
}

private struct KeySheetItem: Identifiable {
    let option: VPModelProviderOption
    var id: String { option.id }
}

/// Graphical configuration of upstream model providers inside one isolated
/// instance (e.g. Pi): subscription sign-in via official CLI or per-provider
/// API keys stored in Veil's Keychain.
struct ModelProvidersPanel: View {
    @Environment(HostStore.self) private var host
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.openSettings) private var openSettings
    let provider: VPProviderInstance
    var onAddAccount: (() -> Void)? = nil
    var onShowOutput: (() -> Void)? = nil
    let onSignIn: (VPProviderInstance, String, VPSetupPlan) -> Void

    @State private var searchQuery = ""
    @State private var keySheetOption: KeySheetItem?
    @State private var customSheet: KeySheetItem?
    @State private var sharedEditor: SharedProviderEditor?
    @State private var disconnectTarget: VPModelProviderOption?
    @State private var disconnectingID: String?
    @State private var planningTarget: String?
    @State private var actionError: String?
    @State private var showTerminalOutput = false
    @State private var addingExclusiveProvider = false

    private var live: VPProviderInstance { host.shell.providers[provider.id] ?? provider }
    private var setup: SetupStore { host.setupStore(for: provider.id) }
    private var environment: VPAgentEnvironment? {
        host.agentLibrary.catalog.environments.first { $0.instanceID == provider.id }
    }
    private var connectedCounts: [String: Int] { live.connectedModelProviders }
    private var busy: Bool {
        host.connection != .connected || setup.isRunning || disconnectingID != nil || planningTarget != nil
    }

    private var options: [VPModelProviderOption] { live.capabilities.modelProviders }

    private var shared: [VPSharedModelProvider] { host.agentLibrary.catalog.sharedProviders }

    private func linked(_ option: VPModelProviderOption) -> Bool {
        shared.contains { $0.option.id == option.id && $0.instanceIds.contains(live.id) }
    }

    private func manageShared() {
        navigation.requestedCategory = .models
        openSettings()
    }

    private func changeLink(_ action: VPSharedProviderChangeRequest.Action, id: String) {
        let revision = host.agentLibrary.catalog.revision
        disconnectingID = id
        actionError = nil
        Task {
            defer { disconnectingID = nil }
            do { try await host.changeSharedProvider(action, id: id, instance: provider.id, revision: revision) }
            catch { actionError = AgentLibraryModel.message(error) }
        }
    }

    private var connectedOptions: [VPModelProviderOption] {
        options.filter { $0.hasCustom || connectedCounts[$0.id, default: 0] > 0 }
    }

    private var subscriptionOptions: [VPModelProviderOption] {
        options.filter { connectedCounts[$0.id, default: 0] == 0 && $0.accountLogin }
    }

    private var availableKeys: [VPModelProviderOption] {
        options.filter { !$0.hasCustom && connectedCounts[$0.id, default: 0] == 0 && !$0.apiKeyEnvVar.isEmpty }
    }

    private var apiKeyOptions: [VPModelProviderOption] {
        let keys = availableKeys
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard keys.count > 1, !trimmed.isEmpty else { return keys }
        return keys.filter { option in
            option.displayName.localizedCaseInsensitiveContains(trimmed)
                || option.id.localizedCaseInsensitiveContains(trimmed)
                || option.apiKeyEnvVar.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if live.capabilities.bindingAPI == nil { isolationNotice }

            ForEach(shared.filter { $0.apiKeyMissing && $0.instanceIds.contains(live.id) }, id: \.option.id) { entry in
                HStack(spacing: 10) {
                    ModelProviderIcon(id: entry.option.id, size: 24)
                    Text(verbatim: entry.option.resolvedDisplayName)
                        .fontWeight(.medium)
                    Text("models.connection.key_missing")
                        .foregroundStyle(VeilTheme.warning)
                    Spacer(minLength: 4)
                    Button("providers.custom.keyPresetHint") {
                        sharedEditor = SharedProviderEditor(entry: entry, revision: host.agentLibrary.catalog.revision)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(busy)
                }
            }

            if let actionError {
                Text(verbatim: actionError)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let status = setup.providerBanner(for: live) {
                HStack(spacing: 10) {
                    if status.phase.active { ProgressView().controlSize(.small) }
                    status.title.font(.headline).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("login.details") {
                        if let onShowOutput { onShowOutput() } else { showTerminalOutput = true }
                    }
                }
                .padding(12)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            }

            if live.capabilities.bindingAPI != nil {
                exclusiveConnection
            } else {
                Divider()
                connectedSection
            }

            if !subscriptionOptions.isEmpty {
                Divider()
                subscriptionSection
            }

            if !availableKeys.isEmpty {
                Divider()
                apiKeySection
            }

            if live.capabilities.bindingAPI == nil, environment?.isolated == true, !live.executablePath.isEmpty {
                Divider()
                advancedFooter
            }
        }
        .task(id: host.connection) {
            if host.isConnected && !host.agentLibrary.loaded { await host.agentLibrary.load(host) }
        }
        .sheet(item: $keySheetOption) { item in
            ModelProviderKeySheet(provider: live, option: item.option)
                .environment(host)
        }
        .sheet(isPresented: $addingExclusiveProvider) {
            PiCustomProviderSheet(scope: .shared(revision: host.agentLibrary.catalog.revision),
                                  option: VPModelProviderOption(), requiredAPI: live.capabilities.bindingAPI).environment(host)
        }
        .sheet(item: $sharedEditor) { $0.environment(host) }
        .sheet(item: $customSheet) { item in
            PiCustomProviderSheet(scope: .instance(live), option: item.option)
                .environment(host)
        }
        .sheet(isPresented: $showTerminalOutput) {
            SetupOutputSheet(provider: live, setup: setup)
                .environment(host)
        }
        .confirmationDialog(
            Text("providers.panel.disconnect.title \(disconnectTarget?.displayName ?? "")"),
            isPresented: Binding(get: { disconnectTarget != nil }, set: { if !$0 { disconnectTarget = nil } }),
            titleVisibility: .visible
        ) {
            if let target = disconnectTarget {
                Button("providers.panel.disconnect", role: .destructive) {
                    disconnect(target)
                }
            }
            Button("setup.confirm.cancel", role: .cancel) { disconnectTarget = nil }
        } message: {
            if let target = disconnectTarget {
                Text("providers.panel.disconnect.message \(target.displayName)")
            }
        }
    }

    private var exclusiveConnection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let entry = shared.first(where: { $0.instanceIds.contains(live.id) }) {
                connectedRow(entry.option, modelCount: entry.modelIds.count)
            } else if live.state == .notLoggedIn {
                HStack {
                    Text("models.shared.title").font(.headline)
                    Spacer()
                    Menu("models.shared.link") {
                        ForEach(shared.filter { $0.option.custom.canLink(to: live.capabilities) && !$0.apiKeyMissing }, id: \.option.id) { entry in
                            Button(entry.option.resolvedDisplayName) { changeLink(.link, id: entry.option.id) }
                        }
                        Divider()
                        Button("providers.custom.add") { addingExclusiveProvider = true }
                        Button("settings.nav.models", action: manageShared)
                    }
                    .fixedSize()
                    .disabled(busy)
                }
                Text(live.capabilities.bindingHint)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10))
    }

    private var isolationNotice: some View {
        HStack(alignment: .center, spacing: 12) {
            Label {
                Text("providers.panel.isolation_note \(VeilLabels.driver(live.driver))")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "person.2.badge.key")
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 8)
            if let onAddAccount {
                Button("providers.panel.add_account \(VeilLabels.driver(live.driver))", action: onAddAccount)
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(host.connection != .connected)
            }
        }
    }

    private var connectedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(connectedOptions.isEmpty ? "providers.panel.title" : "providers.panel.connected")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer()
                if live.capabilities.supportsCustomModelProviders {
                    Menu("models.shared.link") {
                        ForEach(shared, id: \.option.id) { entry in
                            if entry.option.custom.canLink(to: live.capabilities), !entry.apiKeyMissing, !entry.instanceIds.contains(live.id), !options.contains(where: { $0.id == entry.option.id }) {
                                Button(entry.option.resolvedDisplayName) { changeLink(.link, id: entry.option.id) }
                            }
                        }
                        Divider()
                        Button("settings.nav.models", action: manageShared)
                    }
                    .fixedSize()
                    .disabled(busy)
                    Button {
                        actionError = nil
                        customSheet = KeySheetItem(option: VPModelProviderOption())
                    } label: {
                        Label("providers.custom.add", systemImage: "plus")
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(busy)
                }
            }

            if connectedOptions.isEmpty {
                Text(subscriptionOptions.isEmpty && live.capabilities.supportsCustomModelProviders
                     ? "providers.panel.empty_key_or_custom" : "providers.panel.empty_connected_hint")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(connectedOptions.enumerated()), id: \.element.id) { index, option in
                        if index > 0 { Divider() }
                        connectedRow(option, modelCount: connectedCounts[option.id, default: 0])
                        if let entry = shared.first(where: {
                            $0.option.id == option.id && $0.instanceIds.contains(live.id)
                        }) {
                            ProviderModelsList(scope: .shared(revision: host.agentLibrary.catalog.revision),
                                               option: entry.option, ids: entry.modelIds)
                                .disabled(busy)
                                .padding(.bottom, 10)
                        } else if option.hasCustom {
                            let ids = live.models.filter { $0.providerID == option.id }
                                .compactMap { VPModelInfo.upstreamID($0.id, provider: option.id) }
                            ProviderModelsList(scope: .instance(live), option: option, ids: ids)
                                .disabled(busy)
                                .padding(.bottom, 10)
                        }
                    }
                }
            }
        }
    }

    private func connectedRow(_ option: VPModelProviderOption, modelCount: Int) -> some View {
        HStack(spacing: 12) {
            ModelProviderIcon(id: option.id, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: option.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(linked(option) ? "models.shared.badge" : methodTitle(for: option))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(VeilTheme.added)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(VeilTheme.added.opacity(0.12), in: Capsule())
                }
                Text("providers.panel.connected_models \(modelCount)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .monospacedDigit()
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if linked(option) {
                    Button("settings.nav.models", action: manageShared)
                    Button("models.shared.unlink") { changeLink(.unlink, id: option.id) }
                        .disabled(busy)
                } else {
                    if option.hasCustom {
                        Button("providers.custom.edit") {
                            actionError = nil
                            customSheet = KeySheetItem(option: option)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(busy)
                    } else if !option.apiKeyEnvVar.isEmpty {
                        Button("providers.panel.change_key") {
                            actionError = nil
                            keySheetOption = KeySheetItem(option: option)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(busy)
                    }
                    Button("providers.panel.disconnect", role: .destructive) {
                        actionError = nil
                        disconnectTarget = option
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(busy)
                }
            }
        }
        .padding(.vertical, 10)
    }

    private var subscriptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("providers.panel.subscription_section")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            VStack(spacing: 0) {
                ForEach(Array(subscriptionOptions.enumerated()), id: \.element.id) { index, option in
                    if index > 0 { Divider() }
                    HStack(spacing: 12) {
                        ModelProviderIcon(id: option.id, size: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: option.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            if let targetLabel = live.capabilities.accountLoginTargets[option.id],
                               targetLabel != option.displayName {
                                Text(verbatim: targetLabel)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("providers.panel.sign_in") {
                            startSignIn(option.id)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(busy)
                    }
                    .padding(.vertical, 9)
                }
            }
        }
    }

    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("providers.panel.apikey_section")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 8)
                if availableKeys.count > 1 {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.tertiaryText)
                        TextField("providers.panel.apikey_search", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(width: 210)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }

            if apiKeyOptions.isEmpty {
                Text("providers.panel.no_matches")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(apiKeyOptions.enumerated()), id: \.element.id) { index, option in
                        if index > 0 { Divider() }
                        apiKeyRow(option)
                    }
                }
            }
        }
    }

    private func apiKeyRow(_ option: VPModelProviderOption) -> some View {
        HStack(spacing: 12) {
            ModelProviderIcon(id: option.id, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: option.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(verbatim: option.apiKeyEnvVar)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(VeilTheme.surface, in: Capsule())
                }
                if option.id == "google" {
                    Text("providers.panel.google_key_note \(VeilLabels.driver(live.driver))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            Spacer(minLength: 8)
            Button("providers.panel.add_key") {
                actionError = nil
                keySheetOption = KeySheetItem(option: option)
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(busy)
        }
        .padding(.vertical, 9)
    }

    private var advancedFooter: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("providers.panel.advanced_terminal \(VeilLabels.driver(live.driver))")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("providers.panel.advanced_terminal_hint")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 8)
            Button("library.configure") {
                actionError = nil
                Task {
                    if !setup.isRunning {
                        await host.startSetup(instance: live.id, action: .configure)
                    }
                    if let onShowOutput {
                        onShowOutput()
                    } else {
                        showTerminalOutput = true
                    }
                }
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(busy)
        }
    }

    private func methodTitle(for option: VPModelProviderOption) -> LocalizedStringKey {
        if option.hasCustom { return "providers.custom.kind" }
        return switch (option.accountLogin, !option.apiKeyEnvVar.isEmpty) {
        case (true, false): "providers.panel.method.subscription"
        case (false, true): "providers.panel.method.apikey"
        default: "providers.panel.method.connected"
        }
    }

    private func startSignIn(_ target: String) {
        guard !busy else { return }
        actionError = nil
        planningTarget = target
        Task {
            defer { planningTarget = nil }
            guard let plan = await host.setupPlan(instance: live.id, loginTarget: target),
                  plan.action == .login else {
                actionError = String(localized: "login.targetFailed \(live.loginTargetName(target))") + " · " + String(localized: "login.noPlan")
                return
            }
            onSignIn(live, target, plan)
        }
    }

    private func disconnect(_ option: VPModelProviderOption) {
        guard !busy else { return }
        disconnectTarget = nil
        disconnectingID = option.id
        actionError = nil
        Task {
            defer { disconnectingID = nil }
            do {
                _ = try await host.removeProviderAPIKey(instance: live.id, modelProvider: option.id)
            } catch let error as VPRemoteError {
                actionError = ErrorText.describe(error.error)
            } catch {
                actionError = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}

struct ModelProvidersSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance

    @State private var pendingLogin: PendingProviderLogin?
    @State private var showAddAccount = false
    @State private var activeProviderID: String?

    private var live: VPProviderInstance { host.shell.providers[activeProviderID ?? provider.id] ?? provider }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AgentTile(live.driver, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("providers.panel.title")
                        .font(.title3.weight(.semibold))
                    Text(verbatim: VeilLabels.instance(live))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("agents.done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

            Divider()

            ScrollView {
                ModelProvidersPanel(
                    provider: live,
                    onAddAccount: { showAddAccount = true }
                ) { targetProvider, target, plan in
                    pendingLogin = PendingProviderLogin(provider: targetProvider, target: target, plan: plan)
                }
                .padding(.vertical, 2)
            }
        }
        .padding(22)
        .frame(width: 640, height: 600)
        .sheet(item: $pendingLogin) { item in
            AccountLoginSheet(provider: item.provider, target: item.target, plan: item.plan)
                .environment(host)
        }
        .sheet(isPresented: $showAddAccount) {
            AddAccountSheet(initialDriver: live.driver) { created in
                activeProviderID = created.id
            }
            .environment(host)
        }
        .onExitCommand { dismiss() }
    }
}

struct ModelProviderKeySheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    let option: VPModelProviderOption

    @State private var apiKey = ""
    @State private var saving = false
    @State private var result: LoginProgress?
    @State private var failure: String?

    private var live: VPProviderInstance { host.shell.providers[provider.id] ?? provider }
    private var trimmed: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AgentTile(live.driver, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("providers.key_sheet.title \(option.displayName)")
                        .font(.title3.weight(.semibold))
                    Text(verbatim: VeilLabels.instance(live))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if let phase = saving ? LoginProgress.verifying : result {
                ProviderLoginStatus(name: option.displayName, phase: phase).title.font(.headline)
            }
            if result != .verified {
                Text("providers.verify.native").font(.caption).foregroundStyle(.secondary)
                APIKeyFormFields(
                    envLabel: option.apiKeyEnvVar,
                    apiKey: $apiKey,
                    errorText: result == .failed ? (failure ?? String(localized: "login.keyRecovery")) : nil,
                    onSubmit: save
                )
                .disabled(saving)
            }

            HStack {
                Spacer()
                if result == .verified {
                    Button("agents.close") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("setup.confirm.cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction).disabled(saving)
                    Button("agents.apikey.save") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(saving || trimmed.isEmpty || host.connection != .connected)
                }
            }
        }
        .padding(22)
        .frame(width: 460)
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        guard !saving, !trimmed.isEmpty else { return }
        saving = true
        result = nil
        Task {
            defer { saving = false }
            failure = nil
            do {
                let updated = try await host.setProviderAPIKey(instance: live.id, apiKey: trimmed, modelProvider: option.id)
                apiKey = ""
                result = updated.isReady && updated.connectedModelProviders[option.id] != nil ? .verified : .failed
            } catch {
                failure = AgentLibraryModel.message(error)
                result = .failed
            }
        }
    }
}
