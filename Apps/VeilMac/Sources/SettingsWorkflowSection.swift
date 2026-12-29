import SwiftUI
import VeilProtocol
import VeilUI

/// Thread execution limits (MA-01), reply language (I18N-08), and local new-thread defaults.
struct SettingsWorkflowSection: View {
    @Environment(HostStore.self) private var host
    @State private var showDecision = false
    @State private var showOrchestration = false
    @Binding var settings: VPHostSettings?
    let hostConnected: Bool
    let loading: Bool
    let save: (VPHostSettings) -> Void
    let retry: () -> Void

    @AppStorage("new.last.mode") private var defaultModeRaw = VPRuntimeMode.autoAcceptEdits.rawValue
    @AppStorage("new.last.worktree") private var defaultWorktree = false

    private static let selectableModes: [VPRuntimeMode] = [
        .supervised,
        .autoAcceptEdits,
        .auto,
        .fullAccess,
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard(
                title: "settings.thread_defaults",
                subtitle: "settings.thread_defaults.explain",
                scope: .device
            ) {
                SettingsRow(
                    "settings.thread_defaults.mode",
                    description: "settings.thread_defaults.mode.desc"
                ) {
                    Picker("settings.thread_defaults.mode", selection: $defaultModeRaw) {
                        ForEach(Self.selectableModes, id: \.rawValue) { mode in
                            Text(verbatim: VeilLabels.mode(mode)).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }

                Divider().overlay(VeilTheme.separator)

                SettingsRow(
                    "settings.thread_defaults.workspace",
                    description: "settings.thread_defaults.workspace.desc"
                ) {
                    Picker("settings.thread_defaults.workspace", selection: $defaultWorktree) {
                        Text("new.workspace.main").tag(false)
                        Text("new.workspace.worktree").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }

            SettingsCard(title: "settings.delivery", subtitle: "settings.delivery.desc", scope: .host,
                         requiresHost: true, hostConnected: hostConnected, loading: loading, retry: retry) {
                if let settings {
                    SettingsRow("settings.delivery.mode", description: "settings.delivery.mode.desc") {
                        Picker("settings.delivery.mode", selection: Binding(get: { settings.defaultDelivery }, set: { delivery in
                            var next = settings
                            next.defaultDelivery = delivery
                            save(next)
                        })) {
                            Text("composer.queue").tag(VPDelivery.queue)
                            Text("composer.steer").tag(VPDelivery.steer)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 170)
                    }
                }
            }

            SettingsCard(title: "settings.quota", subtitle: "settings.quota.desc", scope: .host,
                         requiresHost: true, hostConnected: hostConnected, loading: loading, retry: retry) {
                if let settings {
                    SettingsRow("settings.quota.switch", description: "settings.quota.switch.desc") {
                        Toggle("settings.quota.switch", isOn: Binding(get: { settings.autoSwitchAccount }, set: { enabled in
                            var next = settings
                            next.autoSwitchAccount = enabled
                            save(next)
                        }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(!settings.hasAutoSwitchAccount)
                    }
                }
            }

            SettingsCard(
                title: "settings.parallel",
                subtitle: "settings.parallel.explain",
                scope: .host,
                requiresHost: true,
                hostConnected: hostConnected,
                loading: loading,
                retry: retry
            ) {
                if let settings {
                    SettingsRow(
                        "settings.parallel.global",
                        description: "settings.parallel.global.desc"
                    ) {
                        concurrencyControl(value: settings.globalConcurrency, field: \.globalConcurrency)
                    }

                    Divider().overlay(VeilTheme.separator)

                    SettingsRow(
                        "settings.parallel.project",
                        description: "settings.parallel.project.desc"
                    ) {
                        concurrencyControl(value: settings.perProjectConcurrency, field: \.perProjectConcurrency)
                    }
                }
            }

            if host.isConnected {
                SettingsCard(title: "orchestration.title", subtitle: "orchestration.description", scope: .host) {
                    if let settings, settings.hasSummaryMode {
                        VStack(alignment: .leading, spacing: 8) {
                            SettingsRow("summary.mode", description: summaryDescription(settings)) {
                                Picker("summary.mode", selection: Binding(get: { settings.summaryMode }, set: { mode in
                                    var next = settings
                                    next.summaryMode = mode
                                    save(next)
                                })) {
                                    if settings.hasSummaryModelState {
                                        Text("summary.auto").tag("device")
                                        Text("summary.apple").tag("apple")
                                        Text("summary.qwen").tag("qwen")
                                    } else {
                                        Text("summary.device").tag("device")
                                    }
                                    Text("summary.utility").tag("utility")
                                    Text("summary.off").tag("off")
                                }.labelsHidden()
                            }
                            if settings.hasSummaryModelState, ["device", "qwen"].contains(settings.summaryMode) {
                                SummaryModelRow(settings: $settings)
                            }
                            if settings.summaryMode == "utility" {
                                Text("summary.cost").font(.callout).foregroundStyle(.orange)
                            }
                        }
                        Divider().overlay(VeilTheme.separator)
                    }
                    SettingsRow("decision.title") {
                        Button("orchestration.configure") { showDecision = true }
                            .sheet(isPresented: $showDecision) { ThreadDecisionSettings() }
                    }
                    Divider().overlay(VeilTheme.separator)
                    SettingsRow("orchestration.roles") {
                        Button("orchestration.configure") { showOrchestration = true }
                            .sheet(isPresented: $showOrchestration) { OrchestrationEditor() }
                    }
                }
            }

            SettingsCard(
                title: "settings.reply_language",
                subtitle: "settings.reply_language.explain",
                scope: .host,
                requiresHost: true,
                hostConnected: hostConnected,
                loading: loading,
                retry: retry
            ) {
                if settings != nil {
                    let language = Picker("settings.reply_language.label", selection: replyLanguageBinding) {
                        Text("settings.reply_language.system").tag(VPReplyLanguage.system)
                        Text("settings.reply_language.zh_hans").tag(VPReplyLanguage.zhHans)
                        Text("settings.reply_language.en").tag(VPReplyLanguage.en)
                        Text("settings.reply_language.match").tag(VPReplyLanguage.matchUser)
                    }
                    .labelsHidden()
                    ViewThatFits(in: .horizontal) {
                        SettingsRow("settings.reply_language.label") {
                            language.pickerStyle(.segmented).fixedSize()
                        }
                        SettingsRow("settings.reply_language.label") {
                            language.pickerStyle(.menu).fixedSize()
                        }
                    }
                }
            }
        }
    }

    private func concurrencyControl(value: UInt32, field: WritableKeyPath<VPHostSettings, UInt32>) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(value)")
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(VeilTheme.primaryText)
                .frame(minWidth: 32, minHeight: 22)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
            Stepper("", value: concurrencyBinding(field), in: 1...16)
                .labelsHidden()
        }
    }

    private func summaryDescription(_ value: VPHostSettings) -> LocalizedStringKey? {
        switch value.summaryMode {
        case "device" where value.hasSummaryModelState: "summary.download.detail"
        case "apple", "device": "summary.detail"
        case "qwen": value.summaryModelState == "ready" ? "summary.detail" : "summary.qwen.setup"
        default: nil
        }
    }

    private func concurrencyBinding(_ field: WritableKeyPath<VPHostSettings, UInt32>) -> Binding<Int> {
        Binding(
            get: { Int(settings?[keyPath: field] ?? 1) },
            set: { value in
                guard var next = settings else { return }
                next[keyPath: field] = UInt32(value)
                save(next)
            }
        )
    }

    private var replyLanguageBinding: Binding<VPReplyLanguage> {
        Binding(
            get: {
                let raw = settings?.replyLanguage ?? .unspecified
                return raw == .unspecified ? .system : raw
            },
            set: { value in
                guard var next = settings else { return }
                next.replyLanguage = value
                save(next)
            }
        )
    }
}

private struct SummaryModelRow: View {
    @Environment(HostStore.self) private var host
    @Binding var settings: VPHostSettings?
    @State private var updating = false

    var body: some View {
        let state = settings?.summaryModelState ?? ""
        HStack(spacing: 8) {
            Image(systemName: "arrow.turn.down.right")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            if settings?.summaryMode == "device" {
                Text("summary.qwen").foregroundStyle(VeilTheme.secondaryText)
            }
            switch state {
            case "ready":
                Label("summary.installed", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                Button("summary.remove") { update(false) }
            case "downloading":
                let progress = Double(settings?.summaryModelPercent ?? 0) / 100
                ProgressView(value: progress).frame(width: 100)
                Text(progress, format: .percent).monospacedDigit()
                Button("summary.cancel") { update(false) }
            default:
                Button { update(true) } label: {
                    Label("summary.download", systemImage: "arrow.down.circle")
                }
                if state == "failed" {
                    Text("summary.failed").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .buttonStyle(.link)
        .disabled(updating)
        .task(id: state) {
            guard state == "downloading" else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if let latest = await host.loadSettings(), !Task.isCancelled,
                   settings?.summaryModelState == state {
                    settings?.summaryModelState = latest.summaryModelState
                    settings?.summaryModelPercent = latest.summaryModelPercent
                }
            }
        }
    }

    private func update(_ install: Bool) {
        updating = true
        Task {
            defer { updating = false }
            if let latest = await host.call(.settingsPut, VPSettingsPutRequest.with({ $0.installSummaryModel = install })) {
                settings?.summaryModelState = latest.summaryModelState
                settings?.summaryModelPercent = latest.summaryModelPercent
            }
        }
    }
}
