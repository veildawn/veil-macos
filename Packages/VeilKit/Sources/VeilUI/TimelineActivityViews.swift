import SwiftUI
import VeilProtocol

public enum WorkingHeader: Equatable, Sendable {
    case preparing
    case compacting(startedAtMs: Int64)
    case working(startedAtMs: Int64)
}

public struct WorkingHeaderRowView: View {
    let header: WorkingHeader
    let awaitingUser: Bool
    public init(_ header: WorkingHeader, awaitingUser: Bool = false) {
        self.header = header
        self.awaitingUser = awaitingUser
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                switch header {
                case .preparing:
                    Text(verbatim: VeilLabels.status(.preparing))
                        .modifier(LiveShimmer(active: true))
                case let .compacting(startedAtMs):
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 11))
                    if startedAtMs > 0 {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(verbatim: VeilLabels.string("turn.compacting \(elapsed(from: startedAtMs, now: context.date))"))
                                .monospacedDigit()
                                .modifier(LiveShimmer(active: true))
                        }
                    } else {
                        Text(verbatim: VeilLabels.string("notice.compaction.in_progress"))
                            .modifier(LiveShimmer(active: true))
                    }
                case let .working(startedAtMs):
                    // Keep one orb alive across step changes and outside the timer's updates.
                    if !awaitingUser {
                        ThinkingOrbView(size: 18)
                    }
                    if startedAtMs > 0 {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(verbatim: VeilLabels.string("turn.working \(elapsed(from: startedAtMs, now: context.date))"))
                                .monospacedDigit()
                        }
                    } else {
                        Text(verbatim: VeilLabels.string("turn.working.plain"))
                    }
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 13))
            .foregroundStyle(VeilTheme.secondaryText)
            Rectangle().fill(VeilTheme.separator.opacity(0.6)).frame(height: 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func elapsed(from startedAtMs: Int64, now: Date) -> String {
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        return VeilLabels.duration(milliseconds: max(0, nowMs - startedAtMs))
    }
}

public struct TurnFold: Identifiable, Equatable, Sendable {
    public let turnID: String
    public var id: String { "turn-fold:\(turnID)" }
    public let anchorRowID: String
    public let hiddenRowIDs: Set<String>
    public let startedAtMs: Int64
    public let completedAtMs: Int64
    public let interrupted: Bool
    public let changeStats: VPChangeStats?

    public init(turnID: String, anchorRowID: String, hiddenRowIDs: Set<String>,
                startedAtMs: Int64, completedAtMs: Int64, interrupted: Bool,
                changeStats: VPChangeStats? = nil) {
        self.turnID = turnID
        self.anchorRowID = anchorRowID
        self.hiddenRowIDs = hiddenRowIDs
        self.startedAtMs = startedAtMs
        self.completedAtMs = completedAtMs
        self.interrupted = interrupted
        self.changeStats = changeStats
    }

    public var label: String {
        if startedAtMs > 0, completedAtMs >= startedAtMs {
            let formatted = VeilLabels.duration(milliseconds: completedAtMs - startedAtMs, minimumOneSecond: true)
            return interrupted ? VeilLabels.string("turn.stopped \(formatted)") : VeilLabels.string("turn.worked \(formatted)")
        }
        return interrupted ? VeilLabels.string("turn.stopped.plain") : VeilLabels.string("turn.worked.plain")
    }
}

public struct TurnFoldRowView: View, Equatable {
    let fold: TurnFold
    let expanded: Bool
    let chat: Bool
    let onOpenTurnDiff: ((String) -> Void)?
    let hasOpenTurnDiff: Bool
    let toggle: () -> Void

    public init(_ fold: TurnFold, expanded: Bool, chat: Bool = false,
                onOpenTurnDiff: ((String) -> Void)? = nil,
                toggle: @escaping () -> Void) {
        self.fold = fold
        self.expanded = expanded
        self.chat = chat
        self.onOpenTurnDiff = onOpenTurnDiff
        hasOpenTurnDiff = onOpenTurnDiff != nil
        self.toggle = toggle
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fold == rhs.fold && lhs.expanded == rhs.expanded && lhs.chat == rhs.chat
            && lhs.hasOpenTurnDiff == rhs.hasOpenTurnDiff
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: toggle) {
                    HStack(spacing: 6) {
                        if chat { Image(systemName: "clock") }
                        Text(verbatim: fold.label)
                            .monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .foregroundStyle(VeilTheme.tertiaryText)
                        if !chat { Spacer(minLength: 0) }
                    }
                    .font(.system(size: chat ? 12 : 13))
                    .foregroundStyle(chat ? VeilTheme.chatInk : VeilTheme.secondaryText)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("turn.fold.toggle", bundle: .module))

