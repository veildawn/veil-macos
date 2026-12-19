import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Group new sessions across providers, leaving updates and conflicts for individual review.
struct HistoryProjectPicker: View {
    typealias Project = HistoryImportSelection.Project
    let projects: [Project]
    let drivers: Set<String>
    let selected: Set<String>
    let toggle: (Set<String>) -> Void
    let browse: (HistoryImportSelection.Scope) -> Void
    @State private var query = ""

    private func eligible(_ project: Project) -> Set<String> {
        Set(project.sessions.lazy.filter { $0.state == .fresh && $0.canImport(using: drivers) }.map(\.sessionID))
    }

    var body: some View {
        let visible = projects.filter { query.isEmpty || $0.path.localizedStandardContains(query) }
        let ids = Set(visible.flatMap(eligible))
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                SessionImportIcon(size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text("history.import.byProject").font(.title2.weight(.semibold))
                    Text("history.import.summary \(String(visible.count)) \(String(visible.reduce(0) { $0 + $1.sessions.count }))")
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer()
                Button { browse(.all) } label: {
                    Label("history.import.everything", systemImage: "list.bullet")
                }
                .accessibilityIdentifier("history.import.sessions")
            }
            HStack(spacing: 12) {
                check(ids, label: Text(ids.isSubset(of: selected) && !ids.isEmpty
                                     ? "history.import.deselectVisible" : "history.import.selectVisible"))
                    .keyboardShortcut("a", modifiers: .command)
                    .accessibilityIdentifier("history.import.toggleProjects")
                Spacer()
                ImportSearch(text: $query, placeholder: "history.import.findProject").frame(width: 260)
            }
            Divider()
            ScrollView {
                LazyVStack(spacing: 4) {
                    if visible.isEmpty {
                        Text("history.import.noProject").foregroundStyle(VeilTheme.secondaryText).padding()
                    }
                    ForEach(visible) { project in
                        projectRow(project)
                    }
                }
            }
        }
        .padding(.horizontal, 24).padding(.top, 24)
    }

    private func check(_ ids: Set<String>, label: Text) -> some View {
        let all = !ids.isEmpty && ids.isSubset(of: selected)
        return Button { toggle(ids) } label: {
            HStack(spacing: 12) {
                ImportCheck(checked: all, mixed: !all && !selected.isDisjoint(with: ids))
                label.font(.system(size: 14, weight: .medium)).lineLimit(1)
            }
            .frame(height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(ids.isEmpty)
        .accessibilityAddTraits(all ? .isSelected : [])
    }

    private func projectRow(_ project: Project) -> some View {
        let ids = eligible(project)
        let fresh = project.sessions.filter { $0.state == .fresh }
        let origins = Set(project.sessions.compactMap { $0.historySource?.driver }).sorted()
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 0) {
                check(ids, label: projectName(project.path))
                Text(verbatim: shortPath(project.path)).font(.callout).foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1).truncationMode(.middle).padding(.leading, 28).help(project.path)
            }
            Spacer(minLength: 12)
            ForEach(origins, id: \.self) { driver in
                AgentLogo(driver, size: 20).help(VeilLabels.driver(driver))
            }
            if ids.count < fresh.count {
                Image(systemName: "exclamationmark.circle").foregroundStyle(VeilTheme.warning)
                    .help(Text("history.import.unavailable"))
            }
            Text("history.import.projectCount \(String(ids.count))")
                .monospacedDigit().foregroundStyle(VeilTheme.secondaryText).frame(width: 140, alignment: .trailing)
            if let newest = project.sessions.first {
                Text(Date(timeIntervalSince1970: Double(newest.updatedAtMs) / 1000), style: .relative)
                    .foregroundStyle(VeilTheme.secondaryText).frame(width: 130, alignment: .trailing).lineLimit(1)
            }
            Button { browse(.project(project.path)) } label: {
                Image(systemName: "chevron.right").frame(width: 28, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(Text("history.import.preview") + Text(" ") + projectName(project.path))
        }
        .padding(.vertical, 8).padding(.horizontal, 10)
        .background(!selected.isDisjoint(with: ids) ? VeilTheme.badge.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 10))
    }
}
