import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct TimelinePosition: ViewModifier {
    let memory: WindowModel.ThreadViewMemory?
    let follow: AutoScrollBox

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            let y = memory?.atBottom == false ? memory?.scrollFraction ?? 0 : 1
            content.defaultScrollAnchor(UnitPoint(x: 0.5, y: y), for: .initialOffset)
                .defaultScrollAnchor(follow.followsSizeChanges ? .bottom : nil, for: .sizeChanges)
        } else {
            content
        }
    }
}

/// Pointer and keyboard navigation share the same user-message order.
struct TurnScrubber: View {
    let timeline: TimelinePresentation
    let positions: TimelineRowPositions
    let jump: (String) -> Void
    @State private var hoveredID: String?
    @FocusState private var focused: Bool

    private var messages: [VPItem] { timeline.userMessages }

    var body: some View {
        GeometryReader { geometry in
            let scale = TimelineScale(count: messages.count, availableHeight: geometry.size.height)
            let visible = positions.visibleMessageIDs.compactMap { timeline.userMessageIndex(for: $0) }
            let current = visible.min()
            // Paging changes indices while the pointer or keyboard can remain still.
            let active = hoveredID.flatMap { timeline.userMessageIndex(for: $0) }
            let selected = active.map { scale.mark(for: $0) }
            let top = (geometry.size.height - scale.height) / 2
            let highlighted = Set(visible.map { scale.mark(for: $0) })
            let hover = Binding<Int?>(get: { active }, set: { select($0) })
            TurnScrubberTrack(scale: scale, width: geometry.size.width, highlighted: highlighted, hovered: hover) { index in
                if messages.indices.contains(index) { jump(messages[index].id) }
            }
            .focusable()
            .focused($focused)
            .onChange(of: focused) { select(focused ? (current ?? 0) : nil) }
            .onKeyPress(.upArrow) {
                select(max(0, (active ?? current ?? 0) - 1))
                return .handled
            }
            .onKeyPress(.downArrow) {
                select(min(messages.count - 1, (active ?? current ?? 0) + 1))
                return .handled
            }
            .onKeyPress(.return) {
                guard let active else { return .ignored }
                jump(messages[active].id)
                return .handled
            }
            .onKeyPress(.escape) {
                hoveredID = nil
                focused = false
                return .handled
            }
            .accessibilityRepresentation {
                ForEach(messages, id: \.id) { message in
                    Button { jump(message.id) } label: { Text(verbatim: String(message.text.prefix(120))) }
                }
            }
            .offset(y: top - 8)

            if let active, let selected {
                let item = messages[active]
                TurnPreview(
                    prompt: String((item.text.isEmpty ? item.attachments.first?.fileName ?? "" : item.text).prefix(480)),
                    answer: timeline.answerPreview(after: item.id).map { String($0.prefix(480)) }
                )
                .equatable()
                .frame(width: 282, alignment: .leading)
                .padding(12)
                .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(VeilTheme.separator))
                .shadow(color: .black.opacity(0.15), radius: 10, y: 5)
                .fixedSize()
                .position(x: 186, y: min(max(60, top + scale.y(for: selected)), max(60, geometry.size.height - 60)))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 18)
    }

    private func select(_ index: Int?) {
        hoveredID = index.flatMap { messages.indices.contains($0) ? messages[$0].id : nil }
    }
}

/// Parsing is limited to the displayed prefix, even as the full answer streams.
private struct TurnPreview: View, Equatable {
    let prompt: String
    let answer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: preview(prompt)).font(.system(size: 13, weight: .semibold)).lineLimit(2)
            if let answer {
                Text(verbatim: preview(answer)).font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText).lineLimit(3)
            }
        }
    }

    private func preview(_ text: String) -> String {
        let source = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return (try? AttributedString(markdown: source)).map { String($0.characters) } ?? source
    }
}

private struct TurnScrubberTrack: View {
    let scale: TimelineScale
    let width: CGFloat
    let highlighted: Set<Int>
    @Binding var hovered: Int?
    let jump: (Int) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointerY: CGFloat?

