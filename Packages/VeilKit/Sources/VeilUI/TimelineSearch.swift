import Observation
import SwiftUI
import VeilClientRuntime
import VeilProtocol

public extension EnvironmentValues {
    @Entry var timelineFindQuery = ""
}

/// Apply to a copy of the rendered text, keeping cached Markdown and links intact.
enum TimelineHighlight {
    static func ranges(in text: String, query: String, coalesce: Bool = false) -> [Range<String.Index>] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let locale = Locale.current.textSearchLocale
        var result: [Range<String.Index>] = []
        var start = text.startIndex
        while start < text.endIndex, let range = text.range(of: needle, options: .caseInsensitive,
                                                           range: start..<text.endIndex, locale: locale),
              range.upperBound > start {
            if coalesce, let last = result.last, last.upperBound == range.lowerBound {
                result[result.count - 1] = last.lowerBound..<range.upperBound
            } else {
                result.append(range)
            }
            start = range.upperBound
        }
        return result
    }

    static func apply(to source: AttributedString, query: String, foreground: Color? = nil) -> AttributedString {
        guard !query.isEmpty else { return source }
        let spans = ranges(in: String(source.characters), query: query, coalesce: true)
        return highlight(spans, in: source, foreground: foreground)
    }

    /// Most visible prompts and command outputs don't contain a hit. Leave
    /// those as verbatim Text and keep the existing selection when typing.
    static func highlightedText(_ text: String, query: String) -> AttributedString? {
        guard !query.isEmpty else { return nil }
        let spans = ranges(in: text, query: query, coalesce: true)
        guard !spans.isEmpty else { return nil }
        return highlight(spans, in: AttributedString(text), foreground: nil)
    }

    private static func highlight(_ spans: [Range<String.Index>], in source: AttributedString,
                                  foreground: Color?) -> AttributedString {
        var result = source
        let color = Color.orange.opacity(0.55)
        for range in spans {
            if let span = Range(range, in: result) {
                result[span].backgroundColor = color
                if let foreground { result[span].foregroundColor = foreground }
            }
        }
        return result
    }
}

struct TimelineText: View {
    @Environment(\.timelineFindQuery) private var query
    @Environment(\.timelineFindRowID) private var rowID
    let value: String
    init(_ value: String) { self.value = value }
    var body: some View {
        if let rendered = TimelineHighlight.highlightedText(value, query: query) {
            if value.utf8.count >= 128, let rowID,
               let range = rendered.runs.first(where: { $0.backgroundColor != nil })?.range {
                TimelineFindText(value: rendered, range: range, rowID: rowID, query: query)
            } else {
                Text(rendered)
            }
        } else {
            Text(verbatim: value)
        }
    }
}