                if let stats = fold.changeStats, stats.files > 0 {
                    if let onOpenTurnDiff {
                        Button { onOpenTurnDiff(fold.turnID) } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus.forwardslash.minus")
                                    .font(.system(size: 10))
                                    .foregroundStyle(VeilTheme.tertiaryText)
                                if !chat {
                                    Text("message.turn_changes \(Int(stats.files))", bundle: .module).font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                                }
                                ChangeCounts(additions: Int(stats.additions), deletions: Int(stats.deletions))
                            }
                            .timelineRowHover()
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(Text("turn.fold.view_diff", bundle: .module))
                    } else {
                        ChangeCounts(additions: Int(stats.additions), deletions: Int(stats.deletions))
                    }
                }
            }
            if !chat { Rectangle().fill(VeilTheme.separator.opacity(0.6)).frame(height: 1) }
        }
        .padding(.horizontal, chat ? 12 : 0)
        .padding(.vertical, chat ? 6 : 0)
        .background { if chat { Capsule().fill(VeilTheme.surface) } }
        .frame(maxWidth: .infinity, alignment: chat ? .center : .leading)
    }
}

public enum BottomLiveStatus: Equatable, Sendable {
    case startingAgent(driver: String)
    case waitingSubagents(count: Int)
    case queued
    case processing
    case runningCommands(Int)
}

public struct BottomLiveStatusView: View {
    let status: BottomLiveStatus
    let showsOrb: Bool
    public init(_ status: BottomLiveStatus, showsOrb: Bool = true) {
        self.status = status
        self.showsOrb = showsOrb
    }

    @ViewBuilder private var orb: some View {
        if showsOrb { ThinkingOrbView(size: 18).frame(width: 16, height: 16) }
    }

