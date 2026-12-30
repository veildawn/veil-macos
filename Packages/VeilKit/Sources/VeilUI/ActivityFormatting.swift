import Foundation
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import AppKit

/// Shortens workspace and home paths for compact timeline rows.
public enum ActivityPathFormatter {
    public static func relative(_ path: String, workspaceRoot: String?) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if let root = normalizedRoot(workspaceRoot) {
            for candidate in rootCandidates(for: root) {
                if trimmed == candidate { return "." }
                if trimmed.hasPrefix(candidate + "/") {
                    return String(trimmed.dropFirst(candidate.count + 1))
                }
            }
        }

        let home = normalizedRoot(NSHomeDirectory())
        if let home, trimmed.hasPrefix(home + "/") {
            return "~/" + String(trimmed.dropFirst(home.count + 1))
        }
        return trimmed
    }

    static func rootCandidates(for root: String) -> [String] {
        // Only these root-level macOS paths are stable symlinks into `/private`.
        // Treating every `/private/...` path as aliased would make unrelated
        // `/...` paths look workspace-relative.
        for name in ["/tmp", "/var", "/etc"] {
            if root == name || root.hasPrefix(name + "/") { return [root, "/private" + root] }
            let privateName = "/private" + name
            if root == privateName || root.hasPrefix(privateName + "/") {
                return [root, String(root.dropFirst("/private".count))]
            }
        }
        return [root]
    }

    static func normalizedRoot(_ path: String?) -> String? {
        guard var root = path?.trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty else {
            return nil
        }
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        return root
    }
}

/// Strips shell wrapper boilerplate (`zsh -lc`, `bash -c`) and redundant
/// workspace path prefixes for single-line command previews.
public enum CommandPresentation {
    private static let shellWrapperRegex = try! NSRegularExpression(
        pattern: #"^(?:/usr/bin/env\s+)?(?:/bin/|/usr/bin/)?(?:zsh|bash|sh|fish)\s+-[a-zA-Z]*c[a-zA-Z]*\s+(.+)$"#,
        options: [.dotMatchesLineSeparators]
    )