/// Case-insensitive in-thread search across timeline messages, tool calls, commands, plans, and notices.
public enum TimelineSearch {
    public static func matchingRowIDs(in rows: [TimelineRow], query: String, workspaceRoot: String? = nil) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let locale = Locale.current.textSearchLocale
        return rows.compactMap { row in
            matches(row, needle: needle, workspaceRoot: workspaceRoot, locale: locale) ? row.id : nil
        }
    }

    public static func matches(_ row: TimelineRow, needle: String, workspaceRoot: String? = nil, locale: Locale = .current) -> Bool {
        match(row, needle: needle, workspaceRoot: workspaceRoot, locale: locale) != nil
    }

    fileprivate struct Match: Sendable {
        var fraction: Double?
    }

    fileprivate static func match(_ row: TimelineRow, needle: String, workspaceRoot: String?, locale: Locale) -> Match? {
        let matches: Bool
        switch row {
        case let .user(item), let .assistant(item):
            let text = item.text
            if let range = text.range(of: needle, options: .caseInsensitive, locale: locale) {
                // A large message itself can be a lazy stack. Keep the offset
                // from this scan so navigation can mount the relevant blocks.
                guard text.utf8.count >= 1024 else { return Match() }
                let offset = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
                return Match(fraction: Double(offset) / Double(text.utf8.count))
            }
            if case .user = row, item.attachments.contains(where: { contains($0.fileName, needle, locale: locale) }) {
                return Match()
            }
            return nil
        case let .activity(group):
            matches = group.items.contains { itemMatches($0, needle: needle, workspaceRoot: workspaceRoot, locale: locale) }
        case let .plan(item):
            matches = contains(item.plan.explanation, needle, locale: locale)
                || item.plan.steps.contains { contains($0.text, needle, locale: locale) }
        case let .notice(item):
            if item.kind == .error, item.hasError {
                matches = contains(VeilLabels.error(item.error), needle, locale: locale)
            } else if let usage = IdleCompactionUsage(item.notice) {
                matches = contains(usage.summary, needle, locale: locale) || contains(usage.detail, needle, locale: locale)
            } else {
                matches = contains(NoticeRowView.text(item.notice, status: item.status), needle, locale: locale)
            }
        case let .agentSwitch(_, quota):
            guard let quota else { return nil }
            matches = contains(NoticeRowView.text(quota, status: .completed), needle, locale: locale)
        }
        return matches ? Match() : nil
    }

    static func itemMatches(_ item: VPItem, needle: String, workspaceRoot: String?, locale: Locale) -> Bool {
        switch item.kind {
        case .reasoning, .assistantMessage:
            return contains(item.text, needle, locale: locale)
        case .command:
            return contains(item.text, needle, locale: locale)
                || contains(item.command.command, needle, locale: locale)
                || contains(item.command.outputSummary, needle, locale: locale)
        case .fileChange:
            return item.fileChanges.contains { contains($0.path, needle, locale: locale) }
        case .toolCall:
            let label = ToolCallPresentation.label(for: item.toolCall, status: item.status, workspaceRoot: workspaceRoot)
            return contains(label, needle, locale: locale)
                || contains(item.toolCall.tool, needle, locale: locale)
                || contains(item.toolCall.server, needle, locale: locale)
                || contains(item.toolCall.argumentsSummary, needle, locale: locale)
                || contains(item.toolCall.resultSummary, needle, locale: locale)
        case .webSearch:
            return contains(item.text, needle, locale: locale)
        default:
            return false
        }
    }

    private static func contains(_ haystack: String, _ needle: String, locale: Locale) -> Bool {
        !haystack.isEmpty && haystack.range(of: needle, options: .caseInsensitive, locale: locale) != nil
    }
}

/// Keeps in-thread find state outside SwiftUI's timeline body so streaming deltas only
/// re-evaluate changed rows and never subscribe the parent timeline to `Row.value`.
@MainActor @Observable
public final class TimelineFindController {
    public private(set) var isOpen = false
    public var query = ""
    public private(set) var highlightedQuery = ""
    public private(set) var matches: [String] = []
    public private(set) var currentIndex = 0

    // New snapshots can reuse a server ID and start the row version at 1 again.
    // Retain only the current row objects and the versions we actually scanned.
    private struct Revision: Sendable, Equatable {
        let row: TimelinePresentation.Row
        let version: UInt64

        @MainActor init(_ row: TimelinePresentation.Row) {
            self.row = row
            version = row.version
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.row === rhs.row && lhs.version == rhs.version
        }
    }

    private struct Entry: Sendable {
        let id: String
        let revision: Revision
        let value: TimelineRow

        @MainActor init(_ row: TimelinePresentation.Row) {
            id = row.id
            revision = Revision(row)
            value = row.unobservedValue
        }
    }

    @ObservationIgnored private weak var presentation: TimelinePresentation?
    @ObservationIgnored private var activeWorkspaceRoot: String?
    @ObservationIgnored private var activeLocale = Locale.current
    private typealias Evaluation = (revision: Revision, match: TimelineSearch.Match?)
    @ObservationIgnored private var evaluated: [String: Evaluation] = [:]
    @ObservationIgnored private var orderedRowIDs: [String] = []
    @ObservationIgnored private var scanGeneration: UInt64 = 0
    private enum ScanPass { case initial, catchUp, patch }
    @ObservationIgnored private var scanTask: (task: Task<Void, Never>, pass: ScanPass)?
    @ObservationIgnored private var pendingDirtyRows: [String: TimelinePresentation.Row] = [:]