    public var body: some View {
        HStack(spacing: 7) {
            switch status {
            case let .startingAgent(driver):
                AgentLogo(driver, size: 13)
                Text(verbatim: VeilLabels.string("turn.starting_agent \(VeilLabels.driver(driver))"))
                    .modifier(LiveShimmer(active: true))
            case let .waitingSubagents(count):
                ProgressView().controlSize(.mini)
                Text(verbatim: VeilLabels.string("turn.waiting_subagents \(count)"))
                    .modifier(LiveShimmer(active: true))
            case .queued:
                Image(systemName: "clock")
                    .font(.system(size: 11))
                Text(verbatim: VeilLabels.status(.queued))
            case let .runningCommands(count):
                orb
                Text(verbatim: VeilLabels.string("activity.running.commands \(count)"))
                    .modifier(LiveShimmer(active: true))
            case .processing:
                orb
                Text(verbatim: VeilLabels.string("activity.running.processing"))
                    .foregroundStyle(VeilTheme.primaryText.opacity(0.8))
                    .modifier(LiveShimmer(active: true))
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(VeilTheme.secondaryText)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }
}

/// The work between messages, folded to one line ("Ran 2 commands and edited
/// 3 files"). While the agent works, the line shows the step it is on.
public struct ActivityGroupView: View {
    @Environment(\.timelineFindQuery) private var query
    @Environment(\.veilChatActivity) private var chatActivity
    @Environment(\.timelineApprovalItemIDs) private var approvals
    @Environment(\.veilToolDensity) private var toolDensity
    @Environment(\.veilOpenBrowser) private var openBrowser
    let group: ActivityGroup
    let turnActive: Bool
    let isLiveTrailing: Bool
    var workspaceRoot: String? = nil
    var openFileDiff: ((String) -> Void)? = nil
    var isExpanded: Bool? = nil
    var onToggleExpanded: (() -> Void)? = nil
    var loadFullText: ((String) -> Void)? = nil
    var watchCommandOutput: ((String) -> AsyncStream<CommandOutputChunk>)? = nil
    @State private var expanded = false

    public init(_ group: ActivityGroup, turnActive: Bool, isLiveTrailing: Bool = false,
                workspaceRoot: String? = nil,
                openFileDiff: ((String) -> Void)? = nil,
                isExpanded: Bool? = nil,
                onToggleExpanded: (() -> Void)? = nil,
                loadFullText: ((String) -> Void)? = nil,
                watchCommandOutput: ((String) -> AsyncStream<CommandOutputChunk>)? = nil) {
        self.group = group
        self.turnActive = turnActive
        self.isLiveTrailing = isLiveTrailing
        self.workspaceRoot = workspaceRoot
        self.openFileDiff = openFileDiff
        self.isExpanded = isExpanded
        self.onToggleExpanded = onToggleExpanded
        self.loadFullText = loadFullText
        self.watchCommandOutput = watchCommandOutput
    }

    private var pending: VPItem? { group.pendingApproval(in: approvals) }
    @State private var hovered = false
    @FocusState private var focused: Bool
    private var liveItem: VPItem? {
        guard !chatActivity, turnActive, pending == nil else { return nil }
        return group.liveItem(trailing: isLiveTrailing)
    }
    private var isLive: Bool { liveItem != nil }
    private var isGroupExpanded: Bool {
        isExpanded ?? (toolDensity == .detailed ? !expanded : expanded)
    }

    public var body: some View {
        if !chatActivity, !group.turnID.isEmpty, group.items.count == 1,
           let item = group.items.first, item.kind == .reasoning {
            ReasoningDisclosure(item: item, live: isLive,
                                expanded: isGroupExpanded, preview: toolDensity != .minimal,
                                toggle: toggleExpansion, loadFullText: loadFullText)
        } else if toolDensity == .standard, !chatActivity, !isLive, pending == nil, let item = group.directTool {
            ActivityEntryView(item: item, active: turnActive, workspaceRoot: workspaceRoot,
                              watchCommandOutput: watchCommandOutput, directExpansion: isGroupExpanded,
                              onToggle: toggleExpansion)
        } else {
            groupedActivity
        }
    }

    private var groupedActivity: some View {
        let expandable = group.hasDetails
        return VStack(alignment: .leading, spacing: 8) {
            headerSection(expandable: expandable)

            if expandable, isGroupExpanded {
                let details = group.detailItems
                let omitted = group.omittedWebCount
                let longList = details.count > 9
                let entries = Group {
                    ForEach(details, id: \.id) { item in
                        ActivityEntryView(item: item, active: turnActive, workspaceRoot: workspaceRoot,
                                          openFileDiff: openFileDiff, loadFullText: loadFullText,
                                          watchCommandOutput: watchCommandOutput)
                    }
                    if omitted > 0 {
                        Text("activity.web.noDetails \(omitted)", bundle: .module)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                }
                HStack(alignment: .top, spacing: 11) {
                    Rectangle()
                        .fill(VeilTheme.separator.opacity(0.75))
                        .frame(width: 1)
                    Group {
                        if longList || (query.isEmpty && details.contains { $0.kind == .reasoning }) {
                            ScrollViewReader { proxy in
                                AutoFollowingScrollView(isLive: isLive, topFadeHeight: 20) {
                                    if longList {
                                        LazyVStack(alignment: .leading, spacing: 5) { entries }
                                            .padding(.trailing, 4)
                                    } else {
                                        VStack(alignment: .leading, spacing: 5) { entries }
                                            .padding(.trailing, 4)
                                    }
                                }
                                .frame(maxHeight: longList ? 280 : ReasoningText.maxHeight, alignment: .top)
                                .task(id: query) {
                                    guard !query.isEmpty, let match = details.first(where: {
                                        TimelineSearch.itemMatches($0, needle: query, workspaceRoot: workspaceRoot, locale: .current)
                                    }) else { return }
                                    await Task.yield()
                                    if !Task.isCancelled { proxy.scrollTo(match.id, anchor: .center) }
                                }
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 5) { entries }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 5)
                .transition(.identity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggleExpansion() {
        withAnimation(isLive ? nil : .easeOut(duration: 0.15)) {
            if let onToggleExpanded { onToggleExpanded() } else { expanded.toggle() }
        }
    }

    @ViewBuilder
    private func headerSection(expandable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if toolDensity != .minimal, isLiveTrailing, isLive, !isGroupExpanded, let thoughtLine = group.latestThoughtLine {
                if expandable {
                    Button(action: toggleExpansion) {
                        thoughtPreview(thoughtLine)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("activity.toggle", bundle: .module))
                } else {
                    thoughtPreview(thoughtLine)
                }
            }

            HStack(alignment: .center, spacing: 8) {
                if expandable {
                    Button(action: toggleExpansion) {
                        heading(expandable: true)
                    }
                    .buttonStyle(.plain)
                    .focused($focused)
                    .onHover { hovered = $0 }
                    .accessibilityHint(Text("activity.toggle", bundle: .module))
                } else {
                    heading(expandable: false)
                }

                if group.hasBrowserActions, let openBrowser {
                    openBrowserButton(openBrowser)
                }
            }
        }
    }

    private func thoughtPreview(_ thoughtLine: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "brain")
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.tertiaryText)
                .padding(.top, 2)
            Text(verbatim: thoughtLine)
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1, reservesSpace: true)
                .truncationMode(group.current?.kind == .reasoning ? .head : .tail)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func openBrowserButton(_ action: TimelineVoidAction) -> some View {
        Button { action() } label: {
            HStack(alignment: .center, spacing: 4) {
                Image(systemName: "macwindow")
                    .font(.system(size: 10))
                Text("activity.browser.open", bundle: .module)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .foregroundStyle(VeilTheme.secondaryText)
            .timelineRowHover()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .layoutPriority(1)
        .help(Text("activity.browser.open.help", bundle: .module))
    }

    private func heading(expandable: Bool) -> some View {
        let native = !chatActivity && !group.turnID.isEmpty
        let command = liveItem.map { $0.kind == .command } ?? (group.summaryIcon == "terminal")
        return HStack(alignment: .center, spacing: 7) {
            if pending != nil {
                Image(systemName: "hand.raised").foregroundStyle(VeilTheme.warning)
            } else {
                let icon = liveItem?.kind == .reasoning ? "brain" : group.summaryIcon
                Image(systemName: native && command ? "terminal" : icon)
                    .font(.system(size: 12))
                    .frame(width: 16)
                    .foregroundStyle(!isLive && group.latestToolFailed ? VeilTheme.danger : VeilTheme.secondaryText)
            }
            headingText
                .lineLimit(1)
                .truncationMode(.middle)
                .modifier(LiveShimmer(active: isLive))
            if expandable {
                Image(systemName: "chevron.right")
                    .font(.system(size: native ? 10 : 9, weight: native ? .medium : .semibold))
                    .rotationEffect(.degrees(isGroupExpanded ? 90 : 0))
                    .foregroundStyle(native ? VeilTheme.secondaryText : VeilTheme.tertiaryText)
            }
            if native {
                Spacer(minLength: 0)
                if !isLive, hovered || focused, let ms = group.items.first?.createdAtMs, ms > 0 {
                    Text(Date(timeIntervalSince1970: Double(ms) / 1000), style: .time)
                        .font(.system(size: 12))
                        .fixedSize()
                }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(VeilTheme.secondaryText)
        .padding(.horizontal, native ? 4 : 0)
        .frame(minHeight: native ? 24 : nil)
        .background(hovered && native ? VeilTheme.rowHover : .clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
    }

    @ViewBuilder private var headingText: some View {
        // Let SwiftUI resolve the count with the same locale as the history cards.
        if let pending {
            Text(verbatim: Self.approvalHeadline(pending, workspaceRoot: workspaceRoot))
        } else if !isLive, !chatActivity, !group.hasFailure, group.items.first?.turnID.isEmpty == true,
           group.commandCount > 0, group.declinedCount == 0,
           group.items.allSatisfy({ $0.kind == .command || $0.kind == .reasoning }) {
            Text("activity.commands \(group.commandCount)", bundle: .module)
        } else {
            Text(verbatim: headline)
        }
    }

    private var headline: String {
        if isLive || (chatActivity && turnActive && group.runningCommandCount > 0) {
            return Self.liveHeadline(for: group, trailing: isLiveTrailing, workspaceRoot: workspaceRoot)
        }
        if !chatActivity, !group.turnID.isEmpty, group.summaryIcon == "terminal",
           !group.hasFailure, group.declinedCount == 0,
           group.commandCount == 1, let command = group.items.last(where: { $0.kind == .command }),
           command.status == .completed {
            return CommandPresentation.title(command, workspaceRoot: workspaceRoot)
        }
        return Self.summary(group)
    }


}

/// One step inside an expanded activity row.
struct ActivityEntryView: View {
    let item: VPItem
    let active: Bool
    var workspaceRoot: String? = nil
    var openFileDiff: ((String) -> Void)? = nil
    var loadFullText: ((String) -> Void)? = nil
    var watchCommandOutput: ((String) -> AsyncStream<CommandOutputChunk>)? = nil
    var directExpansion: Bool? = nil
    var onToggle: (() -> Void)? = nil
    @State private var expanded = false
    @Environment(\.timelineDetails) private var details
    private var showOutput: Bool { directExpansion ?? details?.isExpanded(item.id) ?? expanded }

    private func toggleOutput() {
        if let onToggle { onToggle() }
        else if let details { details.toggle(item.id) }
        else { expanded.toggle() }
    }

    var body: some View {
        switch item.kind {
        case .assistantMessage:
            MarkdownView(item.text, fontSize: 13).equatable()
        case .reasoning:
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    if item.turnID.isEmpty { Text("activity.progress", bundle: .module) }
                    else { Text("item.reasoning", bundle: .module) }
                } icon: { Image(systemName: item.turnID.isEmpty ? "clock" : "brain") }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                ReasoningText(item: item)
                if item.textTruncated, let loadFullText {
                    Button { loadFullText(item.id) } label: {
                        Text("timeline.show_full", bundle: .module)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .task(id: item.id) { loadFullText(item.id) }
                }
            }
        case .command:
            let history = item.turnID.isEmpty
            let expandable = !history || item.commandCaption != nil || item.status == .inProgress
                || !item.command.outputSummary.isEmpty || item.command.outputBytes > 0
            let summaryOnly = history && !expandable
            let displayed = history
                ? item.commandCaption ?? CommandPresentation.displayText(item.command.command, workspaceRoot: workspaceRoot)
                : CommandPresentation.detailLabel(item, workspaceRoot: workspaceRoot)
            let rawCommand = item.command.command.trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(alignment: .leading, spacing: 6) {
                if summaryOnly {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: "terminal").foregroundStyle(VeilTheme.secondaryText).frame(width: 15)
                        TimelineText(HiddenControlVisuals.visualize(rawCommand))
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(VeilTheme.primaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        outcome
                    }
                } else {
                    Button(action: toggleOutput) {
                        HStack(spacing: 7) {
                            Image(systemName: "terminal")
                                .font(.system(size: 12))
                                .frame(width: 16)
                                .foregroundStyle(item.isEffectivelyFailed ? VeilTheme.danger : VeilTheme.tertiaryText)
                            TimelineText(displayed)
                                .font(.system(size: 13))
                                .foregroundStyle(history ? VeilTheme.primaryText : VeilTheme.secondaryText)
                                .multilineTextAlignment(.leading)
                                .lineLimit(history ? 2 : 1)
                                .truncationMode(history ? .middle : .tail)
                            if expandable {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .rotationEffect(.degrees(showOutput ? 90 : 0))
                                    .foregroundStyle(VeilTheme.tertiaryText)
                            }
                            Spacer(minLength: 0)
                            if history || item.isEffectivelyFailed || item.status == .inProgress { outcome }
                        }
                        .timelineRowHover(enabled: expandable)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!expandable)
                }
                if showOutput, expandable {
                    CommandActivityDetail(item: item, subscribe: watchCommandOutput)
                        .activityDetailInsets()
                }
            }
        case .fileChange:
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(item.fileChanges.enumerated()), id: \.offset) { _, change in
                    let shortPath = ActivityPathFormatter.relative(change.path, workspaceRoot: workspaceRoot)
                    let row = HStack(spacing: 7) {
                        Image(systemName: item.isAppliedFileChange ? icon(change.kind) : "doc")
                            .frame(width: 15)
                            .foregroundStyle(VeilTheme.tertiaryText)
                        TimelineText(HiddenControlVisuals.visualize(shortPath))
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if item.isAppliedFileChange {
                            ChangeCounts(additions: Int(change.additions), deletions: Int(change.deletions))
                        }
                        Spacer(minLength: 0)
                        if !item.isAppliedFileChange { outcome }
                    }
                    if item.isAppliedFileChange, let openFileDiff {
                        Button { openFileDiff(change.path) } label: {
                            row
                                .timelineRowHover(enabled: true)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(Text("activity.file.open_diff", bundle: .module))
                    } else {
                        row
                    }
                }
            }
        case .toolCall:
            let expandable = !item.toolCall.argumentsSummary.isEmpty || !item.toolCall.resultSummary.isEmpty
            let isBuiltIn = ToolCallPresentation.category(for: item.toolCall) != .external
            let label = HStack(spacing: 7) {
                Image(systemName: ToolCallPresentation.icon(for: item.toolCall))
                    .font(.system(size: 12))
                    .frame(width: 16)
                    .foregroundStyle(item.isEffectivelyFailed ? VeilTheme.danger : VeilTheme.tertiaryText)
                TimelineText(ToolCallPresentation.label(for: item.toolCall, status: item.status, workspaceRoot: workspaceRoot))
                    .font(.system(size: 13, design: isBuiltIn ? .default : .monospaced))
                    .foregroundStyle(directExpansion == nil ? VeilTheme.primaryText : VeilTheme.secondaryText)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if expandable {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(showOutput ? 90 : 0))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                Spacer(minLength: 8)
                outcome
            }
            .timelineRowHover(enabled: expandable)
            .contentShape(Rectangle())
            VStack(alignment: .leading, spacing: 6) {
                if expandable {
                    Button {
                        toggleOutput()
                    } label: { label }
                    .buttonStyle(.plain)
                } else {
                    label
                }
                if item.turnID.isEmpty, !item.attachments.isEmpty {
                    HistoryAttachmentViews(item: item)
                }
                if showOutput, expandable {
                    ToolCallDetailView(item: item, workspaceRoot: workspaceRoot)
                        .activityDetailInsets()
                }
            }
        case .webSearch:
            HStack(spacing: 7) {
                Image(systemName: "globe")
                    .frame(width: 15)
                    .foregroundStyle(VeilTheme.tertiaryText)
                TimelineText(item.webSearchDetail ?? VeilLabels.string("item.webTool"))
                    .font(.system(size: 13)).foregroundStyle(VeilTheme.primaryText).lineLimit(2)
                Spacer(minLength: 8)
                outcome
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var outcome: some View {
        switch item.status {
        case .inProgress:
            if active { ProgressView().controlSize(.mini) }
        case .declined:
            declined
        case .interrupted:
            Text("item.status.interrupted", bundle: .module).font(.system(size: 11)).foregroundStyle(VeilTheme.tertiaryText)
        case .failed where !item.command.hasExitCode:
            Image(systemName: "xmark.circle").foregroundStyle(VeilTheme.danger)
        default:
            if item.command.hasExitCode {
                Text("item.command.exit \(Int(item.command.exitCode))", bundle: .module)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(item.command.exitCode == 0 ? VeilTheme.tertiaryText : VeilTheme.danger)
            } else if item.status == .completed && item.isEffectivelyFailed {
                Image(systemName: "xmark.circle").foregroundStyle(VeilTheme.danger)
            }
        }
    }

    private var declined: some View {
        Text("item.status.declined", bundle: .module).font(.system(size: 11)).foregroundStyle(VeilTheme.tertiaryText)
    }

    private func icon(_ kind: VPFileChangeKind) -> String {
        switch kind {
        case .add: "plus.square"
        case .delete: "minus.square"
        case .move: "arrow.right.square"
        default: "pencil"
        }
    }
}

public struct ChangeCounts: View {
    let additions: Int
    let deletions: Int

    public init(additions: Int, deletions: Int) {
        self.additions = additions
        self.deletions = deletions
    }

    public var body: some View {
        HStack(spacing: 4) {
            Text(verbatim: "+\(additions)").foregroundStyle(VeilTheme.added)
            Text(verbatim: "−\(deletions)").foregroundStyle(VeilTheme.removed)
        }
        .font(.system(size: 11.5, design: .monospaced))
    }
}

public enum VeilNoticeAction: Sendable {
    case compactNow
    case switchAgent(driver: String)
}

/// Host notices and errors, rendered from their codes (§19.1).
public struct NoticeRowView: View {
    let item: VPItem
    let turnActive: Bool
    var onAction: ((VeilNoticeAction) -> Void)? = nil
    public init(_ item: VPItem, turnActive: Bool = false, onAction: ((VeilNoticeAction) -> Void)? = nil) {
        self.item = item
        self.turnActive = turnActive
        self.onAction = onAction
    }

    public var body: some View {
        if item.kind == .error, item.hasError {
            if item.error.code == "provider.upstream_retrying" {
                if item.status == .failed || (item.status == .inProgress && turnActive) {
                    RetryStatusView(error: item.error, failed: item.status == .failed)
                }
            } else {
                Label {
                    Text(verbatim: VeilLabels.error(item.error))
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if item.notice.code == "compaction", item.status == .inProgress, turnActive {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(verbatim: Self.text(item.notice, status: item.status))
            }
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.tertiaryText)
            .frame(maxWidth: .infinity, alignment: .center)
        } else {
            HStack(spacing: 8) {
                Text(verbatim: Self.text(item.notice, status: item.status))
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.tertiaryText)
                if let (label, action) = Self.action(for: item.notice), let onAction {
                    Button {
                        onAction(action)
                    } label: {
                        Text(verbatim: label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(VeilTheme.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(VeilTheme.accent.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private static func action(for notice: VPNotice) -> (String, VeilNoticeAction)? {
        switch notice.code {
        case "switch.recommended":
            guard let target = notice.args["to"], !target.isEmpty else { return nil }
            return (VeilLabels.string("notice.action.switch_agent"), .switchAgent(driver: target))
        case "thread.idle_compaction_suggested":
            return (VeilLabels.string("notice.action.compact_now"), .compactNow)
        default:
            return nil
        }
    }

    /// Notices with arguments substitute them into the localized format;
    /// plain ones are static strings (§19.1).
    nonisolated static func text(_ notice: VPNotice, status: VPItemStatus) -> String {
        switch notice.code {
        case "role.selected", "role.fallback":
            let label = [notice.args["role"], notice.args["agent"], notice.args["model"]]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return notice.code == "role.fallback" ? VeilLabels.string("notice.role.fallback \(label)") :
                VeilLabels.string("notice.role.selected \(label)")
        case "integration.done":
            return VeilLabels.string("notice.integration.done")
        case "integration.stopped":
            let files = HiddenControlVisuals.visualize(notice.args["files"] ?? "")
            let reason: String = switch notice.args["step"] {
            case "rebase": VeilLabels.string("notice.integration.rebase")
            case "verify": VeilLabels.string("notice.integration.verify")
            case "merge": VeilLabels.string("notice.integration.merge")
            case "push", "pr": VeilLabels.string("notice.integration.publish")
            default: VeilLabels.string("notice.integration.changed")
            }
            return files.isEmpty ? reason : reason + "\n" + files
        case "turn.resumed":
            return VeilLabels.string("notice.turn.resumed")
        case "pipeline.stage":
            return VeilLabels.string("notice.pipeline.stage")
        case "pipeline.missing_report":
            return VeilLabels.string("notice.pipeline.missing_report")
        case "role.returned":
            return VeilLabels.string("notice.role.returned \(notice.args["role"] ?? "")")
        case "role.delivery_failed":
            return VeilLabels.string("notice.role.delivery_failed \(notice.args["role"] ?? "")")
        case "compaction":
            let before = notice.args["before"].flatMap(UInt64.init).map {
                $0.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
            }
            let after = notice.args["after"].flatMap(UInt64.init).map {
                $0.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
            }
            switch status {
            case .inProgress:
                if let before {
                    return VeilLabels.string("notice.compaction.in_progress_tokens \(before)")
                }
                return VeilLabels.string("notice.compaction.in_progress")
            case .completed:
                if let before, let after {
                    return VeilLabels.string("notice.compaction.completed_range \(before) \(after)")
                } else if let after {
                    return VeilLabels.string("notice.compaction.completed_after \(after)")
                } else if let before {
                    return VeilLabels.string("notice.compaction.completed_before \(before)")
                }
                return VeilLabels.string("notice.compaction.completed")
            default:
                return VeilLabels.string("notice.compaction.failed")
            }
        case "workspace.branch_changed":
            return VeilLabels.string("notice.workspace.branch_changed \(notice.args["from"] ?? "") \(notice.args["to"] ?? "")")
        case "workspace.recovery_saved":
            return VeilLabels.string("notice.workspace.recovery_saved \(notice.args["ref"] ?? "")")
        case "guardrail.blocked":
            let detail = "\(notice.args["rule"] ?? "") \(notice.args["command"] ?? "")"
            return VeilLabels.string("notice.guardrail.blocked \(detail)")
        case "thread.rolled_back":
            let turns = notice.args["turns"] ?? "1"
            return notice.args["restored"] == "1"
                ? VeilLabels.string("notice.thread.rolled_back_files \(turns)")
                : VeilLabels.string("notice.thread.rolled_back \(turns)")
        case "switch.auto_applied":
            return VeilLabels.string("notice.switch.auto_applied \(notice.args["from"] ?? "") \(notice.args["to"] ?? "")")
        case "switch.recommended":
            return VeilLabels.string("notice.switch.recommended \(notice.args["from"] ?? "") \(notice.args["to"] ?? "")")
        case "thread.idle_compaction_suggested":
            return VeilLabels.string("notice.idle_compaction_suggested \(notice.args["used"] ?? "") \(notice.args["window"] ?? "")")
        default:
            return VeilLabels.dynamic("notice.\(notice.code)", fallback: VeilLabels.string("notice.unknown"))
        }
    }
}

public struct TimelineRowView: View {
    let row: TimelineRow
    let turnActive: Bool
    let isLiveTrailing: Bool
    var workspaceRoot: String? = nil
    var threadTitle: (String) -> String? = { _ in nil }
    var assistantMeta: ((VPItem) -> AssistantMessageMeta?)? = nil
    var openFileDiff: ((String) -> Void)? = nil
    var onOpenTurnDiff: ((String) -> Void)? = nil
    var onRollbackTurn: ((String) -> Void)? = nil
    var isActivityExpanded: Bool? = nil
    var onToggleActivityExpanded: (() -> Void)? = nil
    var loadFullText: ((String) -> Void)? = nil
    var onFork: ((VPItem) -> Void)? = nil
    var onQuote: ((VPItem) -> Void)? = nil
    var onEditResend: ((VPItem) -> Void)? = nil
    var retryActions: ((VPItem) -> AssistantRetryActions?)? = nil
    var watchCommandOutput: ((String) -> AsyncStream<CommandOutputChunk>)? = nil
    var planThreadStatus: VPThreadStatus? = nil
    var onNoticeAction: ((VeilNoticeAction) -> Void)? = nil

    public init(_ row: TimelineRow, turnActive: Bool, isLiveTrailing: Bool = false,
                workspaceRoot: String? = nil,
                threadTitle: @escaping (String) -> String? = { _ in nil },
                assistantMeta: ((VPItem) -> AssistantMessageMeta?)? = nil,
                openFileDiff: ((String) -> Void)? = nil,
                onOpenTurnDiff: ((String) -> Void)? = nil,
                onRollbackTurn: ((String) -> Void)? = nil,
                isActivityExpanded: Bool? = nil,
                onToggleActivityExpanded: (() -> Void)? = nil,
                loadFullText: ((String) -> Void)? = nil,
                onFork: ((VPItem) -> Void)? = nil,
                onQuote: ((VPItem) -> Void)? = nil,
                onEditResend: ((VPItem) -> Void)? = nil,
                retryActions: ((VPItem) -> AssistantRetryActions?)? = nil,
                watchCommandOutput: ((String) -> AsyncStream<CommandOutputChunk>)? = nil,
                planThreadStatus: VPThreadStatus? = nil,
                onNoticeAction: ((VeilNoticeAction) -> Void)? = nil) {
        self.row = row
        self.turnActive = turnActive
        self.isLiveTrailing = isLiveTrailing
        self.workspaceRoot = workspaceRoot
        self.threadTitle = threadTitle
        self.assistantMeta = assistantMeta
        self.openFileDiff = openFileDiff
        self.onOpenTurnDiff = onOpenTurnDiff
        self.onRollbackTurn = onRollbackTurn
        self.isActivityExpanded = isActivityExpanded
        self.onToggleActivityExpanded = onToggleActivityExpanded
        self.loadFullText = loadFullText
        self.onFork = onFork
        self.onQuote = onQuote
        self.onEditResend = onEditResend
        self.retryActions = retryActions
        self.watchCommandOutput = watchCommandOutput
        self.planThreadStatus = planThreadStatus
        self.onNoticeAction = onNoticeAction
    }

    public var body: some View {
        switch row {
        case let .user(item):
            UserMessageBubble(
                item,
                threadTitle: threadTitle,
                loadFullText: loadFullText,
                onEditResend: onEditResend.map { edit in { edit(item) } }
            )
        case let .assistant(item):
            AssistantMessageView(item, meta: assistantMeta?(item), loadFullText: loadFullText,
                                 onFork: onFork.map { fork in { fork(item) } },
                                 onQuote: onQuote.map { quote in { quote(item) } },
                                 onOpenTurnDiff: onOpenTurnDiff,
                                 onRollbackTurn: onRollbackTurn,
                                 retryActions: retryActions?(item))
        case let .activity(group):
            ActivityGroupView(group, turnActive: turnActive, isLiveTrailing: isLiveTrailing,
                              workspaceRoot: workspaceRoot, openFileDiff: openFileDiff,
                              isExpanded: isActivityExpanded, onToggleExpanded: onToggleActivityExpanded,
                              loadFullText: loadFullText, watchCommandOutput: watchCommandOutput)
        case let .plan(item): PlanCardView(item, threadStatus: planThreadStatus)
        case let .notice(item): NoticeRowView(item, turnActive: turnActive, onAction: onNoticeAction)
        case let .agentSwitch(item): AgentSwitchRowView(item, loadFullText: loadFullText)
        }
    }
}


extension EnvironmentValues {
    @Entry public var veilChatActivity = false
}

private extension View {
    func activityDetailInsets() -> some View {
        padding(.leading, 4)
            .padding(.trailing, 4)
            .padding(.bottom, 6)
    }
}