    // Keep sub-tick pointer movement local so it doesn't rebuild the message preview.
    private var centerY: CGFloat? {
        guard let hovered, (0..<scale.count).contains(hovered) else { return nil }
        if let pointerY, scale.index(at: pointerY) == hovered { return pointerY }
        return scale.y(for: scale.mark(for: hovered))
    }

    var body: some View {
        let center = centerY
        let radius = max(22, scale.y(for: 1) * 3.5)
        let bounds = CGRect(x: 0, y: 0, width: width, height: scale.height + 16)
        ZStack(alignment: .topLeading) {
            ForEach(0..<scale.marks, id: \.self) { mark in
                let y = scale.y(for: mark)
                let lit = highlighted.contains(mark)
                let base: CGFloat = lit ? 12 : 8
                let t = center.map { max(0, 1 - abs(y - $0) / radius) } ?? 0
                let weight = t * t * (3 - 2 * t)
                let squared = weight * weight
                Capsule()
                    .fill(lit ? VeilTheme.tickActive : VeilTheme.tick)
                    .overlay(Capsule().fill(VeilTheme.primaryText).opacity(Double(squared * squared)))
                    .frame(width: base + (width - 2 - base) * weight, height: 2)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: weight)
                    .offset(x: 2, y: 7 + y)
            }
        }
        .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case let .active(point): track(point)
            case .ended: clearHover()
            }
        }
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { track($0.location) }
            .onEnded { event in
                guard bounds.contains(event.location) else { clearHover(); return }
                jump(scale.index(at: event.location.y - 8))
            })
    }

    private func clearHover() {
        pointerY = nil
        hovered = nil
    }

    private func track(_ point: CGPoint) {
        let y = min(scale.height, max(0, point.y - 8))
        pointerY = y
        let index = scale.index(at: y)
        if hovered != index { hovered = index }
    }
}

private struct UsageLimitNotice: View {
    let resetAtMs: Int64
    let isConnected: Bool
    @Binding var resumeOnReset: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(VeilTheme.warning)
                .frame(width: 16)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    title
                    resetTime
                    Spacer(minLength: 0)
                    resumeToggle
                }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        title
                        resetTime
                    }
                    Spacer(minLength: 0)
                    resumeToggle
                }
                VStack(alignment: .leading, spacing: 4) {
                    title
                    resetTime
                    resumeToggle
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 4)
        .padding(.trailing, 16)
        .padding(.vertical, 2)
    }

    private var title: some View {
        Text("thread.limit_reached")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(VeilTheme.primaryText)
            .textSelection(.enabled)
    }

    @ViewBuilder private var resetTime: some View {
        if resetAtMs > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(resetAtMs) / 1000)
            let formatted = Calendar.current.isDateInToday(date)
                ? date.formatted(date: .omitted, time: .shortened)
                : date.formatted(.dateTime.month().day().hour().minute())
            Text("thread.limit_reset_at \(formatted)")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.composerSecondaryText)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder private var resumeToggle: some View {
        if isConnected {
            Toggle("thread.resume_on_reset", isOn: $resumeOnReset)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.composerSecondaryText)
                .fixedSize()
        }
    }
}