    public static func displayText(_ command: String, workspaceRoot: String?) -> String {
        var text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        let ns = text as NSString
        if let match = shellWrapperRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
           match.numberOfRanges > 1 {
            text = unwrapQuotes(ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        if let root = ActivityPathFormatter.normalizedRoot(workspaceRoot) {
            for candidate in ActivityPathFormatter.rootCandidates(for: root) {
                for cdPrefix in ["cd '\(candidate)' && ", "cd \"\(candidate)\" && ", "cd \(candidate) && "] {
                    if text.hasPrefix(cdPrefix) {
                        text = String(text.dropFirst(cdPrefix.count))
                    }
                }
                text = text.replacingOccurrences(of: candidate + "/", with: "")
            }
        }

        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let joined = lines.joined(separator: " ; ")
        // Approval and timeline rows are a review boundary: bidi/zero-width
        // characters must not let the rendered command differ from what runs.
        return HiddenControlVisuals.visualize(collapseSpaces(joined))
    }

    /// Only simple reads, directory listings and searches get a semantic
    /// detail label. Compound commands keep the full line for inspection.
    private static func fileAction(_ words: [String], running: Bool) -> String? {
        guard let program = words.first else { return nil }
        let args = words.dropFirst()
        switch (program as NSString).lastPathComponent {
        case "cat" where args.count == 1:
            guard let file = args.first, !file.hasPrefix("-"), !file.isEmpty else { return nil }
            let target = (file as NSString).lastPathComponent
            return running ? VeilLabels.string("tool.read.file.running \(target)") : VeilLabels.string("tool.read.file \(target)")
        case "ls":
            return running ? VeilLabels.string("activity.command.list.running") : VeilLabels.string("activity.command.list")
        case "rg", "grep", "ag":
            if args.contains("--files") {
                return running ? VeilLabels.string("tool.search.files.running") : VeilLabels.string("tool.search.files")
            }
            let flags = ["-n", "-i", "-l", "-F", "-r", "--line-number", "--ignore-case"]
            if let query = args.drop(while: { flags.contains($0) }).first, !query.hasPrefix("-"), !query.isEmpty {
                return running ? VeilLabels.string("tool.search.code.query.running \(query)") : VeilLabels.string("tool.search.code.query \(query)")
            }
            return running ? VeilLabels.string("tool.search.code.running") : VeilLabels.string("tool.search.code")
        default: return nil
        }
    }

    /// Prefer the provider's intent. Neither this label nor the detail
    /// summary is used for approvals or the copy action.
    static func title(_ item: VPItem, workspaceRoot: String?) -> String {
        if let caption = item.commandCaption { return caption }
        let text = displayText(item.command.command, workspaceRoot: workspaceRoot)
        let words = OperationPreview.commandWords(text)
        let name = words.first.map { ($0 as NSString).lastPathComponent } ?? ""
        let running = item.status == .inProgress
        let args = words.dropFirst()
        switch name {
        case "swift" where args.first == "test":
            return VeilLabels.string("activity.command.swift_test")
        case "swift" where args.first == "build", "make" where args.first == "app" || args.first == "build":
            return VeilLabels.string("activity.command.build")
        case "cat", "tail", "head":
            if args.last?.hasSuffix(".log") == true { return VeilLabels.string("activity.command.logs") }
        default: break
        }
        if let label = fileAction(words, running: running) { return label }
        guard !name.isEmpty, name.count <= 64,
              name.allSatisfy({ $0.isLetter || $0.isNumber || "._+-".contains($0) }) else {
            return running ? VeilLabels.string("activity.running.commands \(1)") : VeilLabels.string("activity.commands \(1)")
        }
        return running ? VeilLabels.string("activity.running.command \(name)") : VeilLabels.string("activity.ran.command \(name)")
    }

    static func detailLabel(_ item: VPItem, workspaceRoot: String?) -> String {
        let command = displayText(item.command.command, workspaceRoot: workspaceRoot)
        if item.status == .declined { return VeilLabels.string("activity.command.declined \(command)") }
        if item.status == .interrupted { return VeilLabels.string("activity.command.stopped \(command)") }
        if item.isEffectivelyFailed { return VeilLabels.string("activity.command.failed \(command)") }
        let running = item.status == .inProgress
        if let label = fileAction(OperationPreview.commandWords(command), running: running) { return label }
        return running ? VeilLabels.string("activity.running.command \(command)") : VeilLabels.string("activity.ran.command \(command)")
    }

    private static func unwrapQuotes(_ text: String) -> String {
        guard text.count >= 2 else { return text }
        if text.first == "'", text.last == "'" {
            return String(text.dropFirst().dropLast())
        }
        if text.first == "\"", text.last == "\"" {
            return String(text.dropFirst().dropLast())
                .replacingOccurrences(of: #"\""#, with: "\"")
                .replacingOccurrences(of: #"\\"#, with: "\\")
        }
        return text
    }

    private static func collapseSpaces(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var previousSpace = false
        for char in text {
            if char == " " || char == "\t" {
                if !previousSpace {
                    result.append(" ")
                    previousSpace = true
                }
            } else {
                result.append(char)
                previousSpace = false
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }
}

/// Device-local control for how much intermediate work the timeline expands.
public enum TimelineToolDensity: String, CaseIterable, Identifiable, Sendable {
    case minimal
    case standard
    case detailed

    public static let storageKey = "device.timeline.toolDensity"

    public var id: String { rawValue }
}

private struct VeilToolDensityKey: EnvironmentKey {
    static let defaultValue: TimelineToolDensity = .standard
}

public struct TimelineVoidAction: Equatable, @unchecked Sendable {
    private let token: AnyHashable
    private let handler: @MainActor () -> Void

    @MainActor
    public init(id: AnyHashable = UUID(), _ handler: @escaping @MainActor () -> Void) {
        self.token = id
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token
    }

    @MainActor
    public func callAsFunction() {
        handler()
    }
}

private struct VeilOpenBrowserKey: EnvironmentKey {
    static let defaultValue: TimelineVoidAction? = nil
}

private struct VeilBrowserVisibleKey: EnvironmentKey {
    static let defaultValue = false
}

public extension EnvironmentValues {
    var veilToolDensity: TimelineToolDensity {
        get { self[VeilToolDensityKey.self] }
        set { self[VeilToolDensityKey.self] = newValue }
    }

    var veilOpenBrowser: TimelineVoidAction? {
        get { self[VeilOpenBrowserKey.self] }
        set { self[VeilOpenBrowserKey.self] = newValue }
    }

    var veilBrowserVisible: Bool {
        get { self[VeilBrowserVisibleKey.self] }
        set { self[VeilBrowserVisibleKey.self] = newValue }
    }
}

/// Compact token totals and cache hit percentages for turn usage badges.
public enum TokenFormat {
    public static func totalTokens(_ usage: VPUsage) -> UInt64 {
        usage.inputTokens + usage.outputTokens
    }

    public static func compact(_ count: UInt64) -> String {
        count.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
    }

    public static func cacheHitPercent(_ usage: VPUsage) -> Int? {
        guard usage.inputTokens > 0, usage.cachedInputTokens > 0 else { return nil }
        return min(100, Int((Double(usage.cachedInputTokens) / Double(usage.inputTokens) * 100).rounded()))
    }
}

public struct AssistantMessageMeta: Equatable, Sendable {
    public var modelLabel: String
    public var timestampMs: Int64
    public var turnID: String
    public var usage: VPUsage?
    public var changeStats: VPChangeStats?

    public init(modelLabel: String = "", timestampMs: Int64 = 0, turnID: String = "",
                usage: VPUsage? = nil, changeStats: VPChangeStats? = nil) {
        self.modelLabel = modelLabel
        self.timestampMs = timestampMs
        self.turnID = turnID
        self.usage = usage
        self.changeStats = changeStats
    }
}

public struct RetryModelChoice: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let selection: VPModelSelection
    public let isCurrent: Bool

    public init(id: String, title: String, selection: VPModelSelection, isCurrent: Bool) {
        self.id = id
        self.title = title
        self.selection = selection
        self.isCurrent = isCurrent
    }
}

public struct RetryProviderGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let driver: String
    public let choices: [RetryModelChoice]

    public init(id: String, title: String, driver: String, choices: [RetryModelChoice]) {
        self.id = id
        self.title = title
        self.driver = driver
        self.choices = choices
    }
}

public struct AssistantRetryActions {
    public let canRetrySame: Bool
    public let usesRollback: Bool
    public let modelGroups: [RetryProviderGroup]
    public let onRetry: (() -> Void)?
    public let onRetryWithModel: ((VPModelSelection) -> Void)?

    public init(
        canRetrySame: Bool,
        usesRollback: Bool,
        modelGroups: [RetryProviderGroup],
        onRetry: (() -> Void)?,
        onRetryWithModel: ((VPModelSelection) -> Void)?
    ) {
        self.canRetrySame = canRetrySame
        self.usesRollback = usesRollback
        self.modelGroups = modelGroups
        self.onRetry = onRetry
        self.onRetryWithModel = onRetryWithModel
    }
}

public struct TurnRetryOptions: Equatable, Sendable {
    public let canRetrySame: Bool
    public let sameRoute: VPModelSelection?
    public let alternatives: [RetryProviderGroup]
    public let usesRollback: Bool

    public func supports(_ route: VPModelSelection?) -> Bool {
        guard let route else { return canRetrySame }
        return alternatives.contains { $0.choices.contains { $0.selection == route } }
    }

    public init?(thread: VPThreadSummary, turn: VPTurn, input: VPItem,
                 providers: [String: VPProviderInstance], canRollback: Bool, canRestoreDraft: Bool) {
        let text = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !thread.id.isEmpty, thread.id == turn.threadID, !thread.settling, !thread.status.isActive,
              thread.pendingRequests == 0, thread.pipelineTemplate.isEmpty, !thread.isQuestion,
              !turn.id.isEmpty, !turn.rolledBack, [.completed, .failed, .interrupted, .limited].contains(turn.status),
              !turn.inputItemID.isEmpty, input.id == turn.inputItemID, input.turnID == turn.id,
              input.threadID == thread.id, input.kind == .userMessage, input.status == .completed,
              input.textTruncated || !input.attachments.isEmpty || (!text.isEmpty && text != "/compact"),
              !turn.selection.instanceID.isEmpty else { return nil }
        let routable = thread.chatKind == .unspecified && thread.roleID.isEmpty && turn.roleID.isEmpty && turn.memberID.isEmpty
        let provider = providers[turn.selection.instanceID]
        let available = provider?.isReady == true && (turn.selection.model.isEmpty || provider?.models.isEmpty == true
            || ModelCatalog.model(of: turn.selection, in: provider) != nil)
        let preflight = turn.status == .failed && canRestoreDraft
            && (turn.retryWithoutRollback || TurnRollbackPolicy.isWorkspacePreflightFailure(turn))
        usesRollback = canRollback && thread.chatKind == .unspecified
        canRetrySame = available && (usesRollback || preflight)
        sameRoute = routable && thread.selection != turn.selection ? turn.selection : nil
        alternatives = routable ? RetryModelCatalog.groups(
            providers: Array(providers.values), currentSelection: turn.selection
        ).compactMap { group in
            let choices = group.choices.filter { !$0.isCurrent }
            guard !choices.isEmpty else { return nil }
            return RetryProviderGroup(id: group.id, title: group.title, driver: group.driver, choices: choices)
        } : []
        guard canRetrySame || !alternatives.isEmpty else { return nil }
    }
}

public enum RetryModelCatalog {
    public static func groups(providers: [VPProviderInstance], currentSelection: VPModelSelection) -> [RetryProviderGroup] {
        let ready = ModelCatalog.ordered(providers).filter(\.isReady)
        let preferred = ready.filter { !$0.isSynthetic }
        let pool = preferred.isEmpty ? ready : preferred
        return pool.compactMap { provider in
            let title = VeilLabels.instance(provider)
            let visible = provider.models.filter { !$0.hidden }
            let choices: [RetryModelChoice]
            if visible.isEmpty {
                guard provider.models.isEmpty else { return nil }
                let selection = ModelCatalog.choose(nil, of: provider, from: currentSelection)
                let isCurrent = currentSelection.instanceID == provider.id
                choices = [RetryModelChoice(
                    id: "\(provider.id):",
                    title: title,
                    selection: selection,
                    isCurrent: isCurrent
                )]
            } else {
                let activeModel = ModelCatalog.model(of: currentSelection, in: provider)
                choices = visible.map { model in
                    let selection = ModelCatalog.choose(model, of: provider, from: currentSelection)
                    let isCurrent = currentSelection.instanceID == provider.id && activeModel?.id == model.id
                    return RetryModelChoice(
                        id: "\(provider.id):\(model.id)",
                        title: VeilLabels.model(model),
                        selection: selection,
                        isCurrent: isCurrent
                    )
                }
            }
            return RetryProviderGroup(
                id: provider.id,
                title: title,
                driver: provider.driver,
                choices: choices
            )
        }
    }
}

extension ActivityGroupView {
    static func approvalHeadline(_ item: VPItem, workspaceRoot: String?) -> String {
        let label = VeilLabels.status(.waitingApproval)
        let detail = item.kind == .command
            ? CommandPresentation.displayText(item.command.command, workspaceRoot: workspaceRoot)
            : item.firstEditPath.map(fileName) ?? ""
        return detail.isEmpty ? label : label + " · " + detail
    }
}

/// Leave room for the controls before the first hover. Keep them mounted
/// afterwards so a menu, a popover or copy feedback can outlive the hover.
/// Custom accessories and accessibility clients always get the real controls.
struct MessageActionBar<Content: View>: View {
    @MainActor enum Placement {
        case user(twoButtons: Bool)
        case inline(quote: Bool)
        case footer

        var width: CGFloat? {
            let side = MessageFooterIconButtonStyle.side
            let two = side * 2 + MessageFooterIconButtonStyle.spacing
            switch self {
            case let .user(twoButtons): return twoButtons ? two : side
            case let .inline(quote): return (quote ? two : side) + AssistantMessageFooter.spacing
            case .footer: return nil
            }
        }
    }

    @Environment(\.accessibilityEnabled) private var accessibility
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.timelineMessageAccessory) private var accessory
    @Binding var hovering: Bool?
    let placement: Placement
    var copied = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        // Tab can focus a button without the pointer ever crossing this row.
        let visible = hovering == true || copied || voiceOver || switchControl || NSApp?.isFullKeyboardAccessEnabled == true
        if visible || hovering != nil || accessory != nil || accessibility {
            content().opacity(visible ? 1 : 0)
        } else {
            Color.clear.frame(width: placement.width, height: MessageFooterIconButtonStyle.side)
        }
    }
}

struct AssistantMessageFooter: View {
    static let spacing: CGFloat = 8
    @Environment(\.timelineMessageAccessory) private var accessory
    let text: String
    let meta: AssistantMessageMeta?
    var onFork: (() -> Void)? = nil
    var onQuote: (() -> Void)? = nil
    var onOpenTurnDiff: ((String) -> Void)? = nil
    var onRollbackTurn: ((String) -> Void)? = nil
    var retryActions: AssistantRetryActions? = nil

    @Binding var copyConfirmation: UUID?
    private var copied: Bool { copyConfirmation != nil }
    @State private var hovered = false
    @State private var showUsagePopover = false

    private var metaText: String {
        var parts: [String] = []
        if let model = meta?.modelLabel.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            parts.append(model)
        }
        if let ts = meta?.timestampMs, ts > 0 {
            let formatted = Date(timeIntervalSince1970: Double(ts) / 1000)
                .formatted(date: .omitted, time: .shortened)
            parts.append(formatted)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: Self.spacing) {
            HStack(spacing: MessageFooterIconButtonStyle.spacing) {
                Button(action: copy) {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(MessageFooterIconButtonStyle(tint: copied ? VeilTheme.added : nil))
                .help(Text(copied ? "message.copied" : "message.copy", bundle: .module))
                .accessibilityLabel(Text(copied ? "message.copied" : "message.copy", bundle: .module))

                if let onQuote {
                    Button(action: onQuote) {
                        Image(systemName: "quote.bubble")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(MessageFooterIconButtonStyle())
                    .help(Text("message.quote", bundle: .module))
                    .accessibilityLabel(Text("message.quote", bundle: .module))
                }

                accessory
                if let onFork {
                    Button(action: onFork) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(MessageFooterIconButtonStyle())
                    .help(Text("message.fork", bundle: .module))
                    .accessibilityLabel(Text("message.fork", bundle: .module))
                }

                if let onRollbackTurn, let turnID = meta?.turnID, !turnID.isEmpty {
                    Button { onRollbackTurn(turnID) } label: {
                        RollbackTurnIcon()
                    }
                    .buttonStyle(MessageFooterIconButtonStyle())
                    .help(Text("message.rollback_turn", bundle: .module))
                    .accessibilityLabel(Text("message.rollback_turn", bundle: .module))
                }

                if let retry = retryActions,
                   (retry.canRetrySame && retry.onRetry != nil) || (retry.onRetryWithModel != nil && !retry.modelGroups.isEmpty) {
                    let retryHelpKey: LocalizedStringKey = retry.canRetrySame ? "message.retry.help" : "message.retry.ask_other_model"
                    Menu {
                        if retry.canRetrySame, let onRetry = retry.onRetry {
                            Button(action: onRetry) {
                                Label {
                                    Text("message.retry.same", bundle: .module)
                                } icon: {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                        }
                        if let onRetryWithModel = retry.onRetryWithModel, !retry.modelGroups.isEmpty {
                            if retry.canRetrySame, retry.onRetry != nil {
                                Divider()
                            }
                            Menu {
                                if retry.modelGroups.count == 1, let onlyGroup = retry.modelGroups.first {
                                    retryModelButtons(onlyGroup.choices, action: onRetryWithModel)
                                } else {
                                    ForEach(retry.modelGroups) { group in
                                        Menu {
                                            retryModelButtons(group.choices, action: onRetryWithModel)
                                        } label: {
                                            Text(verbatim: group.title)
                                        }
                                    }
                                }
                            } label: {
                                Text(retry.usesRollback ? "message.retry.with_model" : "message.retry.ask_other_model", bundle: .module)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .menuStyle(.button)
                    .buttonStyle(MessageFooterIconButtonStyle())
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(Text(retryHelpKey, bundle: .module))
                    .accessibilityLabel(Text(retryHelpKey, bundle: .module))
                }
            }

            let label = metaText
            if !label.isEmpty {
                Text(verbatim: label)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .lineLimit(1)
                    .help(Text(verbatim: label))
            }

            let total = meta?.usage.map(TokenFormat.totalTokens) ?? 0
            if let usage = meta?.usage, total > 0 {
                Button { showUsagePopover.toggle() } label: {
                    let gauge = Image(systemName: "gauge.with.dots.needle.33percent").font(.system(size: 10))
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 3) {
                            gauge
                            Text(verbatim: TokenFormat.compact(total))
                                .font(.system(size: 11))
                                .monospacedDigit()
                        }
                        gauge
                    }
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text("message.usage.help", bundle: .module))
                .accessibilityLabel(Text("message.usage.help", bundle: .module))
                .accessibilityValue(Text(verbatim: total.formatted()))
                .popover(isPresented: $showUsagePopover, arrowEdge: .bottom) {
                    TurnUsagePopover(usage: usage)
                }
            }

            if let stats = meta?.changeStats, stats.files > 0,
               let onOpenTurnDiff, let turnID = meta?.turnID, !turnID.isEmpty {
                Button { onOpenTurnDiff(turnID) } label: {
                    let icon = Image(systemName: "plus.forwardslash.minus").font(.system(size: 10))
                    let files = Text("message.turn_changes \(Int(stats.files))", bundle: .module).font(.system(size: 11))
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            icon
                            files
                            ChangeCounts(additions: Int(stats.additions), deletions: Int(stats.deletions))
                        }
                        HStack(spacing: 5) { icon; files }
                        icon
                    }
                    .foregroundStyle(VeilTheme.secondaryText)
                    .timelineRowHover()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text("turn.fold.view_diff", bundle: .module))
                .accessibilityLabel(Text("turn.fold.view_diff", bundle: .module))
                .accessibilityValue(Text("message.turn_changes \(Int(stats.files))", bundle: .module))
            }

            Spacer(minLength: 0)
        }
        .opacity(hovered || copied || showUsagePopover ? 1 : 0.65)
        .onHover { hovered = $0 }
    }

    private func copy() {
        VeilClipboard.copy(text, confirming: $copyConfirmation)
    }

    @ViewBuilder
    private func retryModelButtons(_ choices: [RetryModelChoice], action: @escaping (VPModelSelection) -> Void) -> some View {
        ForEach(choices) { choice in
            Button { action(choice.selection) } label: {
                if choice.isCurrent {
                    Label {
                        Text(verbatim: choice.title)
                    } icon: {
                        Image(systemName: "checkmark")
                    }
                } else {
                    Text(verbatim: choice.title)
                }
            }
        }
    }
}

private struct TurnUsagePopover: View {
    let usage: VPUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("message.usage.title", bundle: .module)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            VStack(alignment: .leading, spacing: 4) {
                row("message.usage.input", value: usage.inputTokens.formatted())
                if usage.cachedInputTokens > 0 {
                    row("message.usage.cached", value: cachedText)
                }
                row("message.usage.output", value: usage.outputTokens.formatted())
                if usage.reasoningTokens > 0 {
                    row("message.usage.reasoning", value: usage.reasoningTokens.formatted())
                }
            }

            Rectangle().fill(VeilTheme.separator.opacity(0.6)).frame(height: 1)

            HStack {
                Text("message.usage.total", bundle: .module)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 16)
                Text(verbatim: TokenFormat.totalTokens(usage).formatted())
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(VeilTheme.primaryText)
            }
        }
        .padding(12)
        .frame(minWidth: 210)
    }

    private var cachedText: String {
        let count = usage.cachedInputTokens.formatted()
        if let pct = TokenFormat.cacheHitPercent(usage) {
            return VeilLabels.string("message.usage.cached_with_pct \(count) \(pct)")
        }
        return count
    }

    private func row(_ key: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(key, bundle: .module)
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Spacer(minLength: 16)
            Text(verbatim: value)
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(VeilTheme.primaryText)
        }
    }
}

