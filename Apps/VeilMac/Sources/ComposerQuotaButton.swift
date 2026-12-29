import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ComposerQuotaButton: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance
    @State private var showing = false
    @State private var showingBack = false

    var body: some View {
        if let record = host.usage.record(for: provider), record.failure == nil,
           let account = record.response?.account, !account.usage.isEmpty || account.hasCredits {
            let window = account.usage.min { UsageMetrics.remainingPercent($0) < UsageMetrics.remainingPercent($1) }
            let remaining = window.map(UsageMetrics.remainingPercent)
            let label = summary(account, remaining: remaining)
            Button {
                showingBack = false
                showing.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "creditcard").font(.system(size: 13))
                    ViewThatFits(in: .horizontal) {
                        if let window, remaining != 0 {
                            HStack(spacing: 4) {
                                Text(verbatim: VeilLabels.usagePeriod(window))
                                label
                            }.fixedSize()
                        }
                        label.fixedSize()
                        if let remaining {
                            Text(verbatim: UsageMetrics.composerPercent(remaining)).fixedSize()
                        }
                    }
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .lineLimit(1)
                }
                .foregroundStyle(tint(account, remaining: remaining))
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(showing ? VeilTheme.rowSelected : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())
            .accessibilityIdentifier("composer.quota")
            .accessibilityLabel(Text("composer.quota.title"))
            .accessibilityValue(label)
            .help(Text("composer.quota.title"))
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("composer.quota.title").font(.headline)
                        Spacer()
                        if let date = record.fetchedAt {
                            Text("composer.context.updated \(date.formatted(date: .omitted, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        let action = showingBack ? Text("composer.quota.show_front") : Text("composer.quota.show_back")
                        Button { showingBack.toggle() } label: {
                            Image(systemName: "rectangle.landscape.rotate")
                                .frame(width: 24, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(HoverHighlightStyle())
                        .keyboardShortcut(.space, modifiers: [])
                        .accessibilityIdentifier("composer.quota.flip")
                        .accessibilityLabel(action)
                        .help(action)
                    }
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        ComposerQuotaCard(provider: provider, account: account, now: context.date, showingBack: showingBack)
                            .frame(maxHeight: 360)
                            .onTapGesture { showingBack.toggle() }
                    }
                }
                .padding(14)
                .frame(width: 336)
            }
        }
    }

    private func summary(_ account: VPAccountInfo, remaining: Double?) -> Text {
        guard let remaining else { return Text(verbatim: VeilLabels.creditBalance(account.credits)) }
        return remaining == 0 ? Text("usage.status.exhausted") : Text("usage.remaining \(UsageMetrics.composerPercent(remaining))")
    }

    private func tint(_ account: VPAccountInfo, remaining: Double?) -> Color {
        guard let remaining else {
            return UsageMetrics.isZeroBalance(account.credits) ? VeilTheme.danger : VeilTheme.added
        }
        return remaining == 0 ? VeilTheme.danger : remaining <= 10 ? VeilTheme.warning : VeilTheme.added
    }
}
