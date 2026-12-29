import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// OPS-01: Device-local appearance preference; never synced to the host.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let storageKey = "device.appearance"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .system: "settings.appearance.system"
        case .light: "settings.appearance.light"
        case .dark: "settings.appearance.dark"
        }
    }

    var description: LocalizedStringKey {
        switch self {
        case .system: "settings.appearance.system_desc"
        case .light: "settings.appearance.light_desc"
        case .dark: "settings.appearance.dark_desc"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum SettingsCategory: String, CaseIterable, Identifiable {
    case appearance
    case notifications
    case shortcuts
    case updates
    case models
    case proxy
    case workflow
    case projects
    case browser
    case surfaces
    case host
    case phoneAccess
    case audit
    case diagnostics

    enum SidebarGroup: CaseIterable {
        case device
        case work
        case host

        var title: LocalizedStringKey {
            switch self {
            case .device: "settings.nav.group.device"
            case .work: "settings.nav.group.work"
            case .host: "settings.nav.group.host"
            }
        }
    }

    var sidebarGroup: SidebarGroup {
        switch self {
        case .appearance, .notifications, .shortcuts, .updates:
            .device
        case .models, .proxy, .workflow, .projects, .browser, .surfaces:
            .work
        case .host, .phoneAccess, .audit, .diagnostics:
            .host
        }
    }

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .appearance: "sun.max"
        case .proxy: "network"
        case .models: "square.3.layers.3d"
        case .workflow: "arrow.triangle.branch"
        case .browser: "globe"
        case .surfaces: "macwindow.on.rectangle"
        case .notifications: "bell.badge"
        case .shortcuts: "keyboard"
        case .projects: "folder.badge.gearshape"
        case .updates: "arrow.down.circle"
        case .host: "server.rack"
        case .phoneAccess: "iphone"
        case .audit: "checkmark.shield"
        case .diagnostics: "stethoscope"
        }
    }

    var titleKey: String {
        "settings.nav.\(rawValue)"
    }

    var subtitleKey: String {
        "settings.nav.\(rawValue).desc"
    }

    var searchKeywordsKey: String {
        "settings.nav.\(rawValue).keywords"
    }

    /// Reuse the localized control labels so settings search follows the UI language.
    private var controlKeys: [String] {
        switch self {
        case .appearance:
            ["settings.appearance.font_size", "settings.appearance.neutral_icons", "settings.timeline.density",
             "settings.diff.layout", "guide.title", "guide.tips", "guide.steps"]
        case .notifications:
            ["settings.notifications.results", "settings.notifications.tasks", "settings.notifications.sound",
             "settings.notifications.dock_badge", "settings.notifications.status"]
        case .shortcuts:
            ["quick.title", "quick.shortcut", "settings.menubar.show_usage", "menu.home", "palette.title",
             "menu.new_thread", "menu.new_window", "menu.find", "menu.toggle_delivery", "menu.toggle_sidebar", "menu.toggle_panel",
             "menu.toggle_terminal", "menu.board", "menu.scheduled", "menu.toggle_split"]
        case .updates:
            ["settings.login_item", "settings.startup.route", "settings.startup.last", "release.check"]
        case .proxy:
            ["settings.proxy.address", "agents.proxy.enable"]
        case .models:
            ["providers.custom.add", "providers.models.open", "providers.custom.key", "models.shared.link"]
        case .workflow:
            ["settings.thread_defaults", "settings.thread_defaults.workspace", "settings.thread_defaults.mode",
             "settings.parallel.global", "settings.parallel.project", "settings.reply_language", "orchestration.title",
             "orchestration.roles", "summary.mode"]
        case .projects:
            ["settings.projects", "settings.projects.explain"]
        case .browser:
            BrowserSettingsPage.allCases.flatMap { [$0.titleKey] + $0.searchKeys }
        case .surfaces:
            ["settings.surface_access.browser", "settings.surface_access.device"]
        case .host:
            ["settings.host.name", "settings.host.version", "settings.manifest.title", "host.power",
             "settings.github.title", "settings.github.hint", "settings.github.placeholder"]
        case .phoneAccess:
            ["phone_access.server", "phone_access.custom", "phone_access.enroll", "phone_access.invite",
             "phone_access.devices", "phone_access.permission", "phone_access.level_read", "phone_access.level_send"]
        case .audit:
            ["audit.title", "audit.privacy"]
        case .diagnostics:
            ["diagnostic.trace", "settings.diagnostics.explain"]
        }
    }

    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return ([titleKey, subtitleKey, searchKeywordsKey] + controlKeys).contains { key in
            String(localized: String.LocalizationValue(key)).localizedCaseInsensitiveContains(trimmed)
        }
    }
}