public enum VeilClipboard {
    public static func copy(_ text: String) {
        _ = write(text, to: .general)
    }

    private static func write(_ text: String, to board: NSPasteboard) -> Bool {
        board.clearContents()
        return board.setString(text, forType: .string)
    }

    // A second copy starts a fresh interval. Retain only the confirmation
    // binding while waiting, even when the message contains a long transcript.
    @MainActor static func copy(_ text: String, confirming confirmation: Binding<UUID?>, to board: NSPasteboard = .general) {
        guard write(text, to: board) else { confirmation.wrappedValue = nil; return }
        let id = UUID()
        confirmation.wrappedValue = id
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if confirmation.wrappedValue == id { confirmation.wrappedValue = nil }
        }
    }
}

struct TimelineRowHoverModifier: ViewModifier {
    let enabled: Bool
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(enabled && hovered ? VeilTheme.rowHover.opacity(0.65) : .clear)
            )
            .onHover { hovered = $0 }
    }
}

extension View {
    func timelineRowHover(enabled: Bool = true) -> some View {
        modifier(TimelineRowHoverModifier(enabled: enabled))
    }
}

/// Unified icon button chrome for message footer and user bubble actions.
public struct MessageFooterIconButtonStyle: ButtonStyle {
    static let side: CGFloat = 22
    static let spacing: CGFloat = 2

