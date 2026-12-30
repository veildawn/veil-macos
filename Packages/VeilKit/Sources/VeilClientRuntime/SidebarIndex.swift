import Foundation
import Observation
import VeilProtocol

/// Only fields that affect ordering, grouping or matching belong here. A
/// streamed update, completion summary or badge count rarely changes any of them.
private struct SidebarEntry: Equatable, Sendable {
    let id: String
    let project: String
    let pinned: Bool
    let created: Int64
    let child: Bool
    let waiting: Bool
    let needsYou: Bool
    let running: Bool
    let title: String
    let branch: String
    var labelRevision: UInt64 = 0

    init?(_ thread: VPThreadSummary) {
        guard !TeamPlan.isChat(thread) else { return nil }
        id = thread.id
        project = thread.projectID
        pinned = thread.pinned
        created = thread.createdAtMs
        child = thread.isHiddenSidebarChild
        waiting = thread.isSidebarWaiting
        needsYou = SidebarFilter.needsYou.includes(thread)
        running = SidebarFilter.running.includes(thread)
        title = thread.title
        branch = thread.branch
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.pinned != rhs.pinned { return lhs.pinned }
        if lhs.created != rhs.created { return lhs.created > rhs.created }
        return lhs.id > rhs.id
    }
}

/// The ordered IDs for a window. Paging and selection only touch the visible
/// prefix. In particular, selecting an old thread never sorts the catalog.
public struct SidebarSections: Sendable {
    /// A selected thread may move between sections without changing its ID.
    public struct Position: Equatable, Sendable {
        public enum Section: Equatable, Sendable {
            case waiting
            case recent
            case project(String)
        }

        public let section: Section
        public let index: Int
    }

    public enum ProjectRow: Hashable, Sendable {
        case header(String)
        case thread(String)
        case empty(String)
        case more(String)
    }

    public private(set) var waiting: [String] = []
    public private(set) var projectCounts: [String: Int] = [:]
    private var recentIDs: [String] = []
    private var projectIDs: [String: [String]] = [:]
    private var positions: [String: Position] = [:]

    fileprivate init(_ entries: [SidebarEntry], projects: Set<String>, expanded: Set<String>) {
        positions.reserveCapacity(entries.count)
        for entry in entries where !entry.child {
            if entry.waiting {
                positions[entry.id] = Position(section: .waiting, index: waiting.count)
                waiting.append(entry.id)
                continue
            }
            if projects.contains(entry.project) {
                projectCounts[entry.project, default: 0] += 1
                if expanded.contains(entry.project) {
                    positions[entry.id] = Position(section: .project(entry.project), index: projectIDs[entry.project]?.count ?? 0)
                    projectIDs[entry.project, default: []].append(entry.id)
                    continue
                }
            }
            positions[entry.id] = Position(section: .recent, index: recentIDs.count)
            recentIDs.append(entry.id)
        }
    }

    public var recentCount: Int { recentIDs.count }
    public var showsRecentSection: Bool { !recentIDs.isEmpty || (waiting.isEmpty && projectIDs.isEmpty) }

    public func position(of id: String) -> Position? { positions[id] }

    public func recent(limit: Int, selection: String?) -> [String] {
        page(recentIDs, section: .recent, limit: limit, selection: selection)
    }

    public func project(_ id: String, limit: Int, selection: String?) -> [String] {
        page(projectIDs[id] ?? [], section: .project(id), limit: limit, selection: selection)
    }

    fileprivate func extraProjectThread(_ selection: String?, limits: [String: Int], defaultLimit: Int) -> String? {
        guard let selection, let position = positions[selection], case let .project(project) = position.section,
              position.index >= (limits[project] ?? defaultLimit) else { return nil }
        return selection
    }

    private func page(_ rows: [String], section: Position.Section, limit: Int, selection: String?) -> [String] {
        guard limit > 0 else { return [] }
        guard rows.count > limit else { return rows }
        var page = Array(rows.prefix(limit))
        if let selection, let position = positions[selection], position.section == section, position.index >= limit {
            page[limit - 1] = selection
        }
        return page
    }
}