    public init() {}

    public func matchFraction(for id: String) -> Double? { evaluated[id]?.match?.fraction }

    public func open(presentation: TimelinePresentation, workspaceRoot: String?) {
        isOpen = true
        if !query.isEmpty { setQuery(query, presentation: presentation, workspaceRoot: workspaceRoot) }
    }

    public func close() {
        isOpen = false
        query = ""
        clearSearch()
    }

    /// Keep typing local to the find bar. The caller commits the settled
    /// query with setQuery, so partial input doesn't reformat every message.
    public func editQuery(_ text: String) {
        query = text
        if !highlightedQuery.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines) != highlightedQuery { clearSearch() }
    }

    public func setQuery(
        _ newQuery: String,
        presentation: TimelinePresentation,
        workspaceRoot: String?,
        preserveAnchor: Bool = false,
        onFirstMatch: ((String) -> Void)? = nil
    ) {
        if query != newQuery { query = newQuery }
        let needle = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOpen, !needle.isEmpty else { clearSearch(); return }
        let locale = Locale.current.textSearchLocale
        let sameSearch = needle == highlightedQuery && workspaceRoot == activeWorkspaceRoot && activeLocale == locale
        if sameSearch, self.presentation === presentation, !preserveAnchor { return }
        if !sameSearch {
            evaluated.removeAll(keepingCapacity: true)
            if !preserveAnchor {
                matches = []
                currentIndex = 0
            }
        }
        highlightedQuery = needle
        activeWorkspaceRoot = workspaceRoot
        activeLocale = locale
        replaceRows(presentation, onFirstMatch: preserveAnchor ? nil : onFirstMatch)
    }

    public func applyRebuiltPresentation(_ presentation: TimelinePresentation, workspaceRoot: String?) {
        guard isOpen, !highlightedQuery.isEmpty else { return }
        setQuery(query, presentation: presentation, workspaceRoot: workspaceRoot, preserveAnchor: true)
    }

    private func replaceRows(_ presentation: TimelinePresentation, onFirstMatch: ((String) -> Void)?) {
        cancelScan()
        self.presentation = presentation
        var reused: [String: Evaluation] = [:]
        var changed: [Entry] = []
        let rows = presentation.rows
        reused.reserveCapacity(min(rows.count, evaluated.count))
        changed.reserveCapacity(max(0, rows.count - evaluated.count))
        orderedRowIDs.removeAll(keepingCapacity: true)
        orderedRowIDs.reserveCapacity(rows.count)
        for row in rows {
            orderedRowIDs.append(row.id)
            if let cached = evaluated[row.id], cached.revision == Revision(row) {
                reused[row.id] = cached
            } else {
                changed.append(Entry(row))
            }
        }
        evaluated = reused
        scan(changed, pass: .initial, onFirstMatch: onFirstMatch)
    }

    public func applyPatchedRows(_ changedRows: [TimelinePresentation.Row], workspaceRoot: String?) {
        guard isOpen, !highlightedQuery.isEmpty, !changedRows.isEmpty else { return }
        if workspaceRoot != activeWorkspaceRoot, let presentation {
            applyRebuiltPresentation(presentation, workspaceRoot: workspaceRoot)
            return
        }
        if scanTask != nil {
            for row in changedRows { pendingDirtyRows[row.id] = row }
            return
        }
        let changed = changedRows.compactMap { row in
            evaluated[row.id]?.revision == Revision(row) ? nil : Entry(row)
        }
        guard !changed.isEmpty else { return }
        scan(changed, pass: .patch, onFirstMatch: nil)
    }

    /// One long reply or a large activity group can cost more than a page
    /// of short prompts. Bound work by both row count and content size.
    private static func needsWorker(_ entries: [Entry]) -> Bool {
        guard entries.count <= 128 else { return true }
        var remaining = 16 * 1024
        for entry in entries {
            switch entry.value {
            case let .user(item), let .assistant(item):
                remaining -= item.text.utf8.count
            case let .activity(group):
                guard group.items.count <= 16 else { return true }
                for item in group.items {
                    remaining -= 512 + item.text.utf8.count + item.command.outputSummary.utf8.count
                        + item.toolCall.argumentsSummary.utf8.count + item.toolCall.resultSummary.utf8.count
                }
            case let .plan(item):
                remaining -= item.plan.explanation.utf8.count + item.plan.steps.count * 256
            case .notice, .agentSwitch:
                remaining -= 512
            }
            if remaining < 0 { return true }
        }
        return false
    }

    private func scan(_ entries: [Entry], pass: ScanPass, onFirstMatch: ((String) -> Void)?) {
        let needle = highlightedQuery
        let root = activeWorkspaceRoot
        let locale = activeLocale
        let check: @Sendable (Entry) -> TimelineSearch.Match? = { entry in
            TimelineSearch.match(entry.value, needle: needle, workspaceRoot: root, locale: locale)
        }
        guard Self.needsWorker(entries) else {
            finish(entries, results: entries.map(check), pass: pass, onFirstMatch: onFirstMatch)
            return
        }

        let generation = scanGeneration
        let worker = Task.detached(priority: .userInitiated) { () -> [TimelineSearch.Match?]? in
            var results: [TimelineSearch.Match?] = []
            results.reserveCapacity(entries.count)
            for entry in entries {
                if Task.isCancelled { return nil }
                results.append(check(entry))
            }
            return results
        }
        let task = Task { [weak self] in
            let results = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, let results, !Task.isCancelled, self.scanGeneration == generation, self.isOpen else { return }
            self.scanTask = nil
            self.finish(entries, results: results, pass: pass, onFirstMatch: onFirstMatch)
        }
        scanTask = (task, pass)
    }

    private func finish(_ entries: [Entry], results: [TimelineSearch.Match?], pass: ScanPass, onFirstMatch: ((String) -> Void)?) {
        var publish = pass != .patch
        for (entry, match) in zip(entries, results) {
            if let latest = pendingDirtyRows[entry.id], entry.revision != Revision(latest) { continue }
            if (evaluated[entry.id]?.match != nil) != (match != nil) { publish = true }
            evaluated[entry.id] = (entry.revision, match)
        }
        let pending = pendingDirtyRows.values.compactMap { row in
            evaluated[row.id]?.revision == Revision(row) ? nil : Entry(row)
        }
        pendingDirtyRows.removeAll()
        // Fold one batch of concurrent edits into the initial result. If
        // another batch arrives, release the stable matches before scanning
        // it. A long live reply must not hold up navigation to older messages.
        if pass == .initial, !pending.isEmpty {
            scan(pending, pass: .catchUp, onFirstMatch: onFirstMatch)
            return
        }
        let generation = scanGeneration
        if publish { publishMatches(onFirstMatch: onFirstMatch) }
        if !pending.isEmpty, isOpen, generation == scanGeneration {
            scan(pending, pass: .patch, onFirstMatch: nil)
        }
    }

    private func publishMatches(onFirstMatch: ((String) -> Void)?) {
        let anchor = matches.indices.contains(currentIndex) ? matches[currentIndex] : nil
        let next = orderedRowIDs.filter { evaluated[$0]?.match != nil }
        if matches != next { matches = next }
        if let anchor {
            currentIndex = next.firstIndex(of: anchor) ?? max(0, min(currentIndex, next.count - 1))
        } else {
            currentIndex = 0
            if let first = next.first { onFirstMatch?(first) }
        }
    }

    /// Wait out a background scan, including a replacement started by a
    /// concurrent snapshot. Never move selection for an abandoned search.
    public func selectNewMatch(excluding known: Set<String>, query expected: String,
                               shouldSelect: () -> Bool = { true }) async -> String? {
        while let active = scanTask, isOpen, query == expected, !Task.isCancelled {
            await active.task.value
            if scanTask?.pass == .patch { break }
        }
        guard isOpen, query == expected, !Task.isCancelled, shouldSelect(),
              let index = matches.lastIndex(where: { !known.contains($0) }) else { return nil }
        currentIndex = index
        return matches[index]
    }

    public func step(_ delta: Int) -> String? {
        guard !matches.isEmpty else { return nil }
        let count = matches.count
        let wrapped = ((currentIndex + delta) % count + count) % count
        currentIndex = wrapped
        return matches[wrapped]
    }

    private func cancelScan() {
        scanTask?.task.cancel()
        scanTask = nil
        scanGeneration &+= 1
        pendingDirtyRows.removeAll()
    }

    private func clearSearch() {
        cancelScan()
        presentation = nil
        highlightedQuery = ""
        activeWorkspaceRoot = nil
        evaluated.removeAll()
        orderedRowIDs.removeAll()
        matches = []
        currentIndex = 0
    }
}

