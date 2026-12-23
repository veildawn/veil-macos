import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Tabs inside the selected account's inspector on the Agents page.
enum AgentInspectorTab: String, CaseIterable, Identifiable {
    case config
    case models
    case isolation
    case skills
    case mcp

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .config: "agents.tab.config"
        case .models: "agents.tab.models"
        case .isolation: "agents.tab.isolation"
        case .skills: "library.skills"
        case .mcp: "library.mcp"
        }
    }
}

// MARK: - Left Master List (Engines)

extension HostStore {
    func engineSetup(_ group: AgentEngineGroup) -> SetupStore {
        let stores = group.accounts.map { setupStore(for: $0.id) }
        if let active = stores.first(where: { $0.loginProgress?.active == true }) { return active }
        if let running = stores.first(where: { $0.isRunning && $0.setupStage != nil }) { return running }
        if let primary = stores.first(where: { $0.isRunning && $0.instanceID == group.primary.id }) { return primary }
        let staging = stores.filter { $0.setupStage != nil }
        if let latest = staging.max(by: { ($0.flow?.startedAtMs ?? 0) < ($1.flow?.startedAtMs ?? 0) }) { return latest }
        return setupStore(for: group.primary.id)
    }
}

struct AgentsEngineList: View {
    @Environment(HostStore.self) private var host
    let allGroups: [AgentEngineGroup]
    let filteredGroups: [AgentEngineGroup]
    @Binding var filter: AgentEngineFilter
    @Binding var selectedDriver: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var listFocused: Bool
    @State private var hoveredDriver: String?
    @State private var showsIsolationDetails = false

