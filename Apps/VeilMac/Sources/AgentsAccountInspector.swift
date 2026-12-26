import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

// MARK: - Layer 3: Per-Account Differentiated Inspector

struct AgentAccountInspector: View {
    @Environment(HostStore.self) var host
    @Environment(WindowModel.self) var window
    let provider: VPProviderInstance
    let singleAccount: Bool
    @Binding var activeTab: AgentInspectorTab
    var onAddAccount: (() -> Void)? = nil
    let onRefresh: () -> Void
    let onOpenSetupPlan: () -> Void
    let onShowOutput: () -> Void
    var onDiagnostics: () -> Void = {}

    @State var modelQuery = ""
    @State private var modelProviderFilter = ""
    @State private var showAPIKeySheet = false
    @State private var showCloudAuthSheet = false
    @State var showProxyConfigSheet = false
    @State var detectedLocalProxy: VPProviderLocalProxyDetectResponse?
    @State var enablingLocalProxy = false
    @State var proxyActionError: String?

    var environment: VPAgentEnvironment? {
        host.agentLibrary.catalog.environments.first { $0.instanceID == provider.id }
    }

    private var usageRecord: UsageRecord? { host.usage.record(for: provider) }
    private var liveUsage: VPProviderUsageResponse? { usageRecord?.response }
    private var loadingUsage: Bool { usageRecord?.loading == true }
    private var usageError: UsageFailure? { usageRecord?.failure }
    private var pendingUsageLabel: LocalizedStringKey {
        switch host.connection {
        case .connecting: "host.connecting"
        case .connected: "usage.loading"
        case .unreachable: "settings.host_offline.title"
        }
    }
    private var setup: SetupStore { host.setupStore(for: provider.id) }
    private var setupOutcome: VPSetupFlow? {
        setup.flow.flatMap { ![.install, .update].contains($0.action) && [.failed, .cancelled].contains($0.phase) ? $0 : nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            inspectorHeader
                .padding(.bottom, 12)
            tabBar
            Divider()
            tabBody
                .padding(.top, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: ModelPickerRows.modelProviders(of: provider)) { _, options in
            if options.count < 2 || !options.contains(where: { $0.id == modelProviderFilter }) {
                modelProviderFilter = ""
            }
        }
        .sheet(isPresented: $showAPIKeySheet) {
            APIKeySheet(provider: provider).environment(host)
        }
        .sheet(isPresented: $showCloudAuthSheet) {
            CloudAuthSheet(provider: provider).environment(host)
        }
        .sheet(isPresented: $showProxyConfigSheet) {
            ProxyConfigSheet(provider: provider, initialDetection: detectedLocalProxy).environment(host)
        }
        .task(id: proxyDetectTaskID) {
            await refreshLocalProxyDetection()
        }
    }

    private var singleWindowQuota: Double? {
        let windows = provider.canQueryUsage ? liveUsage?.account.usage ?? [] : provider.account.usage
        guard usageError == nil, windows.count == 1, let window = windows.first else { return nil }
        return UsageMetrics.remainingPercent(window)
    }

    private var inspectorHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                heading
                Spacer(minLength: 0)
                actions
            }
            // A narrow pane keeps the whole instance name instead of squeezing it.
            VStack(alignment: .leading, spacing: 8) {
                heading
                actions
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: String(localized: "agents.inspector.title \(VeilLabels.instance(provider))"))
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(VeilLabels.instance(provider))
            HStack(spacing: 8) {
                if provider.state == .ready && setup.loginProgress?.active != true {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(VeilTheme.added)
                }
                if let login = setup.loginProgress, login.active {
                    (setup.providerStatus(for: provider)?.title ?? Text(login.title))
                } else if provider.state == .notLoggedIn && activeTab == .config && !provider.usesModelProviders {
                    Text("agents.log_in_hint")
                } else {
                    Text(verbatim: VeilLabels.providerState(provider))
                }
                if singleAccount && provider.isReady, let remaining = singleWindowQuota {
                    Label(String(localized: "usage.remaining \(remaining.formatted(.percent.scale(1).precision(.fractionLength(0...1))))"),
                          systemImage: "gauge.with.dots.needle.50percent")
                        .foregroundStyle(remaining <= 10 ? VeilTheme.warning : VeilTheme.secondaryText)
                }
                if environment?.isolated == true {
                    Label("agents.engine.isolated_badge", systemImage: "lock.shield")
                }
            }
            .font(.callout)
            .foregroundStyle(VeilTheme.secondaryText)
        }
    }

    /// Named, not icon-only: these act on this instance alone.
    private var actions: some View {
        HStack(spacing: 8) {
            if environment?.isolated == true {
                Button {
                    Task {
                        if !setup.isRunning { await host.startSetup(instance: provider.id, action: .configure) }
                        onShowOutput()
                    }
                } label: {
                    Label("library.configure", systemImage: "terminal")
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
            // A lone instance is re-checked, usage included, from the engine header above.
            if !singleAccount {
                Button {
                    onRefresh()
                    if provider.isReady && provider.capabilities.accountUsage {
                        host.usage.refresh(provider: provider)
                    }
                } label: {
                    Label("agents.refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .help(Text("agents.account.refresh"))
            }
            if singleAccount {
                AgentAccountMenu(provider: provider, setup: setup, siblingCount: 1)
            }
        }
        .disabled(host.connection != .connected)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(AgentInspectorTab.allCases) { tab in
                let selected = activeTab == tab
                Button {
                    activeTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Text(tab.title)
                        if let badge = tabBadge(tab) {
                            Text(verbatim: badge)
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.tertiaryText)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.secondaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .overlay(alignment: .bottom) {
                        if selected {
                            Rectangle().fill(VeilTheme.accent).frame(height: 2)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    /// How much each tab holds for this instance, so its weight is known before opening it.
    private func tabBadge(_ tab: AgentInspectorTab) -> String? {
        switch tab {
        case .models:
            return provider.models.isEmpty ? nil : String(provider.models.count)
        case .skills:
            let enabled = host.agentLibrary.catalog.skills.filter {
                $0.enabled && !$0.excludedInstances.contains(provider.id)
            }.count
            return enabled == 0 ? nil : String(enabled)
        case .mcp:
            let catalog = host.agentLibrary.catalog
            let builtIn = catalog.builtinPolicies.filter { policy in
                policy.isActiveAnywhere && !policy.excludedInstances.contains(provider.id)
                    && VPBuiltinMcpGroup(rawValue: policy.groupID) != nil
                    && catalog.builtinMcp.instanceIds.contains(provider.id)
            }.count
            let external = catalog.servers.filter {
                $0.enabled && !$0.excludedInstances.contains(provider.id)
            }.count
            return builtIn + external == 0 ? nil : String(builtIn + external)
        case .config, .isolation:
            return nil
        }
    }

    @ViewBuilder private var tabBody: some View {
        switch activeTab {
        case .config:
            configTab
        case .models:
            modelsTab
        case .isolation:
            isolationTab
        case .skills:
            resourcesTab(.skills)
        case .mcp:
            resourcesTab(.mcp)
        }
    }

    // MARK: Tab 1 — Per-Account Differentiated Config

    private var resolvedDefaultModel: VPModelInfo? {
        let modelID = provider.preferences.defaultModel
        if !modelID.isEmpty, let found = provider.models.first(where: { $0.id == modelID }) {
            return found
        }
        return provider.models.first(where: \.isDefault) ?? provider.models.first
    }

    @ViewBuilder private var configTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            if setup.providerStatus(for: provider) == nil {
                if let login = setup.loginProgress, login != .verified {
                    HStack {
                        Text(login.title)
                        Spacer()
                        Button("login.details", action: onShowOutput)
                            .buttonStyle(PrimaryCapsuleStyle())
                    }
                    .padding(16)
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if setup.isRunning, setup.setupStage == nil, let flow = setup.flow {
                    setupProgressCard(flow)
                } else if let outcome = setupOutcome {
                    setupOutcomeCard(outcome)
                }
            }

            // An instance that cannot run leads with what is wrong instead of a model picker
            // nothing can use; its other settings stay where they were.
            let broken = provider.state == .error || provider.state == .versionTooLow
            if broken {
                repairCard
            } else if provider.state == .notLoggedIn && !setup.isRunning {
                notLoggedInBanner
            }
            if provider.usesModelProviders {
                ModelProvidersPanel(provider: provider, onAddAccount: onAddAccount, onShowOutput: onShowOutput) { targetProvider, target, plan in
                    window.providerSetup = .login(targetProvider, target, plan)
                }
            }

            if provider.state != .notLoggedIn && provider.state != .loggingIn {
                if !broken {
                    defaultModelAndOptionsSection
                    if provider.capabilities.nativeCompactWindow {
                        agentSectionCard { NativeCompactionSetting(provider: provider) }
                    }
                }
                defaultRuntimeModeSection
                if provider.authMode != .customProxy && (provider.capabilities.accountUsage || provider.hasAccount || liveUsage != nil) {
                    usageSection
                }
                if !provider.usesModelProviders && !setup.isRunning {
                    if !provider.capabilities.accountLoginTargets.isEmpty { loginTargetsSection }
                    if provider.capabilities.supportsCustomProxy { proxyAuthSection }
                    if !provider.capabilities.apiKeyEnvVar.isEmpty { apiKeyAuthSection }
                    if !provider.capabilities.cloudProviders.isEmpty { cloudAuthSection }
                }
                if provider.capabilities.compaction || provider.capabilities.longRunningGoal {
                    AgentSessionSettingsCard(provider: provider)
                }
            }
        }
    }

    /// What is wrong and the way out, in place of a form nothing can use yet.
    private var repairCard: some View {
        let failed = provider.state == .error
        // The engine header already carries this account's banner and buttons.
        let covered = singleAccount || provider.isDefault
        return agentSectionCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: failed ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(provider.agentStatusTint)
                    Text(verbatim: VeilLabels.providerState(provider))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                }
                Text(verbatim: failed ? ErrorText.describe(provider.error) : provider.updateRequirement)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if !failed {
                    Text("agents.version_too_low.reason")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                if failed && provider.error.code == VPErrorCode.providerProxyConfigMissing && provider.capabilities.supportsCustomProxy {
                    Button("agents.proxy.configure") { showProxyConfigSheet = true }
                        .buttonStyle(PrimaryCapsuleStyle())
                        .disabled(host.connection != .connected)
                } else if !covered {
                    HStack(spacing: 8) {
                        if failed {
                            Button("agents.retry") { onRefresh() }
                                .buttonStyle(PrimaryCapsuleStyle())
                            Button("agents.diagnostics", action: onDiagnostics)
                                .buttonStyle(SecondaryCapsuleStyle())
                        } else {
                            Button("setup.action.update", action: onOpenSetupPlan)
                                .buttonStyle(PrimaryCapsuleStyle())
                        }
                    }
                    .disabled(host.connection != .connected)
                }
            }
        }
    }

    private func setupProgressCard(_ flow: VPSetupFlow) -> some View {
        agentSectionCard {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: VeilLabels.providerState(provider))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if let text = flow.phaseText {
                        Text(verbatim: text)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    if let last = setup.lastLine {
                        Text(verbatim: last)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                HStack(spacing: 8) {
                    if (provider.state == .loggingIn || flow.action == .login), setup.link != nil {
                        Button("agents.continue_in_browser") { setup.openLogin() }
                            .buttonStyle(SecondaryCapsuleStyle())
                    }
                    if setup.hasOutput {
                        Button("setup.output.show", action: onShowOutput)
                            .buttonStyle(SecondaryCapsuleStyle())
                    }
                    Button("setup.action.cancel") {
                        Task { await host.cancelSetup(instance: provider.id) }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
            }
        }
    }

    private func setupOutcomeCard(_ outcome: VPSetupFlow) -> some View {
        agentSectionCard {
            HStack(spacing: 12) {
                if let text = outcome.phaseText {
                    Text(verbatim: text)
                        .font(.system(size: 12))
                        .foregroundStyle(outcome.phase == .failed ? VeilTheme.danger : VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                if setup.hasOutput {
                    Button("setup.output.show", action: onShowOutput)
                        .buttonStyle(SecondaryCapsuleStyle())
                }
            }
        }
    }

    private var notLoggedInBanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            localProxyDetectedBanner
            agentSectionCard {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("agents.config.login_required.title")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text("agents.config.login_required.body")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    FlowWrap(spacing: 8) {
                        if !provider.capabilities.accountLoginTargets.isEmpty {
                            CapsuleMenu("setup.action.log_in") {
                                AccountLoginButtons(provider: provider)
                            }
                        } else {
                            Button("setup.action.log_in", action: onOpenSetupPlan)
                                .buttonStyle(PrimaryCapsuleStyle())
                        }
                        if provider.capabilities.supportsCustomProxy {
                            Button("agents.proxy.use") { showProxyConfigSheet = true }
                                .buttonStyle(SecondaryCapsuleStyle())
                        }
                        if !provider.capabilities.apiKeyEnvVar.isEmpty {
                            Button("agents.apikey.use") { showAPIKeySheet = true }
                                .buttonStyle(SecondaryCapsuleStyle())
                        }
                        if !provider.capabilities.cloudProviders.isEmpty {
                            Button("agents.cloud.use") { showCloudAuthSheet = true }
                                .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }
                    .disabled(host.connection != .connected)
                }
            }
        }
    }

    private var apiKeyAuthSection: some View {
        agentSectionCard {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("agents.apikey.section")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        if provider.authMode == .apiKey {
                            Text(verbatim: provider.capabilities.apiKeyEnvVar)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(VeilTheme.background, in: Capsule())
                        }
                    }
                    Text(apiKeyModeDescriptionKey)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer(minLength: 12)
                Button(provider.authMode == .apiKey ? "agents.apikey.manage" : "agents.apikey.use") {
                    showAPIKeySheet = true
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(host.connection != .connected)
            }
        }
    }

    private var cloudAuthSection: some View {
        agentSectionCard {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("agents.cloud.section")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        if provider.authMode == .cloudProvider, !provider.cloudProvider.isEmpty {
                            Text(verbatim: provider.cloudProvider)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(VeilTheme.background, in: Capsule())
                        }
                    }
                    Text(provider.authMode == .cloudProvider ? "agents.cloud.mode.active" : "agents.cloud.mode.inactive")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer(minLength: 12)
                Button(provider.authMode == .cloudProvider ? "agents.cloud.manage" : "agents.cloud.use") {
                    showCloudAuthSheet = true
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(host.connection != .connected)
            }
        }
    }

    private var loginTargetsSection: some View {
        let hasPlanModels = provider.models.contains(where: \.nonInteractiveApprovals)
        return agentSectionCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(provider.accountLoginTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text(provider.loginRegions.isEmpty ? "picker.account.isolated" : "picker.account.region.hint")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    HStack(spacing: 8) {
                        AccountLoginButtons(provider: provider)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
                if hasPlanModels {
                    Label("picker.account.availability", systemImage: "checkmark.shield")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
        }
    }

    private var defaultModelAndOptionsSection: some View {
        let modelProviders = ModelPickerRows.modelProviders(of: provider)
        let hasHidden = provider.models.contains(where: \.hidden)
        let showHidden = provider.preferences.showHiddenModels
        let selectableModels = provider.models.filter { model in
            (showHidden || !model.hidden) && (modelProviderFilter.isEmpty || model.providerID == modelProviderFilter)
        }
        let activeModel = resolvedDefaultModel
        let efforts = activeModel?.efforts ?? []
        let tiers = activeModel?.serviceTiers ?? []

        let hasOptions = !efforts.isEmpty || !tiers.isEmpty
        return agentSectionCard {
            LazyVGrid(columns: hasOptions ? [GridItem(.adaptive(minimum: 320), spacing: 24, alignment: .top)]
                                         : [GridItem(.flexible())], spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    agentSectionHeader(Text("agents.config.default_model")) { EmptyView() }
                    if modelProviders.count > 1 {
                        Picker("picker.providers", selection: $modelProviderFilter) {
                            Text("picker.providers.all").tag("")
                            ForEach(modelProviders) { item in
                                Text(verbatim: item.name).tag(item.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }

                    if selectableModels.isEmpty {
                        HStack {
                            catalogEmptyLabel
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Spacer()
                            catalogRefreshButton
                        }
                        catalogFailureLabel
                    } else {
                        let showSections = modelProviderFilter.isEmpty && modelProviders.count > 1
                        let grouped = showSections
                            ? ModelPickerRows.sections(for: selectableModels.map { ModelPickerRow(provider: provider, model: $0) }, in: provider)
                            : []
                        Picker("agents.config.default_model", selection: Binding(
                            get: { provider.preferences.defaultModel },
                            set: { chooseDefaultModel($0) }
                        )) {
                            Text("agents.config.model_follow_catalog").tag("")
                            let saved = provider.preferences.defaultModel
                            if !saved.isEmpty && !selectableModels.contains(where: { $0.id == saved }) {
                                Text(verbatim: provider.models.first { $0.id == saved }.map { modelPickerLabel($0) } ?? saved)
                                    .tag(saved).disabled(true)
                            }
                            if showSections {
                                ForEach(grouped) { section in
                                    if section.name.isEmpty {
                                        ForEach(section.rows, id: \.id) { row in
                                            if let model = row.model {
                                                Text(verbatim: modelPickerLabel(model, includeProvider: false)).tag(model.id)
                                            }
                                        }
                                    } else {
                                        Section {
                                            ForEach(section.rows, id: \.id) { row in
                                                if let model = row.model {
                                                    Text(verbatim: modelPickerLabel(model, includeProvider: false)).tag(model.id)
                                                }
                                            }
                                        } header: {
                                            Text(verbatim: section.isOfficial
                                                 ? "\(section.name) · \(String(localized: "picker.providers.official"))"
                                                 : section.name)
                                        }
                                    }
                                }
                            } else {
                                ForEach(selectableModels, id: \.id) { model in
                                    Text(verbatim: modelPickerLabel(model)).tag(model.id)
                                }
                            }
                        }
                        .labelsHidden()
                    }

                    // Beside the list it filters, not across the card from it.
                    if hasHidden {
                        Toggle("agents.config.show_hidden", isOn: Binding(
                            get: { provider.preferences.showHiddenModels },
                            set: { next in
                                var prefs = provider.preferences
                                prefs.showHiddenModels = next
                                savePreferences(prefs)
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if hasOptions {
                    VStack(alignment: .leading, spacing: 12) {
                        if !efforts.isEmpty {
                            effortControl(efforts: efforts, model: activeModel)
                        }
                        if !tiers.isEmpty {
                            serviceTierControl(tiers: tiers, model: activeModel)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func modelPickerLabel(_ model: VPModelInfo, includeProvider: Bool = true) -> String {
        var name = includeProvider ? VeilLabels.modelWithProvider(model) : VeilLabels.modelName(model)
        if model.hidden { name += " [\(String(localized: "agents.models.hidden"))]" }
        return name
    }

    private func effortControl(efforts: [String], model: VPModelInfo?) -> some View {
        let activeEffort = provider.preferences.defaultEffort
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("composer.effort")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer()
                if let def = model?.defaultEffort, !def.isEmpty {
                    Text(verbatim: String(localized: "agents.config.default_tag \(VeilLabels.effort(def, model: model, in: provider))"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            FlowWrap(spacing: 6) {
                optionPill(label: String(localized: "agents.config.follow_model"), selected: activeEffort.isEmpty) {
                    var prefs = provider.preferences
                    prefs.defaultEffort = ""
                    savePreferences(prefs)
                }
                ForEach(efforts, id: \.self) { effort in
                    optionPill(label: VeilLabels.effort(effort, model: model, in: provider), selected: activeEffort == effort) {
                        var prefs = provider.preferences
                        prefs.defaultEffort = effort
                        savePreferences(prefs)
                    }
                }
            }
        }
    }

    @ViewBuilder private func serviceTierControl(tiers: [VPServiceTier], model: VPModelInfo?) -> some View {
        if let fastTier = ModelCatalog.fastTier(of: model) {
            let defaultIsFast = model?.defaultServiceTier == fastTier.id
            let currentTier = provider.preferences.defaultServiceTier
            let isFastEnabled = currentTier == fastTier.id || (currentTier.isEmpty && defaultIsFast)
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(
                    get: { isFastEnabled },
                    set: { enabled in
                        var prefs = provider.preferences
                        if enabled {
                            prefs.defaultServiceTier = fastTier.id
                        } else {
                            prefs.defaultServiceTier = defaultIsFast ? "standard" : ""
                        }
                        savePreferences(prefs)
                    }
                )) {
                    Text(verbatim: VeilLabels.serviceTier(fastTier))
                        .font(.system(size: 13, weight: .semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                if !fastTier.description_p.isEmpty {
                    Text(verbatim: fastTier.description_p)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("picker.tier")
                    .font(.system(size: 13, weight: .semibold))
                FlowWrap(spacing: 6) {
                    let current = provider.preferences.defaultServiceTier
                    optionPill(label: String(localized: "picker.tier.standard"), selected: current.isEmpty || current == "standard") {
                        var prefs = provider.preferences
                        prefs.defaultServiceTier = (model?.defaultServiceTier.isEmpty == false) ? "standard" : ""
                        savePreferences(prefs)
                    }
                    ForEach(tiers, id: \.id) { tier in
                        optionPill(label: VeilLabels.serviceTier(tier), selected: current == tier.id) {
                            var prefs = provider.preferences
                            prefs.defaultServiceTier = tier.id
                            savePreferences(prefs)
                        }
                    }
                }
            }
        }
    }

    private func optionPill(label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : VeilTheme.primaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(selected ? VeilTheme.accent : VeilTheme.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(selected ? VeilTheme.accent : VeilTheme.border))
        }
        .buttonStyle(.plain)
    }

    private var defaultRuntimeModeSection: some View {
        let supportedModes = provider.capabilities.permissionModes
        let allModes: [VPRuntimeMode] = [.supervised, .autoAcceptEdits, .auto, .fullAccess]
        let saved = provider.preferences.defaultRuntimeMode

        return agentSectionCard {
            VStack(alignment: .leading, spacing: 10) {
                agentSectionHeader(Text("agents.config.default_mode")) {
                    if saved != .unspecified {
                        Button("agents.config.reset_mode") {
                            var prefs = provider.preferences
                            prefs.defaultRuntimeMode = .unspecified
                            savePreferences(prefs)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.link)
                    }
                }
                Text("agents.config.default_mode.hint")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 195), spacing: 8)], spacing: 8) {
                    ForEach(allModes, id: \.self) { mode in
                        let supported = supportedModes.contains(mode)
                        let selected = saved == mode && supported
                        let native = provider.capabilities.modeSupport.nativeModeLabel(for: mode)
                        Button {
                            guard supported else { return }
                            var prefs = provider.preferences
                            prefs.defaultRuntimeMode = (saved == mode) ? .unspecified : mode
                            savePreferences(prefs)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: VeilLabels.mode(mode))
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(supported ? VeilTheme.primaryText : VeilTheme.tertiaryText)
                                    Spacer(minLength: 4)
                                    if selected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 12))
                                            .foregroundStyle(VeilTheme.accent)
                                    }
                                }
                                Text(verbatim: supported ? (native ?? String(localized: "agents.capabilities.supported"))
                                     : String(localized: "agents.capabilities.unsupported"))
                                    .font(.system(size: 11, design: supported && native != nil ? .monospaced : .default))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(selected ? VeilTheme.accent.opacity(0.12) : VeilTheme.background,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(selected ? VeilTheme.accent : VeilTheme.border))
                            .opacity(supported ? 1 : 0.55)
                        }
                        .buttonStyle(.plain)
                        .disabled(!supported)
                    }
                }
                if supportedModes.contains(.supervised) {
                    Text("composer.mode.supervised.notice")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var usageSection: some View {
        let account = liveUsage?.account ?? provider.account
        return agentSectionCard {
            VStack(alignment: .leading, spacing: 10) {
                agentSectionHeader(Text("usage.title")) {
                    HStack(spacing: 10) {
                        if account.hasCredits {
                            Text(verbatim: "\(String(localized: "usage.balance")): \(VeilLabels.creditBalance(account.credits))")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                        }
                        if provider.canQueryUsage {
                            Button {
                                host.usage.refresh(provider: provider)
                            } label: {
                                HStack(spacing: 4) {
                                    if loadingUsage { ProgressView().controlSize(.mini) }
                                    else { Image(systemName: "arrow.clockwise") }
                                    Text("agents.usage.refresh")
                                }
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                            .disabled(loadingUsage || host.connection != .connected)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    if !VeilLabels.account(account).isEmpty {
                        Text(verbatim: VeilLabels.account(account))
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    UsageAccountIdentityRow(account: account)
                }
                if account.hasResetCredits && account.resetCredits.availableCount > 0 {
                    UsageResetCreditsStrip(resetCredits: account.resetCredits, accent: UsageAccentPalette.color(for: account.accent))
                }
                if let usageError {
                    Text(verbatim: usageError.localizedMessage).font(.system(size: 12)).foregroundStyle(VeilTheme.warning)
                    UsageVerificationButton(failure: usageError)
                } else if provider.canQueryUsage && liveUsage == nil {
                    Text(pendingUsageLabel).font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                } else if account.usage.isEmpty && !account.hasCredits {
                    Text("usage.unavailable").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                } else {
                    ForEach(Array(account.usage.enumerated()), id: \.offset) { _, window in
                        CompactQuotaBar(window: window)
                    }
                    if UsageMetrics.showsFreeModelQuotaHint(account: account) {
                        Text("agents.account.free_model_quota_hint")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: Actions

    func chooseDefaultModel(_ modelID: String) {
        var prefs = provider.preferences
        prefs.defaultModel = modelID
        let targetModel = modelID.isEmpty ? provider.models.first(where: \.isDefault) : provider.models.first { $0.id == modelID }
        if !prefs.defaultEffort.isEmpty, !(targetModel?.efforts.contains(prefs.defaultEffort) ?? false) {
            prefs.defaultEffort = ""
        }
        if !prefs.defaultServiceTier.isEmpty, prefs.defaultServiceTier != "standard",
           !(targetModel?.serviceTiers.contains { $0.id == prefs.defaultServiceTier } ?? false) {
            prefs.defaultServiceTier = ""
        }
        savePreferences(prefs)
    }

    func savePreferences(_ preferences: VPProviderPreferences) {
        Task { await host.saveProviderPreferences(instance: provider.id, preferences) }
    }

    var catalogRefreshButton: some View {
        ModelCatalogRefreshButton(provider: provider)
            .buttonStyle(SecondaryCapsuleStyle())
    }

    @ViewBuilder var catalogFailureLabel: some View {
        if let failure = host.catalogFailures[provider.id] {
            Text(verbatim: failure).font(.callout).foregroundStyle(VeilTheme.warning)
        }
    }

    var catalogEmptyLabel: Text {
        if let login = setup.loginProgress, login.active { return Text(login.title) }
        if !provider.isReady { return Text(verbatim: VeilLabels.providerState(provider)) }
        return Text(provider.models.isEmpty ? "agents.models.pending" : "picker.search.empty")
    }

    func toggleSkill(_ skill: VPSkill) {
        var next = skill
        var ids = Set(next.excludedInstances)
        if !ids.insert(provider.id).inserted { ids.remove(provider.id) }
        next.excludedInstances = ids.sorted()
        Task {
            await host.agentLibrary.save(host, .skillPut, .with {
                $0.id = next.id
                $0.skill = next
            })
        }
    }

    func toggleServer(_ server: VPMcpServer) {
        var next = server
        var ids = Set(next.excludedInstances)
        if !ids.insert(provider.id).inserted { ids.remove(provider.id) }
        next.excludedInstances = ids.sorted()
        Task {
            await host.agentLibrary.save(host, .mcpPut, .with {
                $0.id = next.id
                $0.server = next
            })
        }
    }
}