/// Compact floating find bar (`⌘F`) for jumping across matches inside a thread timeline.
public struct TimelineFindBar: View {
    @Binding var query: String
    let matchCount: Int
    let searching: Bool
    let hasEarlier: Bool
    let currentIndex: Int
    let isComposing: () -> Bool
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onClose: () -> Void
    @FocusState private var focused: Bool

    public init(query: Binding<String>, matchCount: Int, currentIndex: Int, searching: Bool = false, hasEarlier: Bool = false,
                isComposing: @escaping () -> Bool = { false },
                onPrevious: @escaping () -> Void, onNext: @escaping () -> Void, onClose: @escaping () -> Void) {
        _query = query
        self.searching = searching
        self.hasEarlier = hasEarlier
        self.matchCount = matchCount
        self.currentIndex = currentIndex
        self.isComposing = isComposing
        self.onPrevious = onPrevious
        self.onNext = onNext
        self.onClose = onClose
    }

    private var hasQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var counterText: String {
        guard hasQuery else { return "" }
        if searching { return "…" }
        return matchCount > 0 ? "\(currentIndex + 1)/\(matchCount)" + (hasEarlier ? "+" : "") : "0/0"
    }

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.tertiaryText)
            TextField(VeilLabels.string("timeline.find.placeholder"), text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .frame(minWidth: 0, maxWidth: 170)
                .focused($focused)
                .onKeyPress(keys: [.return, .escape, "g", "G"], phases: .down) { key in
                    guard !isComposing(), key.modifiers.intersection([.control, .option]).isEmpty else { return .ignored }
                    if key.key == "g" || key.key == "G" {
                        guard key.modifiers.contains(.command) else { return .ignored }
                    } else if key.modifiers.contains(.command) {
                        return .ignored
                    }
                    if key.key == .escape { onClose(); return .handled }
                    // The owner can commit an input delay immediately
                    // or ignore repeated keys while loading older pages.
                    if key.modifiers.contains(.shift) { onPrevious() } else { onNext() }
                    return .handled
                }
            if !counterText.isEmpty {
                Text(verbatim: counterText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(matchCount > 0 ? VeilTheme.secondaryText : VeilTheme.tertiaryText)
                    .monospacedDigit()
                    .fixedSize()
            }
            Button(action: onPrevious) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(searching || matchCount == 0)
            .help(Text("timeline.find.previous", bundle: .module))
            .accessibilityLabel(Text("timeline.find.previous", bundle: .module))

            Button(action: onNext) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(searching || matchCount == 0)
            .help(Text("timeline.find.next", bundle: .module))
            .accessibilityLabel(Text("timeline.find.next", bundle: .module))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("timeline.find.close", bundle: .module))
            .accessibilityLabel(Text("timeline.find.close", bundle: .module))
        }
        .foregroundStyle(VeilTheme.secondaryText)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        .task { await Task.yield(); focused = true }
    }
}