/// Keep a pending destination until the Settings scene can consume it, even on first open.
@MainActor @Observable
final class SettingsNavigation {
    var requestedCategory: SettingsCategory?
}

extension HostStore.Connection {
    var statusColor: Color {
        switch self {
        case .connected: VeilTheme.added
        case .connecting: VeilTheme.warning
        case .unreachable: VeilTheme.danger
        }
    }

    var statusKey: LocalizedStringKey {
        switch self {
        case .connected: "settings.host.connected"
        case .connecting: "settings.host.connecting"
        case .unreachable: "settings.host.unreachable"
        }
    }
}

enum SettingsScope {
    case device
    case host
    case project

    var titleKey: LocalizedStringKey {
        switch self {
        case .device: "settings.scope.device"
        case .host: "settings.scope.host"
        case .project: "settings.scope.project"
        }
    }

    var tint: Color {
        switch self {
        case .device: VeilTheme.link
        case .host: VeilTheme.added
        case .project: VeilTheme.warning
        }
    }
}

/// Settings window (OPS-01, HOST-01): two-column macOS preferences separating
/// device-local options from host-owned settings (never cached locally when the host is away).
struct SettingsView: View {
    @Environment(HostStore.self) private var host
    @Environment(SettingsNavigation.self) private var navigation
    @State private var selectedCategory: SettingsCategory = .appearance
    @State private var searchQuery = ""
    @State private var hostSettings: VPHostSettings?
    @State private var loadingHostSettings = false
    @State private var settingsMutationGeneration: UInt64 = 0
    @State private var settingsMutationTask: Task<Void, Never>?
    @State private var chrome = WindowChrome()

