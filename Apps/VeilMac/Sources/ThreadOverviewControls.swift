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
            OverviewSectionList(layout: $layout)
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

private struct OverviewSectionList: View {
    @Binding var layout: ThreadOverviewLayout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var drag: (index: Int, distance: CGFloat)?
    private let rowHeight: CGFloat = 32

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(layout.order.enumerated()), id: \.element) { index, section in
                let lifted = drag?.index == index
                let displacement = offset(for: index)
                HStack(spacing: 0) {
                    Toggle(section.title, isOn: Binding(
                        get: { !layout.hidden.contains(section) },
                        set: { enabled in
                            if enabled { layout.hidden.remove(section) }
                            else { layout.hidden.insert(section) }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .accessibilityAction(named: Text("trees.earlier")) { layout.move(section, by: -1) }
                    .accessibilityAction(named: Text("trees.later")) { layout.move(section, by: 1) }

                    Image(systemName: "line.3.horizontal")
                        .foregroundStyle(lifted ? VeilTheme.accent : VeilTheme.secondaryText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .contentShape(Rectangle())
                        .help(Text("overview.reorder"))
                        .accessibilityHidden(true)
                        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                            .updating($drag) { value, state, _ in
                                state = (index, value.translation.height)
                            }
                            .onEnded { value in
                                let steps = destination(from: index, distance: value.translation.height) - index
                                if steps != 0 { layout.move(section, by: steps) }
                            })
                }
                .frame(height: rowHeight)
                .background {
                    if lifted {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(VeilTheme.rowSelected)
                            .padding(.horizontal, -8)
                    }
                }
                .zIndex(lifted ? 1 : 0)
                .offset(y: displacement)
                .animation(reduceMotion || lifted || drag == nil ? nil : .easeOut(duration: 0.13), value: displacement)
            }
        }
    }

    private func destination(from index: Int, distance: CGFloat) -> Int {
        min(layout.order.count - 1, max(0, index + Int((distance / rowHeight).rounded())))
    }

    // Only preview the gap during the gesture. Cancellation leaves preferences untouched.
    private func offset(for index: Int) -> CGFloat {
        guard let drag else { return 0 }
        if index == drag.index {
            let first = -CGFloat(index) * rowHeight
            let last = CGFloat(layout.order.count - 1 - index) * rowHeight
            return min(last, max(first, drag.distance))
        }
        let target = destination(from: drag.index, distance: drag.distance)
        if index > drag.index && index <= target { return -rowHeight }
        if index < drag.index && index >= target { return rowHeight }
        return 0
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
