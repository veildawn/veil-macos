import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Listen inside the scroll view so a gesture in another window, in the
/// conversation, or in a nested preview never interrupts sidebar navigation.
/// The AppKit notification also covers macOS 14, before onScrollPhaseChange.
private struct SidebarScrollStart: NSViewRepresentable {
    var action: () -> Void

    final class Anchor: NSView {
        var action: (() -> Void)?

        @objc func willScroll(_ notification: Notification) {
            guard let scroll = notification.object as? NSScrollView, scroll === enclosingScrollView else { return }
            action?()
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        NotificationCenter.default.addObserver(view, selector: #selector(Anchor.willScroll),
                                               name: NSScrollView.willStartLiveScrollNotification, object: nil)
        return view
    }

    func updateNSView(_ nsView: Anchor, context: Context) { nsView.action = action }
}

/// Apply to the content of the sidebar scroll view.
/// Observe the selected row here so a keyboard move doesn't refilter the
/// directory. Live updates can change a row's section without changing its ID.
struct SidebarSelectionReveal: ViewModifier {
    enum Position: Equatable {
        case result(Int)
        case thread(SidebarSections.Position, expandedProjects: String)
    }

    let proxy: ScrollViewProxy
    let selectedID: () -> String?
    let position: (String) -> Position?
    @State private var following = true
    @State private var last: Target?

    private struct Target: Equatable {
        let id: String
        let position: Position
    }

    func body(content: Content) -> some View {
        let target = selectedID().flatMap { id in position(id).map { Target(id: id, position: $0) } }
        content
            .background { SidebarScrollStart { following = false }.frame(width: 0, height: 0) }
            .onChange(of: target?.id) { following = true }
            .task(id: target) {
                guard let target else { last = nil; return }
                // The lazy stack can still have its previous ordering during
                // onChange. Let it apply the new IDs and cancel stale jumps.
                await Task.yield()
                guard !Task.isCancelled, following, selectedID() == target.id else { return }
                let previous = last
                last = target
                var movedSection = false
                if let previous, previous.id == target.id,
                   case let .thread(old, oldProjects) = previous.position,
                   case let .thread(new, newProjects) = target.position {
                    // The reader clicked a disclosure. Keep its header under
                    // the pointer even if the selection moved into Recent.
                    guard oldProjects == newProjects else { return }
                    movedSection = old.section != new.section
                }
                proxy.scrollTo(target.id)
                // Moving between two ForEach containers can briefly resolve
                // the old scroll target. Recheck only this transition.
                guard movedSection else { return }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard !Task.isCancelled, following, selectedID() == target.id else { return }
                proxy.scrollTo(target.id)
            }
    }
}

@MainActor @Observable
final class SidebarThreadSearch {
    struct Request: Equatable {
        let needle: String
        let filter: SidebarFilter
        let revision: UInt64
        let remote: Bool
    }

    var query = "" {
        didSet {
            if oldValue.trimmingCharacters(in: .whitespacesAndNewlines) != needle {
                highlight = nil
                cancelMoves()
            }
        }
    }
    var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    // Arrow keys and the scroll target share one cursor. Resolve its ID
    // back to an index only when a live result set actually changes.
    private struct Highlight: Equatable {
        let id: String
        let index: Int
    }
    private var highlight: Highlight?
    var highlightedID: String? { highlight?.id }
    var highlightedIndex: Int? { highlight?.index }
    private(set) var hits: [String: VPThreadSearchMatch] = [:]
    private(set) var matchedQuery: String?
    private(set) var request: Request?
    private(set) var ids: [String] = []
    @ObservationIgnored private var lookup: (needle: String, snapshot: UUID, task: Task<SidebarSearch.Labels?, Never>)?
    @ObservationIgnored private var pendingMoves: (filter: SidebarFilter, steps: [Int])?

    func cancelMoves() { pendingMoves = nil }

    func cancelLookup() {
        lookup?.task.cancel()
        lookup = nil
    }

    func reset() {
        cancelLookup()
        cancelMoves()
        query = ""
        highlight = nil
        hits = [:]
        matchedQuery = nil
        request = nil
        ids = []
    }

    func remoteQuery(connected: Bool) -> String? {
        let text = needle
        return connected && !text.isEmpty && text.utf8.count <= 512 && !text.contains("\0") ? text : nil
    }

    func awaitingRemote(connected: Bool) -> Bool {
        guard let remote = remoteQuery(connected: connected) else { return false }
        return matchedQuery != remote || (!hits.isEmpty && request?.remote != true)
    }

