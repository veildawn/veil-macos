import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ThreadRunHistory: View {
    let monitor: ThreadProgressMonitor
    let connected: Bool
    @Binding var search: String
    @Binding var issuesOnly: Bool
    let reveal: (String) -> Void

    private var matches: [VPThreadDecisionEvent] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty && !issuesOnly { return monitor.history.events }
        return monitor.history.events.filter { item in
            if issuesOnly && !RunLabels.issue(item.action) { return false }
            return needle.isEmpty || [item.detail, RunLabels.action(item.action), RunLabels.source(item),
                                      "#" + String(item.ordinal), item.action, item.source]
                .contains { $0.localizedStandardContains(needle) }
        }
    }

    var body: some View {
        let events = matches
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    if monitor.loadingHistory && connected {
                        ProgressView().controlSize(.small).padding(16).frame(maxWidth: .infinity)
                    } else if events.isEmpty && (!monitor.history.events.isEmpty || (connected && monitor.failure == nil)) {
                        Text(monitor.history.events.isEmpty ? "run.idle" : "run.noMatches")
                            .foregroundStyle(VeilTheme.secondaryText).padding(16)
                    }
                    ForEach(events, id: \.position) { event in
                        eventRow(event)
                        Divider().padding(.leading, 42).padding(.trailing, 14)
                    }
                    if monitor.history.next != nil {
                        Button("run.older") { monitor.loadMore() }
                            .disabled(!connected || monitor.loadingMore)
                            .padding(16).frame(maxWidth: .infinity)
                    }
                } header: {
                    HStack(spacing: 10) {
                        LibrarySearchField(text: $search, placeholder: "run.searchHistory")
                        Toggle("run.issues", isOn: $issuesOnly).toggleStyle(.checkbox).font(.callout)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(VeilTheme.background)
                }
            }
        }
        .accessibilityIdentifier("run.history")
    }

    private func eventRow(_ event: VPThreadDecisionEvent) -> some View {
        let source = RunLabels.source(event)
        let time = Date(timeIntervalSince1970: Double(event.timeMs) / 1000)
        return HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: RunLabels.symbol(event.action))
                .foregroundStyle(RunLabels.color(event.action))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(verbatim: RunLabels.action(event.action))
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 2)
                    Text(time, format: .dateTime.hour().minute().second())
                        .font(.caption.monospacedDigit()).foregroundStyle(VeilTheme.secondaryText)
                        .help(Text(time, format: .dateTime.year().month().day().hour().minute().second()))
                }
                if !event.detail.isEmpty {
                    Text(verbatim: event.displayDetail)
                        .font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
                }
                HStack(spacing: 6) {
                    Text(verbatim: "#" + String(event.ordinal)).monospacedDigit()
                    if !source.isEmpty { Text(verbatim: source) }
                    if event.hasConfidence { Text(event.confidence, format: .percent) }
                    Spacer(minLength: 2)
                    if !event.itemID.isEmpty {
                        Button("run.locate") { reveal(event.itemID) }
                            .buttonStyle(.link).foregroundStyle(VeilTheme.link)
                    }
                }.font(.caption).foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }
}

private extension VPThreadDecisionEvent {
    var displayDetail: String {
        if ["checkPassed", "checkFailed"].contains(action), let exit = Int32(detail) {
            return String(localized: "run.exit") + " " + String(exit)
        }
        return HiddenControlVisuals.visualize(detail)
    }

    var position: UInt64 { UInt64(ordinal) << 32 | UInt64(index) }
}
