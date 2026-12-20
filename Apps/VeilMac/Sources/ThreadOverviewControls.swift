import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

private extension ThreadOverviewLayout.Section {
    var title: LocalizedStringKey {
        switch self {
        case .quota: "overview.quota"
        case .workspace: "panel.workspace"
        case .tools: "project.tools"
        case .overlap: "workspace.overlap.title"
        case .sources: "panel.sources"
        }
    }
}

private extension ThreadOverviewLayout.ButtonContent {
    var title: LocalizedStringKey {
        switch self {
        case .icon: "overview.icon"
        case .lowestQuota: "overview.lowest"
        case .modelQuota: "overview.prefer_model"
        case .modelName: "overview.model_name"
        case .branch: "inspector.branch"
        }
    }
}

struct OverviewCustomization: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var layout: ThreadOverviewLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("overview.customize_title").font(.headline)
            Picker("overview.button", selection: $layout.button) {
                ForEach(ThreadOverviewLayout.ButtonContent.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            Divider()
            Text("overview.sections").font(.subheadline.weight(.semibold))
            ForEach(layout.order, id: \.self) { section in
                HStack {
                    Toggle(section.title, isOn: Binding(
                        get: { !layout.hidden.contains(section) },
                        set: { enabled in
                            if enabled { layout.hidden.remove(section) }
                            else { layout.hidden.insert(section) }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    Spacer()
                    Button { layout.move(section, by: -1) } label: {
                        Label("trees.earlier", systemImage: "chevron.up").frame(width: 22, height: 20)
                    }
                    .disabled(section == layout.order.first)
                    .help(Text("trees.earlier"))
                    Button { layout.move(section, by: 1) } label: {
                        Label("trees.later", systemImage: "chevron.down").frame(width: 22, height: 20)
                    }
                    .disabled(section == layout.order.last)
                    .help(Text("trees.later"))
                }
                .buttonStyle(HoverHighlightStyle())
                .labelStyle(.iconOnly)
            }
            Text("overview.shared_layout")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button("overview.reset") { layout = ThreadOverviewLayout() }
                Spacer()
                Button("action.done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 340)
    }
}

@MainActor
private struct OverviewUsage {
    let provider: VPProviderInstance?
    let record: UsageRecord?
    let quota: ModelQuota

    init(thread: VPThreadSummary, host: HostStore) {
        let selection = thread.selection
        provider = host.shell.providers[selection.instanceID]
        record = host.isConnected ? provider.flatMap { host.usage.record(for: $0) } : nil
        quota = ModelQuota(selection: selection, provider: provider, windows: record?.response?.account.usage ?? [])
    }

    var modelName: String {
        quota.modelName.isEmpty ? String(localized: "composer.model.default") : quota.modelName
    }

    func title(_ window: VPUsageWindow) -> String {
        var labeled = window
        labeled.scope = window.scope.isEmpty ? String(localized: "overview.shared") : String(localized: "composer.model")
        return VeilLabels.usagePeriod(labeled)
    }
}

struct ThreadOverviewButton: View {
    @Environment(HostStore.self) private var host
    @AppStorage(ThreadOverviewLayout.storageKey) private var layout = ThreadOverviewLayout()
    @State private var customizing = false
    let thread: VPThreadSummary
    let active: Bool
    let action: () -> Void

    var body: some View {
        let label = buttonLabel
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.grid.1x2").font(.system(size: 13))
                if let label {
                    ViewThatFits(in: .horizontal) {
                        if let remaining = label.remaining {
                            HStack(spacing: 5) {
                                Circle().stroke(VeilTheme.secondaryText.opacity(0.25), lineWidth: 2)
                                    .overlay {
                                        Circle().trim(from: 0, to: remaining / 100)
                                            .stroke(UsageMetrics.quotaTint(remaining), lineWidth: 2)
                                            .rotationEffect(.degrees(-90))
                                    }
                                    .frame(width: 10, height: 10)
                                label.text
                            }
                            Text("usage.remaining \(UsageMetrics.composerPercent(remaining))")
                        } else {
                            label.text.truncationMode(.middle).frame(maxWidth: 140)
                        }
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(label.tint)
                    .monospacedDigit()
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 6)
            .frame(minWidth: 28, minHeight: 26)
            .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.secondaryText)
            .background(active ? VeilTheme.rowSelected : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .help(Text("menu.toggle_overview"))
        .accessibilityLabel(Text("menu.toggle_overview"))
        .accessibilityValue(label?.text ?? Text(verbatim: ""))
        .contextMenu {
            Button("overview.customize_title") { customizing = true }
        }
        .popover(isPresented: $customizing) { OverviewCustomization(layout: $layout) }
    }

    private struct ButtonLabel {
        let text: Text
        var remaining: Double?
        var tint: Color {
            guard let remaining, remaining <= 15 else { return VeilTheme.primaryText }
            return UsageMetrics.quotaTint(remaining)
        }
    }

    private var buttonLabel: ButtonLabel? {
        switch layout.button {
        case .icon:
            return nil
        case .branch:
            return thread.branch.isEmpty ? nil : ButtonLabel(text: Text(verbatim: thread.branch))
        case .modelName:
            return ButtonLabel(text: Text(verbatim: OverviewUsage(thread: thread, host: host).modelName))
        case .lowestQuota, .modelQuota:
            let usage = OverviewUsage(thread: thread, host: host)
            guard let window = usage.quota.summary(preferModel: layout.button == .modelQuota) else {
                return ButtonLabel(text: Text("overview.no_value"))
            }
            let remaining = UsageMetrics.remainingPercent(window)
            let percent = UsageMetrics.composerPercent(remaining)
            return ButtonLabel(text: Text("overview.summary \(usage.title(window)) \(percent)"), remaining: remaining)
        }
    }
}

struct OverviewQuotaSection: View {
    @Environment(HostStore.self) private var host
    let thread: VPThreadSummary

    var body: some View {
        let usage = OverviewUsage(thread: thread, host: host)
        let now = Date()
        PanelSection(title: "overview.quota") {
            HStack(spacing: 6) {
                AgentLogo(usage.provider?.driver ?? thread.driver, size: 14)
                Text(verbatim: usage.modelName).fontWeight(.medium).lineLimit(1)
                Spacer(minLength: 0)
                if let provider = usage.provider {
                    Text(verbatim: VeilLabels.instance(provider))
                        .lineLimit(1).foregroundStyle(.secondary)
                    if host.isConnected && provider.canQueryUsage {
                        Button { host.usage.refresh(provider: provider) } label: {
                            Label("usage.action.refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.plain)
                        .labelStyle(.iconOnly)
                        .help(Text("usage.action.refresh"))
                        .disabled(usage.record?.loading == true)
                    }
                }
            }
            .font(.system(size: 12))
            if let failure = usage.record?.failure {
                Text(verbatim: failure.localizedMessage).foregroundStyle(.secondary)
            } else if usage.record?.loading == true && usage.record?.response == nil {
                Text("usage.loading").foregroundStyle(.secondary)
            } else if usage.quota.windows.isEmpty {
                Text("overview.unavailable").foregroundStyle(.secondary)
            } else {
                ForEach(Array(usage.quota.windows.enumerated()), id: \.offset) { _, window in
                    UsageWindowRow(window: window, now: now, overviewTitle: usage.title(window))
                }
            }
            if let lowest = usage.quota.summary(preferModel: false) {
                let left = UsageMetrics.remainingPercent(lowest)
                if left == 0 {
                    Text("overview.exhausted \(usage.title(lowest))").foregroundStyle(VeilTheme.danger)
                } else if left <= 15 {
                    Text("overview.low \(usage.title(lowest))").foregroundStyle(VeilTheme.warning)
                }
            }
        }
        .font(.system(size: 12))
    }
}