struct StatusBanner: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @State private var resuming = false
    @State private var togglingResetResume = false
    let thread: VPThreadSummary
    let openAgents: () -> Void
    var onRetry: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        if thread.status == .limited {
            UsageLimitNotice(resetAtMs: thread.limitResetAtMs, isConnected: host.isConnected,
                             resumeOnReset: Binding(get: { thread.resumeOnReset }, set: { setResumeOnReset($0) }))
                .disabled(togglingResetResume)
        } else {
            errorBanner
        }
    }

    private func setResumeOnReset(_ enabled: Bool) {
        togglingResetResume = true
        let id = thread.id
        Task {
            defer { togglingResetResume = false }
            await host.perform { try await $0.resumeOnReset(thread: id, enabled: enabled) }
        }
    }

    private var errorBanner: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(thread.status == .failed ? VeilTheme.danger : VeilTheme.warning)
            Text(verbatim: ErrorText.describe(thread.statusError))
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            if !thread.restartTurnID.isEmpty, host.isConnected {
                Button("thread.resume_interrupted") {
                    resuming = true
                    let id = thread.id, turn = thread.restartTurnID
                    Task {
                        defer { resuming = false }
                        await host.perform { try await $0.resume(thread: id, turn: turn) }
                    }
                }.buttonStyle(SecondaryCapsuleStyle()).disabled(resuming)
            }
            if thread.statusError.recovery.contains(where: { if case .runSetup = $0.kind { true } else { false } }) {
                if let target = TeamPlan.setupTarget(thread.statusError), let provider = host.shell.providers[target],
                   let step = SetupNextStep.of(provider, running: false) {
                    switch step {
                    case .configureProviders:
                        Button(step.title) { window.providerSetup = .modelProviders(provider) }
                            .buttonStyle(SecondaryCapsuleStyle())
                    case .logIn where !provider.capabilities.accountLoginTargets.isEmpty:
                        Menu(step.title) { AccountLoginButtons(provider: provider) }.fixedSize()
                    case .logIn, .setUp, .copyCommand, .update:
                        Button(step.title) {
                            Task {
                                guard let plan = await host.setupPlan(instance: provider.id) else { return }
                                window.providerSetup = .login(provider, "", plan)
                            }
                        }.buttonStyle(SecondaryCapsuleStyle())
                    default:
                        Button("banner.open_agents", action: openAgents).buttonStyle(SecondaryCapsuleStyle())
                    }
                } else {
                    Button("banner.open_agents", action: openAgents).buttonStyle(SecondaryCapsuleStyle())
                }
            }
            if thread.statusError.code == VPErrorCode.workspaceFolderDenied || thread.statusError.code == VPErrorCode.workspaceFolderTimeout {
                Button("workspace.permissions.open_settings") { WorkspacePrivacy.openSettings() }
                    .buttonStyle(SecondaryCapsuleStyle())
            }
            if let onRetry {
                Button("conversation.retry", action: onRetry)
                    .buttonStyle(SecondaryCapsuleStyle())
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .help(Text("action.close"))
                .accessibilityLabel(Text("action.close"))
            }
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

extension VPThreadStatus {
    var needsAttention: Bool {
        switch self {
        case .waitingApproval, .waitingAnswer, .waitingGate, .failed, .limited, .cannotRun, .interrupted, .waitingHandback: true
        default: false
        }
    }
}