    private var hostConnected: Bool { host.connection == .connected }
    private var topBarHeight: CGFloat { max(chrome.barHeight, chrome.titlebarHeight) }
    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredCategories: [SettingsCategory] {
        guard !trimmedSearchQuery.isEmpty else { return SettingsCategory.allCases }
        return SettingsCategory.allCases.filter { $0.matches(trimmedSearchQuery) }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(VeilTheme.separator).frame(width: 1)
            detailPane
        }
        .frame(minWidth: 880, idealWidth: 940, minHeight: 680, idealHeight: 740)
        .ignoresSafeArea(.container, edges: .top)
        .background(VeilTheme.background)
        .modifier(SettingsChromeCleanup())
        .background(
            WindowChromeReader(
                chrome: $chrome,
                tabbingMode: .disallowed,
                windowTitle: String(localized: "settings.window.title"),
                ensureResizable: true,
                clearsToolbar: true
            )
        )
        .task(id: host.connection) {
            await reloadHostSettings()
        }
        .onChange(of: host.defaultDelivery) { _, delivery in
            hostSettings?.defaultDelivery = delivery
        }
        .onChange(of: searchQuery) { _, newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !selectedCategory.matches(trimmed),
                  let firstMatch = SettingsCategory.allCases.first(where: { $0.matches(trimmed) }) else { return }
            selectedCategory = firstMatch
        }
        .onChange(of: navigation.requestedCategory, initial: true) {
            guard let category = navigation.requestedCategory else { return }
            searchQuery = ""
            selectedCategory = category
            navigation.requestedCategory = nil
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            WindowDragArea()
                .frame(height: topBarHeight)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    TextField(String(localized: "settings.search.placeholder"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .onExitCommand {
                            if !searchQuery.isEmpty {
                                searchQuery = ""
                            }
                        }
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.tertiaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("picker.search.clear"))
                        .help("picker.search.clear")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.85)))

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        let categories = filteredCategories
                        let groups = SettingsCategory.SidebarGroup.allCases.filter { group in
                            categories.contains { $0.sidebarGroup == group }
                        }
                        ForEach(groups, id: \.self) { group in
                            if group != groups.first {
                                Divider().overlay(VeilTheme.separator)
                                    .padding(.horizontal, 8)
                                    .accessibilityHidden(true)
                            }
                            sidebarGroup(group, categories: categories.filter { $0.sidebarGroup == group })
                        }
                    }
                    .padding(.vertical, 2)
                }
                .modifier(SettingsScrollEdgeCleanup())

                Rectangle().fill(VeilTheme.separator.opacity(0.85)).frame(height: 1)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(host.connection.statusColor)
                            .frame(width: 7, height: 7)
                        Text(host.connection.statusKey)
                            .layoutPriority(1)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 0)
                        if !host.hostVersion.isEmpty {
                            Text(verbatim: host.hostVersion)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(Text(verbatim: host.hostVersion))
                                .font(.system(size: 11.5).monospaced())
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    .padding(.horizontal, 6)

                    Button {
                        host.show(thread: "")
                        NotificationCenter.default.post(name: .veilShowOnboarding, object: nil)
                    } label: {
                        Label("settings.onboarding", systemImage: "sparkles")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle(cornerRadius: 6))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .frame(width: 232)
        .frame(maxHeight: .infinity)
        .background(VeilTheme.sidebar)
    }

    private func sidebarGroup(
        _ group: SettingsCategory.SidebarGroup,
        categories: [SettingsCategory]
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(group.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 9)
                .padding(.bottom, 2)
                .accessibilityAddTraits(.isHeader)

            ForEach(categories) { category in
                SettingsSidebarRow(
                    category: category,
                    selected: selectedCategory == category
                ) {
                    selectedCategory = category
                }
                .accessibilityIdentifier("settings.sidebar.\(category.rawValue)")
            }
        }
    }

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if filteredCategories.isEmpty {
                WindowDragArea()
                    .frame(height: topBarHeight)
                emptySearchState
            } else {
                Text(LocalizedStringKey(selectedCategory.titleKey))
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 28)
                    .padding(.top, 4)
                    .frame(maxWidth: .infinity, minHeight: max(52, topBarHeight), alignment: .leading)
                    .background(WindowDragArea())

                if selectedCategory == .models {
                    VStack(alignment: .leading, spacing: 14) {
                        if !hostConnected {
                            hostOfflineBanner
                        }
                        SettingsModelsSection()
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 4)
                    .padding(.bottom, 22)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .id(selectedCategory)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if !hostConnected && selectedCategory.sidebarGroup != .device {
                                hostOfflineBanner
                            }

                            switch selectedCategory {
                            case .appearance:
                                SettingsAppearanceSection()
                            case .models:
                                EmptyView()
                            case .proxy:
                                SettingsProxySection()
                            case .workflow:
                                SettingsWorkflowSection(
                                    settings: $hostSettings,
                                    hostConnected: hostConnected,
                                    loading: loadingHostSettings,
                                    save: saveHostSettings,
                                    retry: { host.retryNow() }
                                )
                            case .browser:
                                SettingsBrowserSection(
                                    settings: $hostSettings,
                                    hostConnected: hostConnected,
                                    loading: loadingHostSettings,
                                    save: saveHostSettings,
                                    revokeGrant: revokeSurfaceGrant,
                                    retry: { host.retryNow() },
                                    searchQuery: trimmedSearchQuery
                                )
                            case .surfaces:
                                SettingsSurfacesSection(
                                    settings: $hostSettings,
                                    hostConnected: hostConnected,
                                    loading: loadingHostSettings,
                                    save: saveHostSettings,
                                    revokeGrant: revokeSurfaceGrant,
                                    retry: { host.retryNow() }
                                )
                            case .notifications:
                                SettingsNotificationsSection()
                            case .shortcuts:
                                SettingsShortcutsSection()
                            case .projects:
                                SettingsProjectsSection(
                                    settings: hostSettings, save: saveHostSettings,
                                    hostConnected: hostConnected,
                                    loading: loadingHostSettings,
                                    retry: { host.retryNow() }
                                )
                            case .updates:
                                SettingsHostSection(page: .updates, settings: hostSettings, save: saveHostSettings)
                            case .host:
                                SettingsHostSection(page: .connection, settings: hostSettings, save: saveHostSettings)
                            case .phoneAccess:
                                SettingsPhoneAccessSection()
                            case .audit:
                                if hostConnected { AuditSettings() }
                            case .diagnostics:
                                SettingsHostSection(page: .diagnostics, settings: hostSettings, save: saveHostSettings)
                            }
                        }
                        .padding(.horizontal, 28)
                        .padding(.top, 4)
                        .padding(.bottom, 28)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .id(selectedCategory)
                    .modifier(SettingsScrollEdgeCleanup())
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VeilTheme.background)
    }

    private var emptySearchState: some View {
        VStack(spacing: 14) {
            ContentUnavailableView.search(text: trimmedSearchQuery)
                .fixedSize(horizontal: false, vertical: true)

            Button("picker.search.clear") {
                searchQuery = ""
            }
            .buttonStyle(SecondaryCapsuleStyle())
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onExitCommand {
            if !searchQuery.isEmpty {
                searchQuery = ""
            }
        }
    }

    private var hostOfflineBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundStyle(VeilTheme.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("settings.host_offline.title")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("settings.host_offline.desc")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("host.retry") { host.retryNow() }
                .buttonStyle(SecondaryCapsuleStyle())
        }
        .padding(12)
        .background(VeilTheme.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.warning.opacity(0.35)))
    }

    private func reloadHostSettings() async {
        guard host.connection == .connected else {
            hostSettings = nil
            loadingHostSettings = false
            return
        }
        let gen = settingsMutationGeneration
        loadingHostSettings = true
        let loaded = await host.loadSettings()
        if gen == settingsMutationGeneration {
            hostSettings = loaded
        }
        loadingHostSettings = false
    }

    private func saveHostSettings(_ next: VPHostSettings) {
        hostSettings = next
        settingsMutationGeneration &+= 1
        let gen = settingsMutationGeneration
        let previous = settingsMutationTask
        settingsMutationTask = Task {
            _ = await previous?.value
            if let saved = await host.saveSettings(next) {
                if gen == settingsMutationGeneration {
                    hostSettings = saved
                }
            } else if gen == settingsMutationGeneration {
                let reloaded = await host.loadSettings()
                if gen == settingsMutationGeneration {
                    hostSettings = reloaded
                }
            }
        }
    }

    private func revokeSurfaceGrant(kind: String, scope: String) {
        settingsMutationGeneration &+= 1
        let gen = settingsMutationGeneration
        let previous = settingsMutationTask
        settingsMutationTask = Task {
            _ = await previous?.value
            if let saved = await host.revokeSurfaceGrant(kind: kind, scope: scope) {
                if gen == settingsMutationGeneration {
                    hostSettings = saved
                }
            } else if gen == settingsMutationGeneration {
                let reloaded = await host.loadSettings()
                if gen == settingsMutationGeneration {
                    hostSettings = reloaded
                }
            }
        }
    }
}

