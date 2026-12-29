import SwiftUI
import VeilProtocol

struct ThreadDecisionSettings: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    var threadID = ""
    @State private var loaded: VPDecisionState?
    @State private var mode = VPDecisionMode.primary
    @State private var key = ""
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        Group {
            if let loaded {
                DecisionForm(thread: !threadID.isEmpty, state: loaded, mode: $mode, key: $key,
                             failure: failure, cancel: { dismiss() }, save: { remove in
                    Task { await save(remove: remove) }
                })
            } else if let failure {
                VStack {
                    Text(verbatim: failure)
                    Button("action.cancel") { dismiss() }
                }.padding()
            } else { ProgressView().padding(32) }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .task(id: threadID) {
            do {
                let state = try await host.request(.decisionGet, .with { $0.threadID = threadID })
                mode = state.configured || state.mode == .inherit || state.mode == .local ? state.mode : .primary
                loaded = state
            } catch { failure = AgentLibraryModel.message(error) }
        }
        .onDisappear { key = "" }
    }

    private func save(remove: Bool) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            _ = try await host.request(.decisionPut, .with {
                $0.threadID = threadID
                $0.mode = remove ? .primary : mode
                if remove { $0.apiKey = "" }
                else if !key.isEmpty { $0.apiKey = key }
            })
            dismiss()
        } catch { failure = AgentLibraryModel.message(error) }
    }
}

struct DecisionForm: View {
    let thread: Bool
    let state: VPDecisionState
    @Binding var mode: VPDecisionMode
    @Binding var key: String
    let failure: String?
    let cancel: () -> Void
    let save: (Bool) -> Void
    @State private var removing = false
    @State private var revealKey = false

    private var canSave: Bool {
        if !key.isEmpty { return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return mode == .primary || mode == .local || mode == .inherit || state.configured
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(thread ? "decision.thread" : "decision.title", systemImage: "arrow.triangle.branch")
                .font(.title2.bold())
            Picker("decision.title", selection: $mode) {
                if thread { Text("decision.inherit").tag(VPDecisionMode.inherit) }
                Text("decision.primary").tag(VPDecisionMode.primary)
                Text("decision.local").tag(VPDecisionMode.local)
                if state.configured || revealKey {
                    Text("decision.observe").tag(VPDecisionMode.observe)
                    Text("decision.assist").tag(VPDecisionMode.assist)
                }
            }.labelsHidden().pickerStyle(.radioGroup)
            Text("run.local").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !thread && !state.configured {
                DisclosureGroup("run.optional", isExpanded: $revealKey) {
                    SecureField("decision.key", text: $key).textFieldStyle(.roundedBorder).padding(.top, 6)
                }.onChange(of: revealKey) {
                    if !revealKey { key = ""; if mode != .local { mode = .primary } }
                }
            }
            if state.configured || revealKey {
                Text("decision.privacy").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if thread {
                if mode == .inherit {
                    LabeledContent("decision.current") { modeText(state.effective) }
                }
                if !state.lastAction.isEmpty {
                    Divider()
                    LabeledContent("decision.last") {
                        modeText(state.lastMode)
                        Text("·")
                        decisionLabel(state.lastAction)
                        if state.hasConfidence { Text(state.confidence, format: .percent.precision(.fractionLength(0))) }
                    }.font(.callout)
                }
            } else if state.configured {
                HStack {
                    SecureField(state.configured ? "decision.replace" : "decision.key", text: $key)
                        .textFieldStyle(.roundedBorder)
                    if state.configured {
                        Button("action.remove", role: .destructive) { removing = true }
                            .confirmationDialog("decision.remove", isPresented: $removing, titleVisibility: .visible) {
                                Button("action.remove", role: .destructive) { save(true) }
                            }
                    }
                }
            }
            if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("orchestration.cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("orchestration.save") { save(false) }.disabled(!canSave).keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 490)
    }

    private func modeText(_ value: VPDecisionMode) -> Text {
        switch value {
        case .local: Text("decision.local")
        case .observe: Text("decision.observe")
        case .assist: Text("decision.assist")
        default: Text("decision.primary")
        }
    }

}

func decisionLabel(_ action: String) -> Text {
    switch action {
    case "clarify": Text("decision.clarify")
    case "split": Text("decision.split")
    case "wait": Text("decision.wait")
    case "investigate": Text("decision.investigate")
    case "synthesize": Text("decision.synthesize")
    case "proceed": Text("decision.proceed")
    case "primary": Text("decision.primary")
    case "uncertain": Text("decision.uncertain")
    default: Text("decision.unavailable")
    }
}
