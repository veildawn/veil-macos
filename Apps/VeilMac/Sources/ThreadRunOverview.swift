import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ThreadRunOverview: View {
    @Environment(WindowModel.self) private var window
    @Environment(\.isSecondarySplitPane) private var secondary
    let snapshot: VPThreadProgress
    let tasks: OrchestrationTasks
    let receivedAt: Date
    let connected: Bool
    let canDraft: Bool
    let draft: ThreadDraftModel
    let command: (String) -> String?
    let reveal: (String) -> Void
    let edit: () -> Void
    let showTasks: (DelegatedWorkStatus?) -> Void
    @State private var showUpdates = false

    private var failed: Bool { snapshot.failedCheckCount > 0 }
    private var canContinue: Bool {
        connected && canDraft && !snapshot.active && tasks.pendingIDs.isEmpty
            && ["incomplete", "unverified", "stalled", "repeatedFailure", "blocked", "stopped"].contains(snapshot.phase)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                status
                if !snapshot.objective.isEmpty {
                    ThreadRunGoal(objective: snapshot.objective, canUndo: snapshot.canUndoGoal,
                                  canEdit: connected && canDraft && !snapshot.active, draft: draft)
                }
                if !snapshot.updates.isEmpty { updates }
                if !snapshot.steps.isEmpty { plan }
                if !tasks.nodes.isEmpty { workers }
                Divider()
                criteria
                if !snapshot.evidence.isEmpty { section("run.evidence", text: snapshot.evidence) }
            }
            .font(.system(size: 13))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: RunLabels.symbol(snapshot.phase))
                    .foregroundStyle(RunLabels.color(snapshot.phase))
                Text(verbatim: RunLabels.action(snapshot.phase)).fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 15, weight: .semibold))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("run.phase")
            HStack(spacing: 12) {
                if snapshot.active && connected {
                    TimelineView(.periodic(from: receivedAt, by: 1)) { context in
                        elapsed(extra: max(0, context.date.timeIntervalSince(receivedAt)))
                    }
                } else { elapsed(extra: 0) }
                HStack(spacing: 4) {
                    Text(verbatim: (snapshot.missingUsage ? "≈ " : "") + TokenFormat.compact(snapshot.tokens))
                    Text("run.tokenUnit")
                }
                .help(Text("run.tokens") + Text(verbatim: " · " + snapshot.tokens.formatted()))
                .accessibilityLabel(Text("run.tokens"))
                .accessibilityValue(Text(verbatim: snapshot.tokens.formatted()))
                if snapshot.policy.continuations > 0 || snapshot.continuations > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                        Text(verbatim: snapshot.continuations.formatted() + " / " + snapshot.policy.continuations.formatted())
                    }.help(Text("run.continue")).accessibilityLabel(Text("run.continue"))
                }
            }
            .font(.system(size: 12).monospacedDigit()).lineLimit(1)
            .foregroundStyle(VeilTheme.secondaryText)
            if snapshot.missingUsage { Text("run.estimated").font(.caption).foregroundStyle(VeilTheme.secondaryText) }
            if failed {
                HStack(spacing: 6) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(VeilTheme.danger)
                    Text("run.checkFailed").fontWeight(.medium)
                    Text(verbatim: "× " + snapshot.failedCheckCount.formatted()).monospacedDigit()
                    Spacer(minLength: 0)
                    failureLinks
                }
                .padding(10)
                .background(VeilTheme.danger.opacity(0.075), in: RoundedRectangle(cornerRadius: 8))
            }
            if canContinue {
                HStack(spacing: 8) {
                    let message = String(localized: "run.retryDraft")
                    let prepared = draft.text == message
                    Button {
                        if prepared || draft.prepareFollowUp(message), !secondary { window.focusComposer() }
                    } label: {
                        Label(prepared ? "run.focusDraft" : "run.draft", systemImage: "square.and.pencil")
                    }
                    .disabled(!draft.isEmpty && !prepared)
                    .help(Text("run.draftHint"))
                    .accessibilityIdentifier("run.draftFollowUp")
                    if !draft.isEmpty {
                        Text(prepared ? "run.draftReady" : "run.hasDraft")
                            .font(.caption).foregroundStyle(VeilTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder private var failureLinks: some View {
        let ids = snapshot.failedCheckItemIds
        if ids.count > 1 {
            Menu("run.locate") {
                ForEach(ids.indices, id: \.self) { i in
                    let id = ids[i]
                    let text = command(id) ?? (id == snapshot.requiredCheckItemID
                        ? snapshot.policy.requiredCheck : String(id.suffix(8)))
                    Button { reveal(id) } label: {
                        Text(verbatim: "\(i + 1)  " + HiddenControlVisuals.visualize(String(text.prefix(90))))
                    }
                }
            }
            .fixedSize()
            .accessibilityIdentifier("run.revealFailure")
        } else if let first = ids.first {
            Button("run.locate") { reveal(first) }
                .buttonStyle(.link).foregroundStyle(VeilTheme.link)
                .accessibilityIdentifier("run.revealFailure")
        }
    }

    private func elapsed(extra: TimeInterval) -> some View {
        let duration = Duration.seconds(max(1, Double(snapshot.seconds) + extra))
        return HStack(spacing: 4) {
            Image(systemName: "clock")
            if snapshot.seconds == 0 && extra < 1 { Text(verbatim: "<") }
            Text(verbatim: duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated,
                                                       maximumUnitCount: 2)))
        }.help(Text("run.elapsed"))
    }

    private var updates: some View {
        DisclosureGroup(isExpanded: $showUpdates) {
            ForEach(snapshot.updates.indices, id: \.self) { index in
                value(snapshot.updates[index]).padding(.vertical, 3)
            }
        } label: {
            HStack(spacing: 5) {
                heading("run.appendGoal")
                Text(verbatim: snapshot.updates.count.formatted()).foregroundStyle(VeilTheme.secondaryText)
            }
        }
    }

    private var plan: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                heading("run.steps")
                Spacer()
                Text(verbatim: "\(snapshot.finished) / \(snapshot.steps.count)")
                    .font(.callout.monospacedDigit()).foregroundStyle(VeilTheme.secondaryText)
            }
            ProgressView(value: Double(snapshot.finished), total: Double(snapshot.steps.count))
                .progressViewStyle(RunPlanBar())
                .accessibilityLabel(Text("run.steps"))
            ForEach(snapshot.steps.indices, id: \.self) { i in
                let done = snapshot.stepDone.indices.contains(i) && snapshot.stepDone[i]
                let current = !done && snapshot.activeSteps.contains(UInt32(i))
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: done ? "checkmark.circle.fill" : current ? "circle.inset.filled" : "circle")
                        .foregroundStyle(done ? VeilTheme.added : current ? VeilTheme.link : VeilTheme.secondaryText)
                        .frame(width: 15)
                        .accessibilityLabel(Text(done ? "run.finished" : (current ? "run.currentStep" : "run.pending")))
                    value(snapshot.steps[i])
                        .fontWeight(current ? .medium : .regular)
                        .foregroundStyle(done ? VeilTheme.secondaryText : VeilTheme.primaryText)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var workers: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button { showTasks(nil) } label: {
                HStack {
                    heading("run.tree")
                    Text(verbatim: tasks.nodes.count.formatted()).foregroundStyle(VeilTheme.secondaryText)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { counts }.fixedSize()
                VStack(alignment: .leading, spacing: 6) { counts }
            }
        }
    }

    @ViewBuilder private var counts: some View {
        ForEach(DelegatedWorkStatus.allCases, id: \.self) { status in
            if let count = tasks.counts[status] {
                Button { showTasks(status) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: status.symbol).foregroundStyle(status.color)
                        Text(verbatim: status.label)
                        Text(verbatim: count.formatted()).monospacedDigit().fontWeight(.medium)
                    }.font(.callout).padding(.vertical, 3).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    private var criteria: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                heading("run.acceptance")
                Spacer()
                Button("action.edit", action: edit).buttonStyle(.link).foregroundStyle(VeilTheme.link)
                    .disabled(!connected)
            }
            if !snapshot.policy.acceptance.isEmpty { value(snapshot.policy.acceptance) }
            if !snapshot.policy.requiredCheck.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    value(snapshot.policy.requiredCheck)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
                        .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 7))
                    HStack(spacing: 6) {
                        let code = RunLabels.checkAction(snapshot)
                        Image(systemName: RunLabels.symbol(code))
                            .foregroundStyle(RunLabels.color(code))
                        Text(verbatim: RunLabels.action(code)).fixedSize(horizontal: false, vertical: true)
                        if !snapshot.requiredCheckItemID.isEmpty && snapshot.failedCheckItemIds != [snapshot.requiredCheckItemID] {
                            Spacer()
                            Button("run.locate") { reveal(snapshot.requiredCheckItemID) }
                                .buttonStyle(.link).foregroundStyle(VeilTheme.link).fixedSize()
                                .accessibilityIdentifier("run.revealCheck")
                        }
                    }.font(.callout)
                }
            } else {
                Text("run.noCommand").foregroundStyle(VeilTheme.secondaryText).font(.callout)
            }
            if !snapshot.policy.constraints.isEmpty {
                section("run.constraints", text: snapshot.policy.constraints).padding(.top, 4)
            }
        }
    }

    private func heading(_ key: LocalizedStringKey) -> some View {
        Text(key).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func section(_ key: LocalizedStringKey, text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heading(key)
            value(text)
        }
    }

    private func value(_ text: String) -> some View {
        Text(verbatim: HiddenControlVisuals.visualize(text)).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
    }
}

private struct RunPlanBar: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        let fraction = min(1, max(0, configuration.fractionCompleted ?? 0))
        return GeometryReader { space in
            Capsule().fill(VeilTheme.rowSelected)
                .overlay(alignment: .leading) {
                    Capsule().fill(fraction == 1 ? VeilTheme.added : VeilTheme.link)
                        .frame(width: space.size.width * fraction)
                }
        }.frame(height: 4)
    }
}