/// A value snapshot can be searched off the main actor while the shell
/// receives newer deltas. Merge in remote-only hits without copying the shell.
public struct SidebarSearch: Sendable {
    public let snapshotID = UUID()
    fileprivate var labelRevision: UInt64 = 0
    fileprivate var entries: [SidebarEntry] = []
    fileprivate var chatIDs: Set<String> = []
    public var count: Int { entries.count }

    /// Keep a completed scan useful while names, filters and ordering change.
    /// The scan retains only the matching IDs and the query, so the shell can
    /// keep updating the catalog in place.
    public struct Labels: Sendable {
        fileprivate let snapshotID: UUID
        fileprivate let revision: UInt64
        fileprivate let needle: String
        fileprivate let untitled: String
        fileprivate let locale: Locale
        fileprivate var ids = Set<String>()

        fileprivate func matches(_ entry: SidebarEntry) -> Bool {
            func contains(_ text: String) -> Bool {
                !text.isEmpty && text.range(of: needle, options: .caseInsensitive, locale: locale) != nil
            }
            return contains(entry.title.isEmpty ? untitled : entry.title) || contains(entry.branch)
        }
    }

    public func matchingLabels(query: String, untitled: String) -> Labels? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        var labels = Labels(snapshotID: snapshotID, revision: labelRevision, needle: needle, untitled: untitled,
                            locale: Locale.current.textSearchLocale)
        for entry in entries {
            if Task.isCancelled { return nil }
            if labels.matches(entry) { labels.ids.insert(entry.id) }
        }
        return labels
    }

    public func matches(labels: Labels?, filter: SidebarFilter,
                        hits: [String: VPThreadSearchMatch] = [:]) -> [String] {
        var remote = labels == nil ? [:] : hits
        let reusable = labels.map { $0.snapshotID == snapshotID && $0.revision <= labelRevision } ?? false
        // Keep only the positions needed to merge matches in display order.
        var matching: [Int] = []
        func includes(_ entry: SidebarEntry) -> Bool {
            switch filter {
            case .all: labels != nil || !entry.child
            case .needsYou: entry.needsYou
            case .running: entry.running
            }
        }
        func matchesLabel(_ entry: SidebarEntry) -> Bool {
            guard let labels else { return true }
            if reusable, entry.labelRevision <= labels.revision {
                return labels.ids.contains(entry.id)
            }
            return labels.matches(entry)
        }
        for index in entries.indices {
            if Task.isCancelled { return [] }
            let entry = entries[index]
            let hit = !remote.isEmpty && remote.removeValue(forKey: entry.id) != nil
            guard includes(entry) else { continue }
            if hit || matchesLabel(entry) {
                matching.append(index)
            }
        }
        guard !remote.isEmpty else { return matching.map { entries[$0].id } }

        // Only archived hits need sorting. Live hits retain the current
        // status, title and rank even if the remote snapshot is older.
        var archived = remote.values.compactMap { hit -> SidebarEntry? in
            guard !chatIDs.contains(hit.thread.id), let entry = SidebarEntry(hit.thread), includes(entry) else { return nil }
            return entry
        }.sorted(by: SidebarEntry.precedes)[...]
        var result: [String] = []
        result.reserveCapacity(matching.count + archived.count)
        for index in matching {
            let entry = entries[index]
            while let next = archived.first, SidebarEntry.precedes(next, entry) {
                result.append(archived.removeFirst().id)
            }
            result.append(entry.id)
        }
        result.append(contentsOf: archived.lazy.map(\.id))
        return result
    }
}

/// A complete snapshot can be indexed and grouped on the decoding worker.
/// Keep the expansion key with the result so a disclosure in the meantime
/// can't cause another window to display the wrong set of projects.
struct SidebarSnapshot: Sendable {
    fileprivate let projects: Set<String>
    fileprivate var catalog = SidebarSearch()
    fileprivate let sections: (expanded: Set<String>, value: SidebarSections)?

    init(_ model: ShellModel, expanded: Set<String>? = nil) {
        projects = Set(model.projects.keys)
        catalog.entries.reserveCapacity(model.threads.count)
        for thread in model.threads.values {
            if let entry = SidebarEntry(thread) { catalog.entries.append(entry) }
            else { catalog.chatIDs.insert(thread.id) }
        }
        catalog.sortEntries()
        if let expanded {
            sections = (expanded, SidebarSections(catalog.entries, projects: projects, expanded: expanded))
        } else {
            sections = nil
        }
    }
}