    public init(tint: Color? = nil) { self.tint = tint }
    var tint: Color? = nil

    public func makeBody(configuration: Configuration) -> some View {
        MessageFooterIconButtonLabel(configuration: configuration, tint: tint)
    }
}

private struct MessageFooterIconButtonLabel: View {
    let configuration: ButtonStyleConfiguration
    let tint: Color?
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        configuration.label
            .frame(width: MessageFooterIconButtonStyle.side, height: MessageFooterIconButtonStyle.side)
            .foregroundStyle(tint ?? (hovering || configuration.isPressed ? VeilTheme.primaryText : VeilTheme.tertiaryText))
            .background(
                configuration.isPressed
                    ? VeilTheme.rowSelected
                    : (hovering && isEnabled ? VeilTheme.rowHover : Color.clear),
                in: shape
            )
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
    }
}

/// Crisp U-turn rollback glyph optically balanced with adjacent 11.5pt medium footer icons.
struct RollbackTurnIcon: View {
    var body: some View {
        RollbackTurnShape()
            .stroke(style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)
    }
}

private struct RollbackTurnShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 12
        let sy = rect.height / 12
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: pt(4.75, 2.0))
        path.addLine(to: pt(2.25, 4.5))
        path.addLine(to: pt(4.75, 7.0))

        path.move(to: pt(2.25, 4.5))
        path.addLine(to: pt(7.0, 4.5))
        path.addArc(
            center: pt(7.0, 7.25),
            radius: 2.75 * min(sx, sy),
            startAngle: .degrees(-90),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: pt(3.75, 10.0))
        return path
    }
}