    func fetch(_ text: String?, host: HostStore) async {
        guard !Task.isCancelled else { return }
        hits = [:]
        matchedQuery = nil
        guard let text else { return }
        do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
        let response: VPThreadSearchResponse? = await host.call(.threadSearch, VPThreadSearchRequest.with { $0.query = text })
        guard !Task.isCancelled, needle == text else { return }
        hits = Dictionary((response?.matches ?? []).compactMap { match in
            let id = match.thread.id
            guard !id.isEmpty, !TeamPlan.isChat(host.shell[thread: id] ?? match.thread) else { return nil }
            return (id, match)
        }, uniquingKeysWith: { first, _ in first })
        matchedQuery = text
    }

    func refresh(_ key: Request, index: SidebarIndex) async {
        guard !Task.isCancelled, index.searchRevision(for: key.filter) == key.revision else { return }
        // A later delta can reuse an in-flight scan. The result merge checks
        // the latest names and branches for any rows edited in the meantime.
        if lookup?.needle != key.needle || lookup?.snapshot != index.search.snapshotID {
            cancelLookup()
            if !key.needle.isEmpty {
                let catalog = index.search
                let untitled = VeilLabels.string("thread.untitled")
                lookup = (key.needle, catalog.snapshotID, Task.detached(priority: .userInitiated) {
                    catalog.matchingLabels(query: key.needle, untitled: untitled)
                })
            }
        }
        let labels = await lookup?.task.value
        guard !Task.isCancelled, key.needle.isEmpty || labels != nil,
              index.searchRevision(for: key.filter) == key.revision else { return }
        let catalog = index.search
        let hits = key.remote ? self.hits : [:]
        let worker = Task.detached(priority: .userInitiated) {
            catalog.matches(labels: labels, filter: key.filter, hits: hits)
        }
        let matches = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, key.needle == needle, index.searchRevision(for: key.filter) == key.revision else { return }
        if !isCurrent(key.filter) { highlight = nil }
        if ids != matches {
            if let id = highlightedID {
                highlight = matches.firstIndex(of: id).map { Highlight(id: id, index: $0) }
            }
            ids = matches
        }
        if let pendingMoves, pendingMoves.filter == key.filter, !matches.isEmpty {
            moveHighlight(pendingMoves.steps)
            cancelMoves()
        }
        request = key
    }

    func isCurrent(_ filter: SidebarFilter) -> Bool {
        request?.needle == needle && request?.filter == filter
    }

    func move(_ step: Int, filter: SidebarFilter, host: HostStore) -> KeyPress.Result {
        guard !needle.isEmpty || filter != .all else { return .ignored }
        // Edits, arrows and Return can arrive in the same event cycle.
        // Apply each direction in order, including reversals at the ends.
        if !isCurrent(filter) || request?.revision != host.shell.sidebar.searchRevision(for: filter)
            || (ids.isEmpty && awaitingRemote(connected: host.isConnected)) {
            if pendingMoves?.filter != filter { pendingMoves = (filter, []) }
            pendingMoves?.steps.append(step)
            return .handled
        }
        guard !ids.isEmpty else { return .ignored }
        moveHighlight([step])
        return .handled
    }

    private func moveHighlight(_ steps: [Int]) {
        var index = highlightedIndex
        for step in steps {
            index = index.map { min(ids.count - 1, max(0, $0 + step)) } ?? (step < 0 ? ids.count - 1 : 0)
        }
        if let index { highlight = Highlight(id: ids[index], index: index) }
    }

    func selectionChanged(to id: String?) {
        cancelMoves()
        if highlightedID != id { highlight = nil }
    }

    func open(_ id: String, host: HostStore, window: WindowModel) {
        if let live = host.shell[thread: id] {
            guard !TeamPlan.isChat(live) else { return }
        } else {
            guard let match = hits[id], matchedQuery == needle else { return }
            _ = host.threadStore(for: id, fallback: match.thread)
        }
        window.go(.thread(id))
    }
}

struct SidebarSearchField: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Bindable var search: SidebarThreadSearch
    let filter: SidebarFilter
    let close: () -> Void
    @FocusState private var focused: Bool
    @State private var submitted: (text: String, filter: SidebarFilter, selection: String?)?

    private enum Submission: Equatable { case cancel, open(String) }