/// Reading the observable value here confines streamed text to this row.
struct ConversationRow: View, Equatable {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.isSecondarySplitPane) private var isSecondarySplitPane
    let store: ThreadStore
    let row: TimelinePresentation.Row
    let turnActive: Bool
    let isLiveTrailing: Bool
    let workspaceRoot: String?
    let canFork: Bool
    let isTerminalAssistant: Bool
    let isActivityExpanded: Bool
    let isGit: Bool
    let canRollback: Bool
    let canEdit: Bool
    let retryOptions: TurnRetryOptions?
    let canQuote: Bool
    /// Who said it, in a team chat (MA-50).
    var chat: ChatPresentation? = nil
    let scheduleRevision: Int
    var planThreadStatus: VPThreadStatus? = nil
    let onToggleActivityExpanded: () -> Void
    let onInspectActivity: () -> Void
    let openFileDiff: ((String) -> Void)?
    let openTurnDiff: ((String) -> Void)?
    let onRollbackTurn: ((String) -> Void)?
    let editResend: (VPItem) -> Void
    private var onEditResend: ((VPItem) -> Void)? { canEdit ? editResend : nil }
    let onRetryTurn: ((String, VPModelSelection?) -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.store === rhs.store,
              lhs.row === rhs.row,
              lhs.turnActive == rhs.turnActive,
              lhs.isLiveTrailing == rhs.isLiveTrailing,
              lhs.workspaceRoot == rhs.workspaceRoot,
              lhs.isTerminalAssistant == rhs.isTerminalAssistant,
              lhs.isActivityExpanded == rhs.isActivityExpanded,
              lhs.isGit == rhs.isGit,
              lhs.canFork == rhs.canFork,
              lhs.canRollback == rhs.canRollback,
              lhs.canEdit == rhs.canEdit,
              lhs.canQuote == rhs.canQuote,
              lhs.scheduleRevision == rhs.scheduleRevision,
              lhs.chat == rhs.chat,
              lhs.planThreadStatus == rhs.planThreadStatus else {
            return false
        }
        if lhs.isTerminalAssistant {
            return lhs.retryOptions == rhs.retryOptions
        }
        return true
    }

    private var quoteItems: ((VPItem) -> Void)? {
        guard canQuote else { return nil }
        return quote
    }

    private func quote(_ item: VPItem) {
        Task {
            let text = await store.ensureFullText(itemID: item.id) ?? item.text
            let draft = host.draft(for: store.threadID)
            var body = draft.text
            if body.isEmpty, chat?.group == true, let author = chat?.author, !author.removed, !author.name.isEmpty {
                body = "@\(author.name) "
            }
            draft.text = TeamPlan.quote(text, draft: body)
            if !isSecondarySplitPane { window.focusComposer() }
        }
    }

    private func toggleActivity() {
        if !isActivityExpanded { onInspectActivity() }
        onToggleActivityExpanded()
    }

    var body: some View {
        let value = row.value
        VStack(alignment: .leading, spacing: 10) {
            if let chat, let item = value.messageItem {
                ChatMessageRow(store: store, chat: chat, item: item, reply: { quote(item) }, edit: onEditResend) {
                    timelineRow(value)
                }
            } else if case let .activity(group) = value,
                      !group.turnID.isEmpty, group.items.allSatisfy({ item in
                          item.isAppliedFileChange && item.fileChanges.contains {
                              !$0.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          }
                      }) {
                // WorkResultCards already renders each applied file, its stats
                // and both actions. Avoid a second disclosure above it.
                EmptyView()
            } else {
                timelineRow(value)
            }

            if case let .activity(group) = value, !group.turnID.isEmpty || isActivityExpanded {
                WorkResultCards(items: group.resultCardItems, inlineDiff: true, turnActive: turnActive, workspaceRoot: workspaceRoot,
                                openFileDiff: openFileDiff, onExpandDiff: onInspectActivity, openLog: toggleActivity)
            }

            if case let .activity(group) = value, group.otherToolCount > 0 {
                ScheduledTaskResults(items: group.resultCardItems, revision: scheduleRevision).equatable()
            }
        }
    }

    private func timelineRow(_ value: TimelineRow) -> some View {
        TimelineRowView(
            value,
            turnActive: turnActive,
            isLiveTrailing: isLiveTrailing && turnActive,
            workspaceRoot: workspaceRoot,
            threadTitle: { host.shell[thread: $0]?.title },
            assistantMeta: isTerminalAssistant ? { meta(for: $0) } : nil,
            openFileDiff: openFileDiff,
            onOpenTurnDiff: isTerminalAssistant ? openTurnDiff : nil,
            onRollbackTurn: (isTerminalAssistant && canRollback) ? onRollbackTurn : nil,
            isActivityExpanded: isActivityExpanded,
            onToggleActivityExpanded: toggleActivity,
            loadFullText: { id in Task { await store.loadFullText(itemID: id) } },
            onFork: (isTerminalAssistant && canFork) ? { fork(from: $0) } : nil,
            onQuote: quoteItems,
            onEditResend: onEditResend,
            retryActions: (isTerminalAssistant && retryOptions != nil) ? { retryActions(for: $0) } : nil,
            watchCommandOutput: store.watchCommandOutput,
            planThreadStatus: planThreadStatus,
            onNoticeAction: handleNoticeAction
        )
    }

    private func retryActions(for item: VPItem) -> AssistantRetryActions? {
        guard let options = retryOptions, let onRetryTurn else { return nil }
        return AssistantRetryActions(
            canRetrySame: options.canRetrySame,
            usesRollback: options.usesRollback,
            modelGroups: options.alternatives,
            onRetry: options.canRetrySame ? { onRetryTurn(item.turnID, nil) } : nil,
            onRetryWithModel: options.alternatives.isEmpty ? nil : { onRetryTurn(item.turnID, $0) }
        )
    }

    private func meta(for item: VPItem) -> AssistantMessageMeta? {
        let turn = store.turns[item.turnID]
        let modelLabel: String
        if let turn {
            let provider = host.shell.providers[turn.selection.instanceID]
            modelLabel = VeilLabels.selectionModel(turn.selection, in: provider, fallbackDriver: turn.driver)
        } else {
            modelLabel = ""
        }
        let timestampMs = item.updatedAtMs > 0
            ? item.updatedAtMs
            : ((turn?.completedAtMs ?? 0) > 0 ? (turn?.completedAtMs ?? 0) : item.createdAtMs)
        let usage = turn?.hasUsage == true ? turn?.usage : nil
        let changeStats = (turn?.hasChangeStats == true && (turn?.changeStats.files ?? 0) > 0) ? turn?.changeStats : nil
        guard !modelLabel.isEmpty || timestampMs > 0 || usage != nil || changeStats != nil || !item.turnID.isEmpty else {
            return nil
        }
        return AssistantMessageMeta(
            modelLabel: modelLabel,
            timestampMs: timestampMs,
            turnID: item.turnID,
            usage: usage,
            changeStats: changeStats
        )
    }

    private func fork(from item: VPItem) {
        Task {
            if let newID = await host.forkThread(sourceThreadID: store.threadID, upToOrdinal: item.ordinal),
               !newID.isEmpty {
                window.go(.thread(newID))
            }
        }
    }

    private func handleNoticeAction(_ action: VeilNoticeAction) {
        guard host.connection == .connected else { return }
        switch action {
        case .compactNow:
            let request = VPTurnSendRequest.with {
                $0.threadID = store.threadID
                $0.delivery = .queue
                $0.message = .with {
                    $0.text = "/compact"
                    $0.clientMessageID = UUID().uuidString
                }
            }
            Task {
                let _: VPTurnSendResponse? = await host.call(.turnSend, request)
            }
        }
    }
}