extension ActivityGroupView {
    /// While the footer reports progress, identify what the row opens.
    /// Completed summaries can otherwise claim a search or read has finished.
    static func activeGroupTitle(_ group: ActivityGroup, workspaceRoot: String?) -> String? {
        guard let current = group.current else { return nil }
        if current.kind == .fileChange, let path = current.firstEditPath {
            return fileName(path)
        }
        guard !group.hasFailure, group.declinedCount == 0 else { return nil }
        if group.stepCount == 1 {
            switch current.kind {
            case .command: return CommandPresentation.title(current, workspaceRoot: workspaceRoot)
            case .webSearch: return current.webSearchDetail ?? VeilLabels.string("item.webTool")
            case .toolCall:
                return ToolCallPresentation.target(for: current.toolCall, workspaceRoot: workspaceRoot)
                    ?? running(current, workspaceRoot: workspaceRoot)
            default: return nil
            }
        }
        // Only the trailing item can be a live thought in a native turn.
        let thoughts = current.kind == .reasoning ? 1 : 0
        guard group.runningCount > group.runningCommandCount + thoughts else { return nil }
        return VeilLabels.string("activity.step_total \(group.stepCount)")
    }

    static func liveHeadline(for group: ActivityGroup, trailing: Bool = false, workspaceRoot: String? = nil) -> String {
        if group.runningCommandCount > 0 {
            let running = VeilLabels.string("activity.running.commands \(group.runningCommandCount)")
            if group.commandCount == 1 && group.summaryIcon == "terminal" { return running }
            return summary(group) + " · " + running
        }
        return group.liveItem(trailing: trailing).map { activityLabel($0, workspaceRoot: workspaceRoot) }
            ?? VeilLabels.string("activity.running.processing")
    }