    private var engines: [AgentEngineGroup] { filteredGroups.filter { !$0.isUnsupported } }
    private var upcoming: [AgentEngineGroup] { filteredGroups.filter(\.isUnsupported) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            filterBar
            Divider()
            if filteredGroups.isEmpty {
                emptyFilter
            } else {
                engineList
            }
            Divider()
            isolationFooter
        }
        .frame(width: 268)
        .frame(maxHeight: .infinity)
        .background(VeilTheme.sidebar)
        .overlay(alignment: .trailing) {
            Rectangle().fill(VeilTheme.separator).frame(width: 1).allowsHitTesting(false)
        }
    }

    private var engineList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    // A heading only earns its place once it separates two groups.
                    if upcoming.isEmpty {
                        ForEach(engines) { group in
                            engineRow(group).id(group.driver)
                        }
                    } else {
                        section("agents.section.engines", groups: engines)
                        section("agents.coming_soon", groups: upcoming)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { moveSelection(-1) }
            .onKeyPress(.downArrow) { moveSelection(1) }
            .onChange(of: selectedDriver, initial: true) {
                if let selectedDriver { proxy.scrollTo(selectedDriver) }
            }
        }
    }

    private func moveSelection(_ offset: Int) -> KeyPress.Result {
        guard let index = filteredGroups.firstIndex(where: { $0.driver == selectedDriver }) else { return .ignored }
        let next = index + offset
        if filteredGroups.indices.contains(next) {
            selectedDriver = filteredGroups[next].driver
        }
        return .handled
    }

    private var filterBar: some View {
        let attention = allGroups.filter(\.inAttentionFilter).count
        return HStack(spacing: 2) {
            filterTab(.all, label: "agents.filter.all", count: allGroups.count)
            filterTab(.attention, label: "agents.filter.attention", count: attention,
                      alert: attention > 0 ? VeilTheme.warning : nil)
            filterTab(.updatable, label: "agents.filter.updatable", count: allGroups.filter(\.hasUpdate).count)
        }
        .padding(3)
        .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 9))
        .padding(10)
    }

    private func filterTab(_ value: AgentEngineFilter, label: LocalizedStringKey, count: Int, alert: Color? = nil) -> some View {
        let active = filter == value
        let fill = colorScheme == .dark ? Color.white.opacity(0.19) : VeilTheme.surfaceRaised
        return Button {
            filter = value
        } label: {
            HStack(spacing: 4) {
                Text(label)
                Text(verbatim: String(count)).monospacedDigit()
                    .foregroundStyle(alert ?? (active ? VeilTheme.primaryText : VeilTheme.composerSecondaryText))
            }
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.composerSecondaryText)
            .frame(maxWidth: .infinity, minHeight: 24)
            .background(active ? fill : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, groups: [AgentEngineGroup]) -> some View {
        if !groups.isEmpty {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 9)
                .padding(.top, 14)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            ForEach(groups) { group in
                engineRow(group).id(group.driver)
            }
        }
    }

    private func engineRow(_ group: AgentEngineGroup) -> some View {
        let selected = selectedDriver == group.driver
        let setup = host.engineSetup(group)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            selectedDriver = group.driver
            listFocused = true
        } label: {
            HStack(spacing: 10) {
                AgentLogo(group.driver, size: 22)
                    .environment(\.colorScheme, .light)
                    .frame(width: 30, height: 30)
                    .background(colorScheme == .dark ? Color.white.opacity(0.92) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: VeilLabels.driver(group.driver))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 0)
                        if group.accounts.count > 1 {
                            HStack(spacing: 4) {
                                Image(systemName: "person.2").accessibilityHidden(true)
                                Text(verbatim: String(group.accounts.count))
                                    .accessibilityLabel(Text("agents.summary.accounts \(group.accounts.count)"))
                            }
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    if let login = setup.loginProgress, login.active {
                        Text(login.title).font(.callout).foregroundStyle(VeilTheme.link)
                    } else if let stage = setup.setupStage, setup.isRunning || (stage == .failed && filter != .updatable) {
                        SetupStatusLabel(setup: setup, stage: stage)
                    } else {
                        status(group)
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(selected ? VeilTheme.rowSelected :
                hoveredDriver == group.driver ? VeilTheme.rowHover : Color.clear, in: shape)
            .overlay(alignment: .leading) {
                // The same selection mark as the MCP master list.
                if selected { Capsule().fill(VeilTheme.accent).frame(width: 3, height: 30).padding(.leading, 2) }
            }
            .overlay {
                if selected && listFocused { shape.strokeBorder(VeilTheme.link.opacity(0.65)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { inside in
            if inside { hoveredDriver = group.driver }
            else if hoveredDriver == group.driver { hoveredDriver = nil }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("agents.engine.\(group.driver)")
    }

    private func status(_ group: AgentEngineGroup) -> some View {
        let summary = statusSummary(group)
        // The compound "not supported yet" label yields to the plain state in a narrow sidebar;
        // the section heading already says the engine is not supported.
        let short = group.isUnsupported
            ? VeilLabels.provider(group.isInstalled ? .unsupported : .notInstalled) : nil
        return ViewThatFits(in: .horizontal) {
            statusLabel(summary.text, icon: summary.icon, color: summary.color)
            if let short {
                statusLabel(short, icon: summary.icon, color: summary.color)
            }
        }
    }

    private func statusLabel(_ text: String, icon: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 12)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .foregroundStyle(VeilTheme.composerSecondaryText)
                .help(text)
        }
        .font(.system(size: 11.5))
    }

    private func statusSummary(_ group: AgentEngineGroup) -> (text: String, icon: String, color: Color) {
        let primary = group.primary
        if group.isUnsupported {
            let text = group.isInstalled ? String(localized: "agents.state.unsupported.installed")
                : String(localized: "agents.state.unsupported.missing")
            return (text, "minus.circle", VeilTheme.secondaryText)
        }
        if filter != .updatable && group.needsAttention {
            if group.accounts.contains(where: { $0.state == .error }) {
                return (VeilLabels.provider(.error), "exclamationmark.circle.fill", VeilTheme.danger)
            }
            if let problem = group.accounts.first(where: { [.notInstalled, .versionTooLow].contains($0.state) }) {
                return (VeilLabels.providerState(problem), "exclamationmark.circle", VeilTheme.warning)
            }
            if group.unloggedInCount > 0 {
                let text = group.accounts.count == 1 ? VeilLabels.providerState(primary)
                    : String(localized: "agents.engine.unlogged \(group.unloggedInCount)")
                return (text, "person.crop.circle", VeilTheme.warning)
            }
            return (VeilLabels.provider(.error), "exclamationmark.circle.fill", VeilTheme.danger)
        }
        if group.hasUpdate {
            let text = !primary.checkedUpdateVersion.isEmpty && !primary.updateFromVersion.isEmpty
                ? String(localized: "agents.version_arrow \(primary.updateFromVersion) \(primary.checkedUpdateVersion)")
                : VeilLabels.provider(primary.state == .cannotAutoUpdate ? .cannotAutoUpdate : .updateAvailable)
            return (text, "arrow.up.circle.fill", VeilTheme.link)
        }
        if primary.state == .ready {
            let text = primary.updateFromVersion.isEmpty ? VeilLabels.provider(.ready)
                : String(localized: "agents.version \(primary.updateFromVersion)")
            return (text, "checkmark.circle.fill", VeilTheme.added)
        }
        return (VeilLabels.providerState(primary), "clock", VeilTheme.secondaryText)
    }

    private var emptyFilter: some View {
        VStack(spacing: 10) {
            Text("agents.filter.empty")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.primaryText)
                .multilineTextAlignment(.center)
            Button("agents.filter.show_all") { filter = .all }
                .buttonStyle(SecondaryCapsuleStyle())
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Collapsed by default, like the MCP list's footer, so the list keeps the room.
    private var isolationFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { showsIsolationDetails.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Text("agents.compliance.title")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .rotationEffect(.degrees(showsIsolationDetails ? 90 : 0))
                        .frame(width: 12, height: 12)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showsIsolationDetails {
                Text("agents.compliance.body")
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

// MARK: - Right Detail Workspace

struct AgentEngineWorkspace: View {
    @Environment(HostStore.self) private var host
    let group: AgentEngineGroup
    @Binding var selectedAccountID: String?
    @Binding var activeTab: AgentInspectorTab
    let onAddAccount: (String) -> Void
    let onUpdate: (VPProviderInstance) -> Void
    let onRefreshInstance: (String) -> Void
    let onOpenSetupPlan: (VPProviderInstance) -> Void

    @State private var showDiagnostics = false
    @State private var diagnosticsTarget: DiagnosticsTarget?
    @State private var showSetupOutputFor: SetupOutputTarget?

    private var selectedAccount: VPProviderInstance? {
        if let selectedAccountID, let found = group.accounts.first(where: { $0.id == selectedAccountID }) {
            return found
        }
        return group.primary
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                let engineSetup = host.engineSetup(group)
                AgentEngineHeaderCard(
                    group: group,
                    setup: engineSetup,
                    onRefresh: {
                        onRefreshInstance(group.primary.id)
                        // A lone account has no second refresh button below.
                        if group.accounts.count == 1, group.primary.canQueryUsage {
                            host.usage.refresh(provider: group.primary)
                        }
                    },
                    onDiagnostics: { showDiagnostics = true },
                    onPrimarySetup: {
                        if group.primary.state == .notLoggedIn && !group.primary.usesModelProviders && !group.primary.availableVersion.isEmpty {
                            onUpdate(group.primary)
                        } else { onOpenSetupPlan(group.primary) }
                    },
                    onShowOutput: { showSetupOutputFor = SetupOutputTarget(provider: host.shell.providers[engineSetup.instanceID] ?? group.primary) }
                )

                if group.primary.state != .installing { Divider() }
                let needsInstallation = group.primary.state == .notInstalled || group.primary.state == .unsupported
                let showAccounts = !needsInstallation && group.primary.state != .installing
                if needsInstallation || (showAccounts && group.accounts.count > 1) {
                    AgentAccountsSection(
                        group: group,
                        selectedAccountID: selectedAccount?.id,
                        onSelect: { selectedAccountID = $0.id }
                    )
                }

                if let selectedAccount, showAccounts {
                    AgentAccountInspector(
                        provider: selectedAccount,
                        singleAccount: group.accounts.count == 1,
                        activeTab: $activeTab,
                        onAddAccount: { onAddAccount(group.driver) },
                        onRefresh: { onRefreshInstance(selectedAccount.id) },
                        onOpenSetupPlan: { onOpenSetupPlan(selectedAccount) },
                        onShowOutput: { showSetupOutputFor = SetupOutputTarget(provider: selectedAccount) },
                        onDiagnostics: { diagnosticsTarget = DiagnosticsTarget(provider: selectedAccount) }
                    )
                    .id(selectedAccount.id)
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .id(group.driver)
        .onChange(of: selectedAccount?.id, initial: true) {
            if selectedAccount?.state == .notLoggedIn { activeTab = .config }
        }
        .background(VeilTheme.background)
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsSheet(instanceID: group.primary.id, driver: group.driver)
                .environment(host)
        }
        .sheet(item: $showSetupOutputFor) { target in
            SetupOutputSheet(provider: host.shell.providers[target.provider.id] ?? target.provider,
                             setup: host.setupStore(for: target.provider.id))
                .environment(host)
        }
        .sheet(item: $diagnosticsTarget) { target in
            DiagnosticsSheet(instanceID: target.provider.id, driver: target.provider.driver)
                .environment(host)
        }
    }
}

private struct DiagnosticsTarget: Identifiable {
    let provider: VPProviderInstance
    var id: String { provider.id }
}

private struct SetupOutputTarget: Identifiable {
    let provider: VPProviderInstance
    var id: String { provider.id }
}

// MARK: - Shared Agents UI Helpers

extension VPProviderInstance {
    /// One state-to-color rule for the engine badge, the list rows and the instance cards.
    var agentStatusTint: Color {
        switch state {
        case .ready: VeilTheme.added
        case .updateAvailable: VeilTheme.link
        case .error: VeilTheme.danger
        case .checking, .installing, .loggingIn: VeilTheme.secondaryText
        case .unsupported: VeilTheme.tertiaryText
        default: VeilTheme.warning
        }
    }
}

/// A status chip sized like the badges on the MCP workspace.
func agentBadge(_ text: String, tint: Color) -> some View {
    Text(verbatim: text)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(tint)
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.12), in: Capsule())
}

/// A pull-down menu drawn as a primary capsule; menus take no button style.
struct CapsuleMenu<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        Menu {
            content()
        } label: {
            HStack(spacing: 5) {
                Text(title)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(VeilTheme.accent, in: RoundedRectangle(cornerRadius: 13, style: .circular))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .circular))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
    }
}

/// A settings group's title row.
func agentSectionHeader<Trailing: View>(_ title: Text, @ViewBuilder trailing: () -> Trailing) -> some View {
    HStack(alignment: .firstTextBaseline) {
        title
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(VeilTheme.primaryText)
        Spacer(minLength: 12)
        trailing()
    }
}

/// One settings group on the same surface, border and radius as the instance cards above it.
func agentSectionCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    content()
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
}

/// Simple horizontal wrapping layout for capability & option chips.
struct FlowWrap: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : x, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
