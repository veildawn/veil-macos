import SwiftUI
import VeilClientRuntime
import VeilUI

/// Menu bar status item preferences (MAC-02) and customizable keyboard shortcuts (MAC-04).
struct SettingsShortcutsSection: View {
    @Environment(HostStore.self) private var host
    @AppStorage(MenuBarPreferences.hideDockIconKey) private var hideDockIcon = false
    @AppStorage(MenuBarPreferences.showUsageAttentionKey) private var showUsageAttention = true

    private struct ShortcutItem: Identifiable {
        let id: String
        let titleKey: LocalizedStringKey
    }

    private func group(_ title: LocalizedStringKey, icon: String, _ items: [ShortcutItem]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.link)
                .accessibilityAddTraits(.isHeader)
            ForEach(items) { item in
                HStack(spacing: 8) {
                    Text(item.titleKey)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if item.id == "settings" {
                        Text(verbatim: "⌘,").shortcutKeyStyle()
                    } else {
                        ShortcutPicker(id: item.id)
                            .accessibilityLabel(Text(item.titleKey))
                    }
                }
                .frame(minHeight: 27)
            }
        }
    }

    private var previewOverview: AccountUsageOverview {
        AccountUsageOverview.build(
            providers: Array(host.shell.providers.values),
            records: host.usage.records
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard(
                title: "settings.shortcuts.list",
                subtitle: "shortcut.customize",
                scope: .device
            ) {
                HStack(alignment: .top, spacing: 22) {
                    VStack(alignment: .leading, spacing: 18) {
                        group("settings.shortcuts.group.navigation", icon: "location", [
                            .init(id: "home", titleKey: "menu.home"),
                            .init(id: "title", titleKey: "palette.title"),
                            .init(id: "board", titleKey: "menu.board"),
                            .init(id: "scheduled", titleKey: "menu.scheduled"),
                        ])
                        group("settings.shortcuts.group.window", icon: "macwindow", [
                            .init(id: "new_thread", titleKey: "menu.new_thread"),
                            .init(id: "new_window", titleKey: "menu.new_window"),
                        ])
                    }
                    .frame(maxWidth: .infinity)
                    Divider()
                    VStack(alignment: .leading, spacing: 18) {
                        group("settings.shortcuts.group.layout", icon: "rectangle.split.3x1", [
                            .init(id: "toggle_sidebar", titleKey: "menu.toggle_sidebar"),
                            .init(id: "toggle_panel", titleKey: "menu.toggle_panel"),
                            .init(id: "toggle_terminal", titleKey: "menu.toggle_terminal"),
                            .init(id: "toggle_split", titleKey: "menu.toggle_split"),
                        ])
                        group("settings.shortcuts.group.app", icon: "app", [
                            .init(id: "find", titleKey: "menu.find"),
                            .init(id: "settings", titleKey: "rail.settings"),
                        ])
                    }
                    .frame(maxWidth: .infinity)
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            QuickEntrySettings()

            SettingsCard(
                title: "settings.menubar",
                subtitle: "settings.menubar.explain",
                scope: .device
            ) {
                SettingsRow(
                    "settings.menubar.hide_dock",
                    description: "settings.menubar.hide_dock.desc"
                ) {
                    Toggle("settings.menubar.hide_dock", isOn: $hideDockIcon)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                SettingsRow(
                    "settings.menubar.show_usage",
                    description: "settings.menubar.show_usage.desc"
                ) {
                    Toggle("settings.menubar.show_usage", isOn: $showUsageAttention)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                HStack {
                    Text("settings.menubar.preview")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Image(systemName: "circle.hexagongrid")
                            .font(.system(size: 12))
                        let running = Int(host.shell.counts.running)
                        let needsYou = Int(host.shell.counts.needsYou)
                        let attention = showUsageAttention ? max(1, previewOverview.attentionCount) : 0
                        if showUsageAttention {
                            Text("menubar.label.with_attention \(running) \(needsYou) \(attention)")
                                .font(.system(size: 12).monospacedDigit())
                        } else {
                            Text("menubar.label \(running) \(needsYou)")
                                .font(.system(size: 12).monospacedDigit())
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }
        }
    }
}