    static func activityLabel(_ item: VPItem, workspaceRoot: String?) -> String {
        if item.status == .inProgress { return running(item, workspaceRoot: workspaceRoot) }
        if item.kind == .command { return CommandPresentation.title(item, workspaceRoot: workspaceRoot) }
        if item.kind == .toolCall {
            return ToolCallPresentation.label(for: item.toolCall, status: item.status, workspaceRoot: workspaceRoot)
        }
        return summary(ActivityGroup(items: [item]))
    }

    static func running(_ item: VPItem, workspaceRoot: String? = nil) -> String {
        switch item.kind {
        case .command:
            return CommandPresentation.title(item, workspaceRoot: workspaceRoot)
        case .fileChange:
            guard let path = item.firstEditPath else { return VeilLabels.string("activity.running.edit") }
            return VeilLabels.string("activity.running.edit \(fileName(path))")
        case .toolCall:
            return ToolCallPresentation.label(for: item.toolCall, status: .inProgress, workspaceRoot: workspaceRoot)
        case .webSearch:
            return item.webSearchDetail.map { VeilLabels.string("activity.running.search \($0)") } ?? VeilLabels.string("activity.running.web")
        case .reasoning:
            return VeilLabels.string("activity.running.reasoning")
        default:
            return VeilLabels.string("activity.running.processing")
        }
    }