// MARK: - Shared Settings Components

private struct SettingsSidebarRow: View {
    let category: SettingsCategory
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: category.icon)
                    .font(.system(size: 13))
                    .frame(width: 18)
                    .foregroundStyle(selected ? VeilTheme.link : VeilTheme.secondaryText)
                Text(LocalizedStringKey(category.titleKey))
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                selected ? VeilTheme.surfaceRaised : (hovering ? VeilTheme.rowHover : Color.clear),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(VeilTheme.border.opacity(0.6))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(LocalizedStringKey(category.subtitleKey))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering = $0 }
    }
}

struct SettingsScopeBadge: View {
    let scope: SettingsScope

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(scope.tint).frame(width: 5, height: 5)
            Text(scope.titleKey)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(scope.tint)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(scope.tint.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(scope.tint.opacity(0.24)))
    }
}

private struct SettingsChromeCleanup: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .scrollEdgeEffectHidden(true, for: .top)
        } else if #available(macOS 15.0, *) {
            content
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
                .toolbarBackground(.hidden, for: .windowToolbar)
        }
    }
}

private struct SettingsScrollEdgeCleanup: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .top)
        } else {
            content
        }
    }
}

struct SettingsCard<Content: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey?
    let scope: SettingsScope
    let requiresHost: Bool
    let hostConnected: Bool
    let loading: Bool
    let retry: (() -> Void)?
    @ViewBuilder let content: () -> Content

    init(
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        scope: SettingsScope,
        requiresHost: Bool = false,
        hostConnected: Bool = true,
        loading: Bool = false,
        retry: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.scope = scope
        self.requiresHost = requiresHost
        self.hostConnected = hostConnected
        self.loading = loading
        self.retry = retry
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                SettingsScopeBadge(scope: scope)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Rectangle().fill(VeilTheme.separator.opacity(0.75)).frame(height: 1)

            VStack(alignment: .leading, spacing: 14) {
                if requiresHost && !hostConnected {
                    HStack(spacing: 10) {
                        Text("settings.parallel.unavailable")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if let retry {
                            Button("host.retry", action: retry)
                                .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }
                    .padding(.vertical, 6)
                } else if requiresHost && loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("settings.loading")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    .padding(.vertical, 6)
                } else {
                    content()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.75)))
    }
}

struct SettingsRow<Control: View>: View {
    let title: LocalizedStringKey
    let icon: String?
    let description: LocalizedStringKey?
    @ViewBuilder let control: () -> Control

    init(
        _ title: LocalizedStringKey,
        icon: String? = nil,
        description: LocalizedStringKey? = nil,
        @ViewBuilder control: @escaping () -> Control
    ) {
        self.title = title
        self.icon = icon
        self.description = description
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 32, height: 32)
                    .foregroundStyle(VeilTheme.link)
                    .background(VeilTheme.badge.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if let description {
                    Text(description)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 10)
            control()
        }
    }
}