    // Return may arrive in the same event cycle as the last keystroke.
    // Honor it once, and only for the query the user submitted.
    private var submission: Submission? {
        guard let submitted else { return nil }
        guard focused, !window.hasMarkedText, submitted.text == search.needle, submitted.filter == filter,
              submitted.selection == window.selectedThread else { return .cancel }
        guard search.isCurrent(filter), search.request?.revision == host.shell.sidebar.searchRevision(for: filter) else { return nil }
        if let id = search.highlightedID ?? search.ids.first { return .open(id) }
        if search.awaitingRemote(connected: host.isConnected) { return nil }
        return .cancel
    }

    var body: some View {
        let remote = search.remoteQuery(connected: host.isConnected)
        TextField(host.isConnected ? String(localized: "sidebar.search.all") : String(localized: "sidebar.search.placeholder"),
                  text: $search.query)
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
            .accessibilityIdentifier("sidebar.search.field")
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(keys: [.upArrow, .downArrow, .escape]) { key in
                guard !window.hasMarkedText, key.modifiers.intersection([.option, .command, .shift, .control]).isEmpty else { return .ignored }
                if key.key == .escape { close(); return .handled }
                return search.move(key.key == .upArrow ? -1 : 1, filter: filter, host: host)
            }
            .onSubmit {
                guard !window.hasMarkedText, !search.needle.isEmpty || filter != .all else { return }
                submitted = (search.needle, filter, window.selectedThread)
            }
            .onChange(of: submission) { _, result in
                guard let result else { return }
                submitted = nil
                if case let .open(id) = result { search.open(id, host: host, window: window) }
            }
            .onChange(of: focused) { if !focused { search.cancelMoves() } }
            .onChange(of: filter) { search.cancelMoves() }
            .onDisappear { search.cancelMoves() }
            .onChange(of: window.selectedThread) { _, id in search.selectionChanged(to: id) }
            .task(id: remote) { await search.fetch(remote, host: host) }
    }
}

struct SidebarSearchRows: View {
    private struct ResultsID: Hashable {
        let needle: String
        let filter: SidebarFilter
    }

    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let search: SidebarThreadSearch
    let filter: SidebarFilter

    var body: some View {
        let remote = search.remoteQuery(connected: host.isConnected)
        let key = SidebarThreadSearch.Request(needle: search.needle, filter: filter, revision: host.shell.sidebar.searchRevision(for: filter),
                                              remote: remote != nil && search.matchedQuery == remote && !search.hits.isEmpty)
        let ids = search.isCurrent(filter) ? search.ids : []
        let waiting = search.request != key || (remote != nil && search.matchedQuery != remote)
        let hits = key.remote ? search.hits : [:]
        LazyVStack(alignment: .leading, spacing: 2) {
            if filter != .all {
                SectionHeader(title: filter == .running ? "sidebar.filter.running" : "sidebar.filter.needs_you") {
                    Text(verbatim: String(ids.count))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            if ids.isEmpty {
                if waiting {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 8)
                } else {
                    Text("sidebar.recent.no_match").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                }
            }
            ForEach(ids, id: \.self) { id in
                let match = hits[id]
                VStack(alignment: .leading, spacing: 2) {
                    SidebarThreadRow(threadID: id, indent: 0, fallback: match?.thread)
                    if let match, !match.excerpt.isEmpty {
                        Button { search.open(id, host: host, window: window) } label: {
                            Text(verbatim: HiddenControlVisuals.visualize(match.excerpt))
                                .font(.caption).lineLimit(2).multilineTextAlignment(.leading)
                                .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 36).padding(.trailing, 10).padding(.bottom, 5)
                        }.buttonStyle(.plain)
                    }
                }
                .overlay {
                    if search.highlightedID == id {
                        RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous)
                            .strokeBorder(VeilTheme.accent, lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        // Reusing a stack scrolled thousands of matches down makes SwiftUI
        // lay out the old range as it empties. Start a new stack for edits,
        // retaining the same one for live updates and remote excerpts.
        .id(ResultsID(needle: key.needle, filter: filter))
        .padding(.horizontal, 8)
        .padding(.bottom, 12)
        // Don't capture an entire copy-on-write catalog in the view's task
        // closure between searches. Only the in-flight worker needs a snapshot.
        .task(id: key) { await search.refresh(key, index: host.shell.sidebar) }
        .onChange(of: waiting) { if !waiting && ids.isEmpty { search.cancelMoves() } }
        .onDisappear { search.cancelLookup() }
    }
}