    static func summary(_ group: ActivityGroup) -> String {
        if let image = group.singleGeneratedImage {
            return ToolCallPresentation.label(for: image, status: .completed)
        }
        var parts: [String] = []
        if group.historyFailureCount > 0 { parts.append(VeilLabels.string("activity.failures \(group.historyFailureCount)")) }
        if group.commandCount > 0 {
            parts.append(group.runningCommandCount > 0 || group.declinedCount > 0
                ? VeilLabels.string("activity.command_total \(group.commandCount)")
                : VeilLabels.string("activity.commands \(group.commandCount)"))
        }
        let edited = group.editedPaths.count
        if edited > 0 { parts.append(VeilLabels.string("activity.files \(edited)")) }
        if group.incompleteEditCount > 0 {
            parts.append(VeilLabels.string("activity.edits_incomplete \(group.incompleteEditCount)"))
        }
        if group.readCount > 0 { parts.append(VeilLabels.string("activity.reads \(group.readCount)")) }
        if group.viewedImageCount > 0 { parts.append(VeilLabels.string("activity.images_viewed \(group.viewedImageCount)")) }
        if group.fileSearchCount > 0 { parts.append(VeilLabels.string("activity.file_searches")) }
        if group.codeSearchCount > 0 { parts.append(VeilLabels.string("activity.code_searches \(group.codeSearchCount)")) }
        if group.browserActionCount > 0 {
            let base = VeilLabels.string("activity.browser \(group.browserActionCount)")
            let hosts = group.browserHosts
            if hosts.isEmpty {
                parts.append(base)
            } else {
                let hostSummary = hosts.count == 1
                    ? hosts[0]
                    : (hosts.count == 2 ? "\(hosts[0]), \(hosts[1])" : VeilLabels.string("activity.browser.hosts_more \(hosts[0]) \(hosts.count - 1)"))
                parts.append(VeilLabels.string("activity.browser.hosts \(base) \(hostSummary)"))
            }
        }
        if group.otherToolCount > 0 { parts.append(VeilLabels.string("activity.tools \(group.otherToolCount)")) }
        let webTotal = group.webActionCount + group.webFetchCount
        if webTotal > 0 {
            parts.append(group.searchCount == webTotal
                         ? VeilLabels.string("activity.searches \(webTotal)")
                         : VeilLabels.string("activity.web \(webTotal)"))
        }
        if group.declinedCount > 0 { parts.append(VeilLabels.string("activity.declined \(group.declinedCount)")) }
        guard !parts.isEmpty else {
            if group.items.first?.turnID.isEmpty == true { return VeilLabels.string("activity.progress") }
            return VeilLabels.string("activity.reasoning")
        }
        let sentence = VeilLabels.list(parts)
        let summary = sentence.prefix(1).uppercased() + sentence.dropFirst()
        return group.failedCommandCount == 0 ? summary : summary + " · " + VeilLabels.string("activity.failures \(group.failedCommandCount)")
    }

    static func fileName(_ path: String) -> String { HiddenControlVisuals.visualize((path as NSString).lastPathComponent) }
}