/// One index per shell, built only for clients that use the thread sidebar.
/// A snapshot or bulk import sorts once. Single-row changes keep that order.
@MainActor @Observable
public final class SidebarIndex {
    @ObservationIgnored private var catalog = SidebarSearch()
    public var search: SidebarSearch {
        access(keyPath: \.search)
        return catalog
    }
    private var layoutRevision: UInt64 = 0
    fileprivate private(set) var recentTitleRevision: UInt64 = 0
    public private(set) var searchLabelRevision: UInt64 = 0
    private var orderRevision: UInt64 = 0
    private var runningRevision: UInt64 = 0
    private var needsYouRevision: UInt64 = 0
    @ObservationIgnored private var projects: Set<String> = []
    private struct ProjectPage: Equatable {
        let order: [String]
        let limits: [String: Int]
        let defaultLimit: Int
        let extraThread: String?
    }
    private struct SectionCache {
        let expanded: Set<String>
        let value: SidebarSections
        var page: (key: ProjectPage, rows: [SidebarSections.ProjectRow])?
    }
    @ObservationIgnored private var cache: SectionCache?

    init(_ model: ShellModel) {
        rebuild(model)
    }

    public func searchRevision(for filter: SidebarFilter) -> UInt64 {
        let common = searchLabelRevision &+ orderRevision
        switch filter {
        case .all: return common
        case .running: return common &+ runningRevision
        case .needsYou: return common &+ needsYouRevision
        }
    }

    public func sections(expandedProjects: Set<String>) -> SidebarSections {
        _ = layoutRevision
        if let cache, cache.expanded == expandedProjects { return cache.value }
        let sections = SidebarSections(catalog.entries, projects: projects, expanded: expandedProjects)
        cache = SectionCache(expanded: expandedProjects, value: sections)
        return sections
    }

    /// Give the lazy stack one child per visible row. Estimating by project
    /// instead can multiply a single expanded project's height by thousands.
    /// Only a selection outside its page changes which threads are included.
    public func projectRows(order: [String], expanded: Set<String>, limits: [String: Int],
                            defaultLimit: Int, selection: String?) -> [SidebarSections.ProjectRow] {
        let sections = sections(expandedProjects: expanded)
        let extra = sections.extraProjectThread(selection, limits: limits, defaultLimit: defaultLimit)
        let key = ProjectPage(order: order, limits: limits, defaultLimit: defaultLimit, extraThread: extra)
        if let page = cache?.page, page.key == key { return page.rows }
        var rows = [SidebarSections.ProjectRow]()
        rows.reserveCapacity(order.count)
        for id in order {
            rows.append(.header(id))
            guard expanded.contains(id) else { continue }
            let ids = sections.project(id, limit: limits[id] ?? defaultLimit, selection: extra)
            let count = sections.projectCounts[id, default: 0]
            if count == 0 { rows.append(.empty(id)) }
            for thread in ids { rows.append(.thread(thread)) }
            if ids.count < count { rows.append(.more(id)) }
        }
        cache?.page = (key, rows)
        return rows
    }

    var lastExpandedProjects: Set<String> { cache?.expanded ?? [] }

    private func rebuild(_ model: ShellModel, prepared: SidebarSnapshot? = nil) {
        let next = prepared ?? SidebarSnapshot(model)
        projects = next.projects
        withMutation(keyPath: \.search) { catalog = next.catalog }
        cache = next.sections.map { SectionCache(expanded: $0.expanded, value: $0.value) }
    }