struct TimelineFindOverlay: View {
    let find: TimelineFindController
    let store: ThreadStore
    let viewport: ConversationViewport
    let proxy: ScrollViewProxy
    let expandedTurns: Set<String>
    let focusRequest: Int
    let workspaceRoot: String?
    let revealRow: (String) -> Void
    let onClose: () -> Void
    private struct Search: Equatable {
        let id = UUID()
        var debounce = false
        var step: Int?
    }

    @State private var pending: Search?
    @State private var failed = false

    private var hasEarlier: Bool { store.hasMoreBefore || !store.searchablePreviews.isEmpty }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            bar.id(focusRequest)
            if failed {
                Button("conversation.search_earlier") { pending = Search() }
            }
        }
        .font(.system(size: 12))
        .onAppear {
            // A page may have been hidden during the input delay.
            if !find.query.isEmpty, find.highlightedQuery.isEmpty {
                find.setQuery(find.query, presentation: store.timeline, workspaceRoot: workspaceRoot)
            }
        }
        .onDisappear { pending = nil }
        .task(id: pending) { [request = pending] in
            guard let request, request == pending else { return }
            defer { if pending == request { pending = nil } }
            failed = false
            let query = find.query
            let generation = store.snapshotGeneration
            let epoch = viewport.navigationEpoch
            let step = request.step
            // A deliberate scroll, another jump or a hidden page takes priority
            // over automatic navigation, including while the first scan runs.
            @MainActor func shouldNavigate() -> Bool {
                !Task.isCancelled && pending == request && find.isOpen && find.query == query
                    && viewport.historyVisible && viewport.navigationEpoch == epoch
                    && store.snapshotGeneration == generation
            }
            if step == nil {
                if request.debounce {
                    do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                }
                guard !Task.isCancelled, pending == request, find.isOpen, find.query == query else { return }
                find.setQuery(query, presentation: store.timeline, workspaceRoot: workspaceRoot)
                guard shouldNavigate() else { return }
                if let match = await find.selectNewMatch(excluding: [], query: query, shouldSelect: shouldNavigate) {
                    revealRow(match)
                    return
                }
            }
            guard shouldNavigate() else { return }
            let known = Set(find.matches)
            let position = viewport.atBottom ? nil : viewport.readingAnchor
            var paged = false
            while shouldNavigate(), hasEarlier {
                if let preview = store.searchablePreviews.first {
                    guard await store.ensureFullText(itemID: preview) != nil else {
                        if shouldNavigate() { failed = true }
                        return
                    }
                } else {
                    guard await store.loadEarlier(limit: 300, shouldApply: shouldNavigate) else {
                        if shouldNavigate() { failed = hasEarlier }
                        return
                    }
                }
                guard shouldNavigate() else { return }
                paged = true
                if let match = await find.selectNewMatch(excluding: known, query: query, shouldSelect: shouldNavigate) {
                    if step == 1 {
                        // Wrapping forward takes the oldest match, including pages not yet loaded.
                        continue
                    }
                    revealRow(match)
                    return
                }
            }
            guard shouldNavigate() else { return }
            if let step, let row = find.step(step == 1 ? -find.currentIndex : step) {
                revealRow(row)
            } else if paged, let position,
                      let id = store.timeline.readingRowID(for: position.id, expandedTurns: expandedTurns) {
                await viewport.settle(.init(id: id, offset: position.offset), proxy: proxy, epoch: epoch)
            }
        }
    }

    private func move(_ step: Int) {
        // Return or ⌘G confirms the typed query immediately. Once scanning
        // has begun, repeated keys must not restart it or skip the first hit.
        if let pending {
            if pending.debounce, find.highlightedQuery.isEmpty { self.pending = Search() }
            return
        }
        guard !find.matches.isEmpty else { return }
        if hasEarlier && (step < 0 ? find.currentIndex == 0 : find.currentIndex == find.matches.count - 1) {
            pending = Search(step: step)
        } else if let row = find.step(step) { revealRow(row) }
    }

    private var bar: some View {
        TimelineFindBar(
            query: Binding(
                get: { find.query },
                set: { value in
                    failed = false
                    find.editQuery(value)
                    pending = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : Search(debounce: true)
                }
            ),
            matchCount: find.matches.count,
            currentIndex: find.currentIndex,
            searching: pending != nil,
            hasEarlier: hasEarlier,
            isComposing: { viewport.window?.hasMarkedText == true },
            onPrevious: { move(-1) },
            onNext: { move(1) },
            onClose: onClose
        )
    }
}

/// A reasoning token cannot change a scheduled task snapshot.
private struct ScheduledTaskResults: View, Equatable {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let items: [VPItem]
    let revision: Int

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.items == rhs.items
    }

    var body: some View {
        let entries = ScheduledTaskPayloadParser.extractEntries(from: items)
        ForEach(entries) { entry in
            let live = host.schedules.tasksByID[entry.snapshot.id]
            let displayed = live ?? entry.snapshot
            ScheduledTaskInlineCard(
                task: displayed,
                isDeleted: host.schedules.model.hasSnapshot && live == nil,
                onEdit: { window.scheduledTaskEditor = .edit(displayed) },
                onTogglePause: { Task { _ = await host.toggleScheduledTaskPause(displayed) } },
                onRunNow: { Task { _ = await host.runScheduledTaskNow(id: displayed.id) } },
                onOpenHub: { window.go(.scheduled) },
                onDelete: { Task { _ = await host.deleteScheduledTask(id: displayed.id) } }
            )
        }
    }
}

private extension TimelineRow {
    var messageItem: VPItem? {
        switch self {
        case let .user(item), let .assistant(item): item
        default: nil
        }
    }
}
