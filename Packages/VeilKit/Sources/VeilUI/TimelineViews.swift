import SwiftUI
import VeilClientRuntime
import VeilProtocol

public struct StatusBadge: View {
    let status: VPThreadStatus
    public init(_ status: VPThreadStatus) { self.status = status }

    public var body: some View {
        HStack(spacing: 4) {
            Circle().fill(status.tint).frame(width: 7, height: 7)
            Text(verbatim: VeilLabels.status(status))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Layout

/// One visual row of the conversation. Consecutive tool activity inside a
/// turn (reasoning, commands, edits, tools, searches) folds into one row, so
/// the conversation reads as messages with collapsible work between them.
public enum TimelineRow: Identifiable, Equatable, Sendable {
    case user(VPItem)
    case assistant(VPItem)
    case activity(ActivityGroup)
    case plan(VPItem)
    case notice(VPItem)
    /// The thread moved to another agent (MA-24).
    case agentSwitch(VPItem, quota: VPNotice? = nil)

    public var id: String {
        switch self {
        case let .user(item), let .assistant(item), let .plan(item), let .notice(item), let .agentSwitch(item, _): item.id
        case let .activity(group): group.id
        }
    }
}

extension VPFileChange {
    var hasVisiblePath: Bool { path.contains { !$0.isWhitespace } }
}

extension VPItem {
    /// Providers can attach proposed paths and line counts before approval.
    /// Keep them on the activity for inspection, but only report applied changes.
    public var isAppliedFileChange: Bool { kind == .fileChange && status == .completed }

    /// Web tools such as weather lookups can share the search item kind
    /// without providing a query. This also applies to saved conversations.
    public var webSearchDetail: String? {
        guard kind == .webSearch else { return nil }
        let detail = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? nil : detail
    }

    var firstEditPath: String? { fileChanges.first(where: \.hasVisiblePath)?.path }

    /// An edit can start before the provider sends any files to display.
    var hasActivityDetail: Bool {
        switch kind {
        case .fileChange: firstEditPath != nil
        case .webSearch: status != .completed || webSearchDetail != nil
        case .reasoning: status == .inProgress || textTruncated || text.contains(where: { !$0.isWhitespace })
        default: true
        }
    }

    // Claude history stores failed tool results as single-name alert cards.
    // Keep their original text and identity for search and history synchronization.
    var isHistoryToolFailure: Bool {
        let prefix = "> [!ERROR]\n> "
        guard kind == .assistantMessage, turnID.isEmpty, status == .completed,
              attachments.isEmpty, text.hasPrefix(prefix) else { return false }
        let name = text.dropFirst(prefix.count)
        switch name {
        case "Bash", "Read", "Write", "Edit", "Grep", "Glob", "Agent", "Task", "WebFetch", "WebSearch":
            return true
        default:
            return name.hasPrefix("mcp__") && !name.contains(where: \.isWhitespace)
        }
    }

    var joinsActivity: Bool { TimelineLayout.activityKinds.contains(kind) || isHistoryToolFailure }

    public var isEffectivelyFailed: Bool {
        if status == .failed { return true }
        if kind == .command, command.hasExitCode, command.exitCode != 0 { return true }
        if kind == .toolCall, status == .completed, ToolCallPresentation.resultIndicatesFailure(toolCall.resultSummary) {
            return true
        }
        return false
    }
}

extension EnvironmentValues {
    @Entry public var timelineApprovalItemIDs: Set<String> = []
}

public struct ActivityGroup: Identifiable, Equatable, Sendable {
    private struct Digest: Sendable {
        var runningCount = 0
        var commandCount = 0
        var runningCommandCount = 0
        var failedCommandCount = 0
        var toolCount = 0
        var browserActionCount = 0
        var browserHosts: [String] = []
        var readCount = 0
        var viewedImageCount = 0
        var fileSearchCount = 0
        var codeSearchCount = 0
        var webFetchCount = 0
        var otherToolCount = 0
        var searchCount = 0
        var webActionCount = 0
        var omittedWebCount = 0
        var summaryIcon = "globe"
        var detailCount = 0
        var reasoningCount = 0
        var resultCardItems: [VPItem] = []
        var toolCardIndices: [Int: Int] = [:]
        var latestToolOffset = -1
        var latestToolFailed = false
        var editedPaths: [String] = []
        var incompleteEditCount = 0
        var declinedCount = 0
        var historyFailureCount = 0
        var failureCount = 0

        // Status updates keep the kind and position. Subtract the old contribution
        // and add the new one without parsing unrelated calls or losing other failures.
        mutating func record(_ item: VPItem, at offset: Int, by amount: Int = 1) {
            if item.status == .inProgress { runningCount += amount }
            if item.status == .declined { declinedCount += amount }
            if item.hasActivityDetail { detailCount += amount }
            let historyFailure = item.isHistoryToolFailure
            if historyFailure { historyFailureCount += amount }
            let failed = historyFailure || item.isEffectivelyFailed
            if failed { failureCount += amount }
            if item.kind == .reasoning {
                reasoningCount += amount
            } else if offset >= latestToolOffset {
                latestToolOffset = offset
                latestToolFailed = failed
            }
            if item.kind == .command {
                commandCount += amount
                if item.status == .inProgress { runningCommandCount += amount }
                if failed { failedCommandCount += amount }
            }
        }

        init(_ items: [VPItem]) {
            var seenHosts: Set<String> = []
            var seenReads: Set<String> = []
            var seenImages: Set<String> = []
            var imageViewCalls = 0
            var seenEdited: Set<String> = []
            var nonReasoningAllWebOrBrowser = true
            var nonReasoningAllRead = true
            var nonReasoningAllSearch = true

            for (offset, item) in items.enumerated() {
                record(item, at: offset)
                switch item.kind {
                case .fileChange:
                    resultCardItems.append(item)
                    if item.isAppliedFileChange {
                        for change in item.fileChanges where change.hasVisiblePath && seenEdited.insert(change.path).inserted {
                            editedPaths.append(change.path)
                        }
                    } else if item.status == .interrupted || item.status == .failed {
                        incompleteEditCount += 1
                    }
                    nonReasoningAllWebOrBrowser = false
                    nonReasoningAllRead = false
                    nonReasoningAllSearch = false
                case .toolCall:
                    toolCardIndices[offset] = resultCardItems.count
                    resultCardItems.append(item)
                    toolCount += 1
                    let cat = ToolCallPresentation.category(for: item.toolCall)
                    if !(cat == .browser || cat == .webFetch || cat == .webSearch) { nonReasoningAllWebOrBrowser = false }
                    if cat != .read { nonReasoningAllRead = false }
                    if !(cat == .fileSearch || cat == .codeSearch) { nonReasoningAllSearch = false }
                    switch cat {
                    case .browser:
                        browserActionCount += 1
                        if let host = ToolCallPresentation.browserHost(for: item.toolCall),
                           seenHosts.insert(host).inserted {
                            browserHosts.append(host)
                        }
                    case .read:
                        if let path = ToolCallPresentation.readFilePath(for: item.toolCall) {
                            if seenReads.insert(path).inserted { readCount += 1 }
                        } else {
                            readCount += 1
                        }
                    case .fileSearch:
                        fileSearchCount += 1
                    case .codeSearch:
                        codeSearchCount += 1
                    case .webSearch:
                        webActionCount += 1
                        if ToolCallPresentation.webSearchQuery(for: item.toolCall) != nil { searchCount += 1 }
                    case .webFetch:
                        webFetchCount += 1
                    case .builtin:
                        if case let .imageView(path) = ToolCallPresentation.builtinTool(for: item.toolCall) {
                            imageViewCalls += 1
                            if let path, !seenImages.insert(path).inserted { continue }
                            viewedImageCount += 1
                        } else {
                            otherToolCount += 1
                        }
                    case .host, .external:
                        otherToolCount += 1
                    }
                case .webSearch:
                    webActionCount += 1
                    if item.webSearchDetail != nil { searchCount += 1 }
                    else if item.status == .completed { omittedWebCount += 1 }
                    nonReasoningAllRead = false
                    nonReasoningAllSearch = false
                case .command, .reasoning:
                    break
                default:
                    nonReasoningAllWebOrBrowser = false
                    nonReasoningAllRead = false
                    nonReasoningAllSearch = false
                }
            }

            if imageViewCalls > 0 && imageViewCalls + reasoningCount == items.count {
                summaryIcon = "photo"
            } else if nonReasoningAllWebOrBrowser {
                summaryIcon = "globe"
            } else if nonReasoningAllRead {
                summaryIcon = "eye"
            } else if nonReasoningAllSearch {
                summaryIcon = "magnifyingglass"
            } else {
                summaryIcon = "hammer"
            }
        }
    }

    private var digest: Digest
    private var storedItems: [VPItem]

    public var items: [VPItem] {
        get { storedItems }
        set { self = Self(items: newValue) }
    }

    public init(items: [VPItem]) {
        self.storedItems = items
        self.digest = Digest(items)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items
    }

    /// The presentation has validated kind, position and reasoning visibility.
    mutating func applyValidated(_ changes: [(offset: Int, item: VPItem)]) {
        var rebuild = false
        for (offset, item) in changes {
            let old = storedItems[offset]
            storedItems[offset] = item
            if rebuild { continue }
            switch item.kind {
            case .reasoning:
                continue
            case .command:
                if old.status == item.status && old.isEffectivelyFailed == item.isEffectivelyFailed { continue }
            case .toolCall:
                // A browser result can add a host even when its arguments haven't changed.
                let before = old.toolCall, after = item.toolCall
                guard before.tool == after.tool, before.server == after.server,
                      before.argumentsSummary == after.argumentsSummary,
                      digest.browserActionCount == 0 || !ToolCallPresentation.isBrowserTool(after),
                      let card = digest.toolCardIndices[offset] else {
                    rebuild = true
                    continue
                }
                digest.resultCardItems[card] = item
            default:
                rebuild = true
                continue
            }
            digest.record(old, at: offset, by: -1)
            digest.record(item, at: offset)
        }
        if rebuild { digest = Digest(storedItems) }
    }

    /// The caller verifies the turn, order and kind before publishing this copy.
    /// Only the previous tail and the changed steps can need implicit completion.
    mutating func updateTail(_ changes: [(offset: Int, item: VPItem)], appending steps: [VPItem]) -> Bool {
        let end = storedItems.count + steps.count
        var changed = !steps.isEmpty
        if !steps.isEmpty { storedItems.reserveCapacity(end) }
        for (offset, raw) in changes {
            let item = TimelineLayout.displayItem(raw, hasLaterStep: offset + 1 < end)
            guard item != storedItems[offset] else { continue }
            changed = true
            digest.record(storedItems[offset], at: offset, by: -1)
            storedItems[offset] = item
            digest.record(item, at: offset)
        }
        for raw in steps {
            let item = TimelineLayout.displayItem(raw, hasLaterStep: storedItems.count + 1 < end)
            digest.record(item, at: storedItems.count)
            storedItems.append(item)
        }
        return changed
    }

    var stepCount: Int { items.count - digest.reasoningCount }
    var onlyReasoning: Bool { stepCount == 0 }
    var isHiddenReasoning: Bool { onlyReasoning && !hasDetails }

    public var id: String { items.first?.id ?? "" }
    public var turnID: String { items.first?.turnID ?? "" }

    var runningCount: Int { digest.runningCount }
    public var isInProgress: Bool { runningCount > 0 }
    public var commandCount: Int { digest.commandCount }
    var runningCommandCount: Int { digest.runningCommandCount }
    /// Commands already expose output and failures in the activity disclosure.
    /// Only structured results may produce separate cards, even in folded turns.
    public var resultCardItems: [VPItem] {
        digest.resultCardItems
    }
    public var toolCount: Int { digest.toolCount }
    public var browserActionCount: Int { digest.browserActionCount }
    public var hasBrowserActions: Bool { digest.browserActionCount > 0 }
    public var browserHosts: [String] { digest.browserHosts }
    public var readCount: Int { digest.readCount }
    var viewedImageCount: Int { digest.viewedImageCount }
    public var fileSearchCount: Int { digest.fileSearchCount }
    public var codeSearchCount: Int { digest.codeSearchCount }
    public var webFetchCount: Int { digest.webFetchCount }
    public var otherToolCount: Int { digest.otherToolCount }
    public var searchCount: Int { digest.searchCount }
    var webActionCount: Int { digest.webActionCount }
    var omittedWebCount: Int { digest.omittedWebCount }
    var singleGeneratedImage: VPToolCallInfo? {
        guard items.count == 1, let item = items.first,
              ToolCallPresentation.generatedImageURL(for: item) != nil else { return nil }
        return item.toolCall
    }

    var summaryIcon: String {
        if commandCount > 0 { return commandCount + digest.reasoningCount == items.count ? "terminal" : "hammer" }
        if !items.isEmpty, onlyReasoning { return "brain" }
        return singleGeneratedImage.map { ToolCallPresentation.icon(for: $0) } ?? digest.summaryIcon
    }
    var hasDetails: Bool { digest.detailCount > 0 }
    var isWaitingForEditPaths: Bool {
        !hasDetails && isInProgress && items.allSatisfy { $0.kind == .fileChange && $0.status == .inProgress }
    }
    var detailItems: [VPItem] { digest.detailCount == items.count ? items : items.filter(\.hasActivityDetail) }
    public var latestThoughtLine: String? {
        for item in items.reversed() where item.kind == .reasoning {
            if let line = ThoughtPreview.liveLine(item.text, streaming: item.status == .inProgress) { return line }
        }
        return nil
    }
    public var latestToolFailed: Bool { digest.latestToolFailed }
    public var editedPaths: [String] { digest.editedPaths }
    var incompleteEditCount: Int { digest.incompleteEditCount }
    public var declinedCount: Int { digest.declinedCount }
    var historyFailureCount: Int { digest.historyFailureCount }
    var failedCommandCount: Int { digest.failedCommandCount }

    func pendingApproval(in ids: Set<String>) -> VPItem? {
        guard !ids.isEmpty else { return nil }
        return items.last { ids.contains($0.id) && ($0.kind == .command || $0.kind == .fileChange) }
    }
    public var hasFailure: Bool { digest.failureCount > 0 }
    /// The step the agent reports as running right now, if any.
    public var current: VPItem? { isInProgress ? items.last { $0.status == .inProgress } : nil }

    /// Older groups stay live for unfinished work. Only the last group may
    /// carry the animation across the gap after a successful result.
    func liveItem(trailing: Bool) -> VPItem? {
        if let current { return current }
        guard trailing, let last = items.last(where: { $0.kind != .reasoning || $0.hasActivityDetail }),
              last.status == .completed, !last.isEffectivelyFailed else { return nil }
        // A process that exited should never keep the activity indicator alive.
        if last.kind == .command { return nil }
        // Standalone applied edits render as file cards with no live heading.
        if last.isAppliedFileChange && items.allSatisfy(\.isAppliedFileChange) { return nil }
        return last
    }
}

public enum TimelineLayout {
    static let activityKinds: Set<VPItemKind> = [.reasoning, .command, .fileChange, .toolCall, .webSearch]

    static func displayItem(_ item: VPItem, hasLaterStep: @autoclosure () -> Bool) -> VPItem {
        guard item.kind == .reasoning, item.status == .inProgress, !item.turnID.isEmpty, hasLaterStep() else { return item }
        var settled = item
        settled.status = .completed
        return settled
    }

    public static func rows(_ items: [VPItem], includePlans: Bool = false, separateSteps: Bool = false) -> [TimelineRow] {
        var lastIndexByTurn: [String: Int] = [:]
        for (index, item) in items.enumerated() where !item.turnID.isEmpty {
            lastIndexByTurn[item.turnID] = index
        }
        var rows: [TimelineRow] = []
        // Mutating a group copied from rows.last duplicates its growing array
        // on every append. Keep one uniquely owned buffer until the row ends.
        var activity: [VPItem] = []
        func flush() {
            guard !activity.isEmpty else { return }
            let group = ActivityGroup(items: activity)
            if !group.isHiddenReasoning { rows.append(.activity(group)) }
            activity = []
        }
        for (index, rawItem) in items.enumerated() {
            let item = displayItem(rawItem, hasLaterStep: (lastIndexByTurn[rawItem.turnID] ?? index) > index)
            if item.kind == .plan, !includePlans {
                continue
            }
            if item.joinsActivity {
                if let first = activity.first {
                    // Keep the inline diff separate. Interleaved reasoning and tools
                    // share a disclosure until the next message or turn boundary.
                    let editBoundary = (first.kind == .fileChange) != (item.kind == .fileChange)
                    if first.turnID != item.turnID || (separateSteps && !item.turnID.isEmpty && editBoundary) {
                        flush()
                    }
                }
                activity.append(item)
                continue
            }
            flush()
            switch item.kind {
            case .userMessage:
                if item.status != .interrupted {
                    rows.append(.user(item))
                }
            case .assistantMessage:
                rows.append(.assistant(item))
            case .plan:
                rows.append(.plan(item))
            case .agentSwitch:
                if case let .user(previous)? = rows.last, !item.turnID.isEmpty, previous.turnID == item.turnID {
                    rows.insert(.agentSwitch(item), at: rows.count - 1)
                } else {
                    rows.append(.agentSwitch(item))
                }
            case .notice where item.notice.code == "quota.continue":
                // The quota notice ends the old turn. Only an automatic continuation
                // immediately after the switch makes these three items one event.
                if rows.count >= 2,
                   case let .agentSwitch(marker, nil) = rows[rows.count - 1],
                   marker.notice.code == "agent.switched", marker.turnID == item.turnID,
                   case let .notice(previous) = rows[rows.count - 2],
                   previous.notice.code == "quota.switched" {
                    rows.removeLast(2)
                    rows.append(.agentSwitch(marker, quota: previous.notice))
                } else {
                    rows.append(.notice(item))
                }
            default:
                rows.append(.notice(item))
            }
        }
        flush()
        return rows
    }
}

// MARK: - Rows

/// Right-aligned message with the original text retained for copy and editing.
public struct UserMessageBubble: View {
    @Environment(\.timelineMessageAccessory) private var accessory
    let item: VPItem
    /// Active titles override the fallback delivered with each message.
    var threadTitle: (String) -> String? = { _ in nil }
    var loadFullText: ((String) -> Void)? = nil
    var onEditResend: (() -> Void)? = nil
    @Environment(\.timelineFindQuery) private var query
    @State private var expanded = false
    @State private var copyConfirmation: UUID?
    private var copied: Bool { copyConfirmation != nil }
    @State private var hovered: Bool?

    public init(_ item: VPItem, threadTitle: @escaping (String) -> String? = { _ in nil },
                loadFullText: ((String) -> Void)? = nil,
                onEditResend: (() -> Void)? = nil) {
        self.item = item
        self.threadTitle = threadTitle
        self.loadFullText = loadFullText
        self.onEditResend = onEditResend
    }

    private var hasText: Bool { item.text.contains { !$0.isWhitespace } }
    private var isLong: Bool {
        if !query.isEmpty, item.text.localizedCaseInsensitiveContains(query) { return false }
        var breaks = 0
        for (index, character) in item.text.enumerated() {
            if index >= 600 { return true }
            if character == "\n" {
                breaks += 1
                if breaks == 10 { return true }
            }
        }
        return false
    }

    public var body: some View {
        HStack(spacing: 6) {
            Spacer(minLength: inlineCopy ? 44 : 72)
            VStack(alignment: .trailing, spacing: 6) {
                if !item.attachments.isEmpty {
                    HistoryAttachmentViews(item: item, foldsLargeSets: true)
                }
                let refs = item.threadRefs.map { id in
                    DraftThreadRef(id: id, title: InlineThreadReference.title(threadTitle(id), fallback: item.threadRefTitles[id]))
                }
                if !item.text.isEmpty || !refs.isEmpty {
                    let isLong = self.isLong
                    let parts = !item.turnID.isEmpty && item.historyAnswers.isEmpty && item.text.hasPrefix("> ")
                        ? TeamPlan.replyParts(item.text) : (quote: nil, body: item.text)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(InlineThreadReference.unplaced(item.text, refs: refs)) { ref in
                            ThreadRefChip(title: ref.title)
                        }
                        Group {
                            if item.text.isEmpty {
                                EmptyView()
                            } else if !item.historyAnswers.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(Array(item.historyAnswers.enumerated()), id: \.offset) { pair in
                                        if pair.offset > 0 { Divider() }
                                        VStack(alignment: .leading, spacing: 4) {
                                            TimelineText(pair.element.question)
                                                .font(.subheadline)
                                                .foregroundStyle(VeilTheme.userBubbleText.opacity(0.78))
                                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .foregroundStyle(VeilTheme.link)
                                                TimelineText(pair.element.answer).fontWeight(.semibold)
                                            }
                                        }
                                    }
                                }
                            } else if item.turnID.isEmpty, !isLong || expanded {
                                MarkdownView(item.text).equatable()
                                    .environment(\.veilBubbleMarkdown, true)
                            } else {
                                if let quote = parts.quote {
                                    MessageFileText(quote, threadRefs: refs)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(VeilTheme.userBubbleText.opacity(0.78))
                                        .lineLimit(isLong && !expanded ? 3 : nil)
                                        .padding(.leading, 9)
                                        .overlay(alignment: .leading) {
                                            Rectangle().fill(VeilTheme.userBubbleText.opacity(0.45)).frame(width: 2)
                                        }
                                }
                                MessageFileText(parts.body, highlightsSlashCommand: !item.turnID.isEmpty, threadRefs: refs)
                            }
                        }
                            .font(.system(size: 14))
                            .lineSpacing(5)
                            .foregroundStyle(VeilTheme.userBubbleText)
                            .lineLimit(isLong && !expanded ? 8 : nil)
                            .textSelection(.enabled)
                        if isLong {
                            Button { expanded.toggle() } label: {
                                Text(expanded ? "user_message.show_less" : "user_message.show_more", bundle: .module)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(VeilTheme.userBubbleText.opacity(0.75))
                            }
                            .buttonStyle(.plain)
                        }
                        if item.textTruncated, let loadFullText {
                            Button { loadFullText(item.id) } label: {
                                Text("timeline.show_full", bundle: .module)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(VeilTheme.userBubbleText.opacity(0.85))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(VeilTheme.userBubble, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(alignment: .leading) {
                        if inlineCopy { actions.offset(x: -28) }
                    }
                }
                if !inlineCopy, hasText || onEditResend != nil { actions }
            }
            .frame(maxWidth: 592, alignment: .trailing)
        }
        .contentShape(Rectangle())
        .onHover { if $0 || hovered != nil { hovered = $0 } }
    }

    private var inlineCopy: Bool {
        item.turnID.isEmpty && hasText && onEditResend == nil
    }

    private var actions: some View {
        MessageActionBar(hovering: $hovered, placement: .user(twoButtons: hasText && onEditResend != nil), copied: copied) {
            controls
        }
    }

    private var controls: some View {
        HStack(spacing: MessageFooterIconButtonStyle.spacing) {
            accessory
            if let onEditResend {
                Button(action: onEditResend) {
                    Image(systemName: "pencil")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(MessageFooterIconButtonStyle())
                .help(Text("message.edit_resend", bundle: .module))
                .accessibilityLabel(Text("message.edit_resend", bundle: .module))
            }
            if hasText {
                Button(action: copyText) {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(MessageFooterIconButtonStyle(tint: copied ? VeilTheme.added : nil))
                .help(Text(copied ? "message.copied" : "message.copy", bundle: .module))
                .accessibilityLabel(Text(copied ? "message.copied" : "message.copy", bundle: .module))
            }
        }
    }

    private func copyText() {
        VeilClipboard.copy(InlineThreadReference.clipboardText(item.text, ids: item.threadRefs), confirming: $copyConfirmation)
    }
}

/// A thread a message referenced with `@thread` (THR-04).
public struct ThreadRefChip: View {
    let title: String?

    public init(title: String?) { self.title = title }

    public var body: some View {
        let label = InlineThreadReference.title(title, fallback: nil)
        Label {
            Text(verbatim: label).lineLimit(1).truncationMode(.middle)
        } icon: {
            Image(systemName: "bubble.left.and.text.bubble.right")
        }
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(VeilTheme.userCommand)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(VeilTheme.userCommand.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        .help(Text(verbatim: label))
    }
}

/// A file sent with a message: its kind and name (THR-04).
public struct AttachmentChip: View {
    let name: String
    let isImage: Bool
    let reference: Bool

    public init(attachment: VPAttachment) {
        name = attachment.fileName
        isImage = attachment.mediaType.hasPrefix("image/")
        reference = attachment.blobID.isEmpty
    }

    public init(name: String, isImage: Bool, reference: Bool) {
        self.name = name
        self.isImage = isImage
        self.reference = reference
    }

    public var body: some View {
        AttachmentLabel(name: name, isImage: isImage, reference: reference)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .frame(maxWidth: 220)
    }
}

/// File identity without a container, shared by history and the composer.
public struct AttachmentLabel: View {
    let name: String
    let isImage: Bool
    let reference: Bool

    public init(name: String, isImage: Bool, reference: Bool) {
        self.name = name
        self.isImage = isImage
        self.reference = reference
    }

    public var body: some View {
        Label {
            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
        } icon: {
            if (name as NSString).pathExtension.isEmpty {
                Image(systemName: isImage ? "photo" : (reference ? "at" : "doc"))
            } else {
                HStack(spacing: 2) {
                    if reference { Image(systemName: "at").font(.caption2) }
                    WorkspaceFileIcon(name).frame(width: 16, height: 16)
                }
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(VeilTheme.primaryText)
    }
}

/// An agent message rendered as Markdown. Agent text is shown, never executed (SEC-06).
public struct AssistantMessageView: View {
    let item: VPItem
    var meta: AssistantMessageMeta? = nil
    var loadFullText: ((String) -> Void)? = nil
    var onFork: (() -> Void)? = nil
    var onQuote: (() -> Void)? = nil
    var onOpenTurnDiff: ((String) -> Void)? = nil
    var onRollbackTurn: ((String) -> Void)? = nil
    var retryActions: AssistantRetryActions? = nil
    public init(_ item: VPItem, meta: AssistantMessageMeta? = nil,
                loadFullText: ((String) -> Void)? = nil, onFork: (() -> Void)? = nil,
                onQuote: (() -> Void)? = nil,
                onOpenTurnDiff: ((String) -> Void)? = nil,
                onRollbackTurn: ((String) -> Void)? = nil,
                retryActions: AssistantRetryActions? = nil) {
        self.item = item
        self.meta = meta
        self.loadFullText = loadFullText
        self.onFork = onFork
        self.onQuote = onQuote
        self.onOpenTurnDiff = onOpenTurnDiff
        self.onRollbackTurn = onRollbackTurn
        self.retryActions = retryActions
    }

    /// Some Claude-compatible gateways append an incomplete tool delimiter
    /// as its own paragraph. Keep the source intact, including code examples.
    static func displayText(_ text: String) -> String {
        let marker = "<｜DSML｜function_calls"
        guard text.hasSuffix(marker), !text.contains("```"), !text.contains("~~~") else { return text }
        var remaining = text[...]
        while remaining.hasSuffix(marker) {
            var paragraph = remaining
            repeat { paragraph = paragraph.dropLast(marker.count) } while paragraph.hasSuffix(marker)
            guard paragraph.hasSuffix("\n\n") else { break }
            remaining = paragraph.dropLast(2)
        }
        return String(remaining)
    }

    private var messageActions: AssistantMessageFooter {
        AssistantMessageFooter(text: Self.displayText(item.text), meta: meta, onFork: onFork, onQuote: onQuote,
                               onOpenTurnDiff: onOpenTurnDiff, onRollbackTurn: onRollbackTurn,
                               retryActions: retryActions, copyConfirmation: $copyConfirmation)
    }

    @Environment(\.veilFontScale) private var fontScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var standaloneCard: MarkdownCallout? {
        guard item.turnID.isEmpty, item.status == .completed, !item.textTruncated,
              item.text.hasPrefix("> [!"), item.text.utf8.count < 2048,
              meta == nil, retryActions == nil, onFork == nil, onRollbackTurn == nil else { return nil }
        return MarkdownCallout.standalone(MarkdownRenderingCache.shared.blocks(for: item.text))
    }

    public var body: some View {
        if !item.text.isEmpty, Self.displayText(item.text).isEmpty, !item.textTruncated {
            EmptyView()
        } else if let card = standaloneCard {
            MarkdownCalloutView(callout: card, size: 14 * fontScale * VeilDynamicType.multiplier(for: dynamicTypeSize),
                                muted: false, actions: messageActions)
        } else {
            message
        }
    }

    @State private var hovering: Bool?
    @State private var copyConfirmation: UUID?

    private var message: some View {
        // Progress updates have only copy/quote. Keep these next to the text
        // so finishing a sentence never inserts an invisible footer row.
        let inline = !item.turnID.isEmpty && meta == nil && onFork == nil && retryActions == nil && onRollbackTurn == nil
        let hasActions = item.status != .inProgress && item.text.contains { !$0.isWhitespace }
        return VStack(alignment: .leading, spacing: 6) {
            // Preserve the Markdown subtree when a streamed reply gains its
            // final actions. Hidden controls must not narrow the live text.
            HStack(alignment: .top, spacing: 8) {
                // A finite height from the HStack can shrink mixed image and PDF
                // previews while the row still reserves their full height.
                MarkdownView(Self.displayText(item.text)).equatable()
                    .fixedSize(horizontal: false, vertical: true)
                if inline && hasActions {
                    MessageActionBar(hovering: $hovering, placement: .inline(quote: onQuote != nil), copied: copyConfirmation != nil) {
                        messageActions.fixedSize()
                    }
                }
            }
            if item.textTruncated, let loadFullText {
                Button { loadFullText(item.id) } label: {
                    Text("timeline.show_full", bundle: .module)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.accent)
                }
                .buttonStyle(.plain)
            }
            if !inline, hasActions {
                MessageActionBar(hovering: $hovering, placement: .footer, copied: copyConfirmation != nil) { messageActions }
                    .padding(.top, 2)
            }
        }
        .contentShape(Rectangle())
        .onHover { if $0 || hovering != nil { hovering = $0 } }
    }
}

/// Follow incoming text while streaming, then settle on a readable heading or sentence.
public enum ThoughtPreview {
    private static let maxSourceLength = 4096
    private static let maxPreviewLength = 280
    private static let boldHeadingRegex = try! NSRegularExpression(pattern: #"^\s*\*\*([^*\r\n]+)\*\*[ \t]*$"#, options: .anchorsMatchLines)
    private static let linkRegex = try! NSRegularExpression(pattern: #"!?\[([^\]]*)\]\((?:\\.|[^\\()]|\((?:\\.|[^\\()])*\))*\)"#)
    private static let linePrefixRegex = try! NSRegularExpression(pattern: #"^[ \t]*(?:#{1,6}|[-*+]|\d+\.)[ \t]+"#, options: .anchorsMatchLines)
    private static let pairedBoldRegex = try! NSRegularExpression(pattern: #"\*\*([^*\n]+)\*\*"#)
    private static let unclosedBoldRegex = try! NSRegularExpression(pattern: #"(?:^|(?<=\s))\*\*(?=[^\s*])"#)
    private static let italicAsteriskRegex = try! NSRegularExpression(pattern: #"(^|[^\w*])\*(?!\s)([^*\n]+)(?<!\s)\*(?![\w*])"#)
    private static let italicUnderscoreRegex = try! NSRegularExpression(pattern: #"(^|\W)_(?![\s_])((?:[^_\n]|(?<=\w)_(?=\w))+)(?<![\s_])_(?!\w)"#)
    private static let sentenceEndRegex = try! NSRegularExpression(pattern: #"[.?!]["'”’)]?(?=\s)|[。！？]["'”’）」』]?"#)

    public static func liveLine(_ markdown: String, streaming: Bool = false) -> String? {
        if streaming {
            // Bound Markdown cleanup independently of the length of the turn.
            let tail = markdown.suffix(768)
            // A just-opened code fence or list marker has no readable text.
            // Keep the previous line until the new one has content.
            let lines = tail.split(whereSeparator: \.isNewline)
            guard let recent = lines.reversed().lazy.map({ clean(String($0), clipSentence: false) })
                .first(where: { !$0.isEmpty }) else { return nil }
            // A final period belongs to the preview until the next sentence starts.
            let ns = recent as NSString
            let endings = sentenceEndRegex.matches(in: recent, range: NSRange(location: 0, length: ns.length))
            let start = endings.last { NSMaxRange($0.range) < ns.length }.map { NSMaxRange($0.range) } ?? 0
            return String(ns.substring(from: start).trimmingCharacters(in: .whitespaces).suffix(maxPreviewLength))
        }
        guard markdown.contains(where: { !$0.isWhitespace }) else { return nil }
        let tail = String(markdown.suffix(maxSourceLength))
        let tailNS = tail as NSString
        let headingMatches = boldHeadingRegex.matches(in: tail, range: NSRange(location: 0, length: tailNS.length))
        if let last = headingMatches.last, last.numberOfRanges > 1 {
            let rawHeading = tailNS.substring(with: last.range(at: 1))
            let cleaned = clean(rawHeading, clipSentence: false)
            if !cleaned.isEmpty { return cap(cleaned) }
        }
        let head = String(markdown.prefix(768))
        let cleaned = clean(head, clipSentence: true)
        return cleaned.isEmpty ? nil : cap(cleaned)
    }

    private static func clean(_ source: String, clipSentence: Bool) -> String {
        var text = replace(linkRegex, in: source, template: "$1")
        text = replace(linePrefixRegex, in: text, template: "")
        text = text.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "~~", with: "")
        text = replace(pairedBoldRegex, in: text, template: "$1")
        text = replace(unclosedBoldRegex, in: text, template: "")
        text = replace(italicAsteriskRegex, in: text, template: "$1$2")
        text = replace(italicUnderscoreRegex, in: text, template: "$1$2")
        let normalized = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        guard clipSentence else { return normalized }
        let ns = normalized as NSString
        if let end = sentenceEndRegex.firstMatch(in: normalized, range: NSRange(location: 0, length: ns.length)) {
            return ns.substring(to: end.range.location + end.range.length)
        }
        return normalized
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func cap(_ text: String) -> String {
        text.count > maxPreviewLength ? String(text.prefix(maxPreviewLength - 1)) + "…" : text
    }
}

public struct LiveShimmer: ViewModifier {
    let active: Bool
    let tint: Color?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(active: Bool, tint: Color? = nil) {
        self.active = active
        self.tint = tint
    }

    public func body(content: Content) -> some View {
        if active, !reduceMotion {
            // The band is a Core Animation layer: the sweep costs the app nothing per frame.
            content
                .overlay {
                    ShimmerSweep(color: tint ?? VeilTheme.primaryText.opacity(0.45))
                        .allowsHitTesting(false)
                        .mask(content)
                }
        } else {
            content
        }
    }
}

public extension EnvironmentValues {
    /// Extra actions belong in the existing hover footer, outside the text layout.
    @Entry var timelineMessageAccessory: AnyView?
}
