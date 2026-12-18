import SwiftUI
import VeilUI

enum BrowserSettingsPage: CaseIterable {
    case control, general, storage, downloads, sites

    var titleKey: String {
        switch self {
        case .control: "settings.browser.control.title"
        case .general: "settings.browser.general.title"
        case .storage: "settings.browser.storage"
        case .downloads: "settings.browser.downloads.title"
        case .sites: "settings.browser.sites"
        }
    }

    var searchKeys: [String] {
        switch self {
        case .control:
            ["settings.browser.component", "settings.browser.agent", "settings.browser.access_mode",
             "browser.install.button", "browser.update.auto", "settings.surface_grants.title"]
        case .general:
            ["settings.browser.web_links", "settings.browser.local_links", "surface.window.preference",
             "settings.browser.show_full_url", "settings.browser.annotation_screenshot",
             "settings.browser.edge_glow", "settings.browser.agent_cursor"]
        case .storage:
            ["settings.browser.profiles.title", "settings.browser.data.title", "settings.browser.data.clear_row",
             "settings.browser.history_row", "settings.browser.data.subtitle", "settings.browser.profiles.subtitle"]
        case .downloads:
            ["settings.browser.downloads.location", "settings.browser.downloads.history_row"]
        case .sites:
            ["settings.browser.site_settings", "settings.browser.webmcp", "settings.browser.permissions.title",
             "settings.browser.permissions.subtitle"]
        }
    }

    static func match(_ query: String) -> Self? {
        guard !query.isEmpty else { return nil }
        func matches(_ key: String) -> Bool {
            String(localized: String.LocalizationValue(key)).localizedCaseInsensitiveContains(query)
        }
        return allCases.first { matches($0.titleKey) }
            ?? allCases.first { $0.searchKeys.contains(where: matches) }
    }
}

extension View {
    func settingsFeatureBackground() -> some View {
        background {
            LinearGradient(colors: [VeilTheme.badge.opacity(0.12), .clear],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(VeilTheme.surface)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct SettingsEmptyState: View {
    let icon: String
    let title: LocalizedStringKey

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(VeilTheme.link)
                .frame(width: 56, height: 56)
                .background(VeilTheme.badge.opacity(0.09), in: Circle())
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.composerSecondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
    }
}