    func update(from previous: ShellModel, to model: ShellModel, changedIDs: Set<String>?, projectsChanged: Bool,
                prepared: SidebarSnapshot? = nil) {
        guard let changedIDs else {
            rebuild(model, prepared: prepared)
            searchLabelRevision &+= 1
            layoutRevision &+= 1
            recentTitleRevision &+= 1
            return
        }
        var regroup = false
        var renamed = false
        var labelsChanged = false
        var orderChanged = false
        var runningChanged = false
        var needsYouChanged = false
        var removed: [SidebarEntry] = []
        var inserted: [SidebarEntry] = []
        if projectsChanged {
            let ids = Set(model.projects.keys)
            if projects != ids { projects = ids; regroup = true }
        }
        for id in changedIDs {
            let old = previous.threads[id].flatMap(SidebarEntry.init)
            var next = model.threads[id].flatMap(SidebarEntry.init)
            let chat = next == nil && model.threads[id] != nil
            if chat != catalog.chatIDs.contains(id) {
                orderChanged = true
                withMutation(keyPath: \.search) {
                    if chat { catalog.chatIDs.insert(id) } else { catalog.chatIDs.remove(id) }
                }
            }
            guard old != next else { continue }
            if old?.title != next?.title { renamed = true }
            let position = old.map { catalog.insertionIndex(for: $0) }
            if old?.title != next?.title || old?.branch != next?.branch {
                labelsChanged = true
                next?.labelRevision = searchLabelRevision &+ 1
            } else if let position {
                next?.labelRevision = catalog.entries[position].labelRevision
            }
            let moves = old?.created != next?.created || old?.pinned != next?.pinned
            if moves || old?.child != next?.child { orderChanged = true }
            if old?.running != next?.running { runningChanged = true }
            if old?.needsYou != next?.needsYou { needsYouChanged = true }
            if moves || old?.child != next?.child || old?.project != next?.project || old?.waiting != next?.waiting {
                regroup = true
            }
            if moves {
                if let old { removed.append(old) }
                if let next { inserted.append(next) }
            } else if let position, let next {
                withMutation(keyPath: \.search) { catalog.entries[position] = next }
            }
        }
        if !removed.isEmpty || !inserted.isEmpty {
            withMutation(keyPath: \.search) { catalog.reorder(removing: removed, inserting: inserted) }
        }
        if labelsChanged {
            searchLabelRevision &+= 1
            catalog.labelRevision = searchLabelRevision
        }
        if orderChanged { orderRevision &+= 1 }
        if runningChanged { runningRevision &+= 1 }
        if needsYouChanged { needsYouRevision &+= 1 }
        if regroup || renamed { recentTitleRevision &+= 1 }
        if regroup {
            cache = nil
            layoutRevision &+= 1
        }
    }
}

private extension SidebarSearch {
    // Keep the comparison in a nonisolated closure. Passing the static
    // function directly to sort copies the string-heavy entries per comparison.
    mutating func sortEntries() {
        entries.sort { SidebarEntry.precedes($0, $1) }
    }

    /// Batch by the number of moves. Hundreds of status or title updates
    /// can leave every entry at its original position.
    mutating func reorder(removing removed: [SidebarEntry], inserting inserted: [SidebarEntry]) {
        if max(removed.count, inserted.count) <= 32 {
            for entry in removed { entries.remove(at: insertionIndex(for: entry)) }
            for entry in inserted { entries.insert(entry, at: insertionIndex(for: entry)) }
            return
        }
        if !removed.isEmpty {
            let ids = Set(removed.map(\.id))
            entries.removeAll { ids.contains($0.id) }
        }
        if !inserted.isEmpty {
            entries.append(contentsOf: inserted)
            sortEntries()
        }
    }

    func insertionIndex(for entry: SidebarEntry) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if SidebarEntry.precedes(entries[mid], entry) { low = mid + 1 }
            else { high = mid }
        }
        return low
    }
}

extension ShellStore {
    /// A subtitle disambiguates identical names across projects on the visible
    /// page. Updating a row's status, badge or tooltip shouldn't rebuild the list.
    public func recentSubtitleIDs(in ids: [String], untitled: String) -> Set<String> {
        _ = sidebar.recentTitleRevision
        var firstProject: [String: String] = [:]
        var duplicates: Set<String> = []
        func title(_ thread: VPThreadSummary) -> String { thread.title.isEmpty ? untitled : thread.title }
        for id in ids {
            guard let thread = model.threads[id] else { continue }
            let name = title(thread)
            if let first = firstProject[name], first != thread.projectID {
                duplicates.insert(name)
            } else {
                firstProject[name] = thread.projectID
            }
        }
        guard !duplicates.isEmpty else { return [] }
        return Set(ids.filter { id in
            guard let thread = model.threads[id] else { return false }
            return duplicates.contains(title(thread))
        })
    }
}
