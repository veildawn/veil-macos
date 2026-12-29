import SwiftUI
import VeilProtocol
import VeilUI

struct ThreadProgressView: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    let id: String
    @State private var snapshot: VPThreadProgress?
    @State private var policy = VPThreadPolicy()
    @State private var busy = false
    @State private var failure: String?
    @State private var choosing = false
    @State private var page = 0

    var body: some View {
        Group {
            if let snapshot {
                ProgressPanel(snapshot: snapshot, policy: $policy, page: $page, failure: failure,
                              choose: { choosing = true }, cancel: { dismiss() },
                              save: { Task { await save() } }, open: { child in
                    dismiss()
                    window.go(.thread(child))
                })
            } else if let failure {
                VStack { Text(verbatim: failure); Button("action.cancel") { dismiss() } }.padding()
            } else { ProgressView().padding(40) }
        }
        .interactiveDismissDisabled(busy)
        .disabled(busy)
        .sheet(isPresented: $choosing) { ThreadDecisionSettings(threadID: id) }
        .task(id: refreshKey) {
            if snapshot != nil { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled else { return }
            do {
                let value = try await host.request(.threadProgressGet, .with { $0.threadID = id })
                guard !Task.isCancelled else { return }
                if snapshot == nil { policy = value.policy }
                snapshot = value
                failure = nil
            } catch { if !Task.isCancelled { failure = AgentLibraryModel.message(error) } }
        }
    }

    private var refreshKey: [Int64] {
        ([id] + (snapshot?.nodes.map { $0.thread.id } ?? [])).map { host.shell.threads[$0]?.updatedAtMs ?? 0 }
    }

    private func save() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await host.request(.threadPolicyPut, .with { $0.threadID = id; $0.policy = policy })
            dismiss()
        } catch { failure = AgentLibraryModel.message(error) }
    }
}

struct ProgressPanel: View {
    let snapshot: VPThreadProgress
    @Binding var policy: VPThreadPolicy
    @Binding var page: Int
    let failure: String?
    let choose: () -> Void
    let cancel: () -> Void
    let save: () -> Void
    let open: (String) -> Void

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Label("decision.thread", systemImage: "arrow.triangle.branch").font(.title2.bold())
                Spacer()
                label(snapshot.phase).foregroundStyle(.secondary)
            }
            Picker("decision.thread", selection: $page) {
                Text("run.overview").tag(0)
                Text("run.tree").tag(3)
                Text("run.policy").tag(1)
                Text("run.history").tag(2)
            }.labelsHidden().pickerStyle(.segmented)
            if page == 1 { controls }
            else {
                ScrollView {
                    if page == 0 { overview }
                    else if page == 3 { tree }
                    else { history }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            HStack {
                Button("decision.title", action: choose)
                Spacer()
                if policy != snapshot.policy {
                    Button("orchestration.cancel", action: cancel).keyboardShortcut(.cancelAction)
                    Button("orchestration.save", action: save).keyboardShortcut(.defaultAction)
                        .disabled(policy.acceptance.utf8.count > 4096 || policy.constraints.utf8.count > 4096 || policy.requiredCheck.utf8.count > 4096)
                } else { Button("action.done", action: cancel).keyboardShortcut(.cancelAction) }
            }
        }.padding(20).frame(width: 570, height: 536)
    }

    private var controls: some View {
        Form {
            Section {
                TextField("run.constraints", text: $policy.constraints, axis: .vertical).lineLimit(1...3)
                TextField("run.acceptance", text: $policy.acceptance, axis: .vertical).lineLimit(1...3)
                TextField("run.required", text: $policy.requiredCheck)
            } footer: {
                Text("run.checkHint").fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Stepper(value: $policy.continuations, in: 0...16) {
                    LabeledContent("run.continue", value: policy.continuations.formatted())
                }
                Stepper(value: $policy.parallelism, in: 0...16) {
                    LabeledContent("run.parallelism", value: policy.parallelism.formatted())
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("run.hint")
                    Text("run.guard")
                }.fixedSize(horizontal: false, vertical: true)
            }
        }.formStyle(.grouped)
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                metric("run.tokens", snapshot.tokens)
                metric("run.seconds", UInt64(snapshot.seconds))
                metric("run.continue", UInt64(snapshot.continuations), UInt64(snapshot.policy.continuations))
            }
            if snapshot.missingUsage { Text("run.estimated").font(.caption).foregroundStyle(.secondary) }
            block("run.goal", snapshot.objective)
            ForEach(snapshot.updates.indices, id: \.self) { index in
                block("run.appendGoal", snapshot.updates[index])
            }
            Text("run.goalHint").font(.caption).foregroundStyle(.secondary)
            block("run.constraints", snapshot.policy.constraints)
            block("run.acceptance", snapshot.policy.acceptance)
            if !snapshot.policy.requiredCheck.isEmpty {
                block("run.required", snapshot.policy.requiredCheck)
                Label(snapshot.checkPassed ? "run.checkPassed" : "run.pendingCheck",
                      systemImage: snapshot.checkPassed ? "checkmark.circle" : "clock").foregroundStyle(.secondary)
            }
            if !snapshot.steps.isEmpty {
                Divider()
                ProgressView(value: Double(snapshot.finished), total: Double(snapshot.steps.count))
                ForEach(snapshot.steps.indices, id: \.self) { index in
                    Label {
                        Text(verbatim: HiddenControlVisuals.visualize(snapshot.steps[index]))
                    } icon: {
                        Image(systemName: snapshot.stepDone.indices.contains(index) && snapshot.stepDone[index] ? "checkmark.circle.fill" : "circle")
                    }
                }
            }
            block("run.evidence", snapshot.evidence)
        }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tree: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            block("run.goal", snapshot.objective)
            if snapshot.nodes.isEmpty { Text("run.noChildren").foregroundStyle(.secondary) }
            ForEach(snapshot.nodes, id: \.thread.id) { node in
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Button { open(node.thread.id) } label: {
                        HStack {
                            Image(systemName: "arrow.turn.down.right")
                            Text(verbatim: VeilLabels.title(node.thread)).bold().lineLimit(2)
                            Spacer()
                            Text(verbatim: VeilLabels.status(node.thread.status)).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if !node.waitingReason.isEmpty {
                        label(node.waitingReason).foregroundStyle(.secondary)
                    }
                    ForEach(node.dependsOn, id: \.self) { ref in
                        Button { open(ref) } label: {
                            HStack {
                                Image(systemName: "link")
                                Text(verbatim: snapshot.nodes.first(where: { $0.thread.id == ref }).map { VeilLabels.title($0.thread) } ?? ref)
                            }.lineLimit(1)
                        }.buttonStyle(.link).help("run.dependency")
                    }
                    DisclosureGroup("run.path") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: node.sourceTurnID + " → " + node.turnID)
                            if !node.checkpoint.isEmpty { Text(verbatim: node.checkpoint) }
                        }.font(.caption.monospaced()).textSelection(.enabled)
                    }.font(.callout).foregroundStyle(.secondary)
                }.padding(.leading, CGFloat(max(0, Int(node.depth) - 1)) * 16)
            }
        }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metric(_ title: LocalizedStringKey, _ value: UInt64, _ cap: UInt64 = 0) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(verbatim: cap == 0 ? value.formatted() : value.formatted() + " / " + cap.formatted())
                .font(.headline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func block(_ title: LocalizedStringKey, _ value: String) -> some View {
        if !value.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(verbatim: HiddenControlVisuals.visualize(value)).textSelection(.enabled)
            }
        }
    }

    private var history: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            if snapshot.history.isEmpty { Text("run.idle").foregroundStyle(.secondary) }
            ForEach(snapshot.history.indices, id: \.self) { index in
                let item = snapshot.history[index]
                HStack {
                    Text(verbatim: "#" + String(item.ordinal)).monospacedDigit().foregroundStyle(.secondary)
                    label(item.action).bold()
                    if item.source == "rules" { Text("decision.local") }
                    if item.source == "agent" { Text("run.agent").foregroundStyle(.secondary) }
                    if item.source == "observe" { Text("decision.observe") }
                    if item.source == "assist" { Text("decision.assist") }
                    if item.hasConfidence { Text(item.confidence, format: .percent) }
                    Spacer()
                    Text(Date(timeIntervalSince1970: Double(item.timeMs) / 1000), format: .dateTime.month().day().hour().minute().second())
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !item.detail.isEmpty {
                    Text(verbatim: HiddenControlVisuals.visualize(item.detail)).textSelection(.enabled).lineLimit(5)
                }
                Divider()
            }
        }
    }

    private func label(_ code: String) -> Text {
        switch code {
        case "replaceGoal": Text("run.replaceGoal")
        case "appendGoal": Text("run.appendGoal")
        case "undoGoal": Text("run.undoGoal")
        case "noRevision": Text("run.noRevision")
        case "verified": Text("run.verified")
        case "invalidated": Text("run.invalidated")
        case "redirect": Text("run.redirect")
        case "retryStart": Text("run.retryStart")
        case "dependency": Text("run.waitDependency")
        case "dependencyFailed": Text("run.dependencyFailed")
        case "workspace": Text("run.workspace")
        case "parallelism": Text("run.waitSlot")
        case "user": Text("run.user")
        case "steer": Text("run.latest")
        case "continuation": Text("run.continue")
        case "child": Text("run.child")
        case "plan": Text("run.plan")
        case "checkPassed": Text("run.checkPassed")
        case "checkFailed": Text("run.checkFailed")
        case "met": Text("run.met")
        case "incomplete": Text("run.incomplete")
        case "blocked": Text("run.blocked")
        case "stalled": Text("run.stalled")
        case "repeatedFailure": Text("run.repeatedFailure")
        case "unverified": Text("run.unverified")
        case "running": Text("run.running")
        case "waiting": Text("decision.wait")
        case "stopped": Text("run.stopped")
        case "queued": Text("run.queued")
        case "policy": Text("run.policy")
        case "idle": Text("run.idle")
        default: decisionLabel(code)
        }
    }
}
