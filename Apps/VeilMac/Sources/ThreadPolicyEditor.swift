import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI
import VeilTransport

/// A local copy keeps streaming snapshots and failed saves out of the user's edits.
struct ThreadPolicyEditor: View {
    @Environment(\.dismiss) private var dismiss
    let latest: ThreadPolicyDraft
    @State private var original: ThreadPolicyDraft
    @State private var draft: ThreadPolicyDraft
    @State private var saving = false
    @State private var failure: String?
    let creating: Bool
    let save: @MainActor (ThreadPolicyDraft, ThreadPolicyDraft) async throws -> Void

    init(initial: ThreadPolicyDraft, creating: Bool,
         save: @escaping @MainActor (ThreadPolicyDraft, ThreadPolicyDraft) async throws -> Void) {
        latest = initial
        _original = State(initialValue: initial)
        _draft = State(initialValue: initial)
        self.creating = creating
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Label("run.policy", systemImage: "checklist").font(.title3.weight(.semibold))
                Spacer()
                if !draft.isEmpty {
                    Button("run.defaults") { draft = .init() }.buttonStyle(.link)
                }
            }

            field("run.acceptance", text: $draft.acceptance)
            field("run.constraints", text: $draft.constraints)
            VStack(alignment: .leading, spacing: 5) {
                field("run.required", text: $draft.requiredCheck, command: true)
                Text("run.checkHint").foregroundStyle(VeilTheme.secondaryText)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                limit("run.continue", value: $draft.continuations, zero: "run.off")
                limit("run.parallelism", value: $draft.parallelism, zero: "run.hostLimit")
                Text("run.guard")
                    .foregroundStyle(VeilTheme.secondaryText)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if !creating && latest != original && !saving {
                HStack {
                    Text("run.policyChanged").fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("run.reloadPolicy") {
                        original = latest
                        draft = latest
                        failure = nil
                    }
                }.font(.callout)
            } else if let failure {
                Text(verbatim: failure).foregroundStyle(VeilTheme.danger).textSelection(.enabled)
            } else if !draft.isValid {
                Label("run.invalidPolicy", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(VeilTheme.danger).font(.callout)
            } else {
                let changed = !creating && draft.changesCriteria(of: original.policy)
                Label(creating ? "run.firstTurn" : (changed ? "run.resetEvidence" : "run.nextTurn"),
                      systemImage: changed ? "exclamationmark.triangle" : "info.circle")
                    .font(.callout).foregroundStyle(VeilTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("orchestration.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("orchestration.save") { commit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!draft.isValid || draft.policy == original.policy || !creating && latest != original)
                    .accessibilityIdentifier("run.policy.save")
            }
        }
        .padding(22)
        .frame(width: 510)
        .background(VeilTheme.surface)
        .foregroundStyle(VeilTheme.primaryText)
        .disabled(saving)
        .interactiveDismissDisabled(saving || draft != original)
        .onChange(of: draft) { failure = nil }
    }

    private func field(_ title: LocalizedStringKey, text: Binding<String>, command: Bool = false) -> some View {
        let bytes = text.wrappedValue.utf8.count
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if bytes >= ThreadPolicyDraft.byteLimit - 256 {
                    Text("run.byteCount \(bytes) \(ThreadPolicyDraft.byteLimit)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(bytes > ThreadPolicyDraft.byteLimit ? VeilTheme.danger : VeilTheme.secondaryText)
                }
            }
            TextField(title, text: text, prompt: Text(command ? "run.commandExample" : "run.optionalText"),
                      axis: command ? .horizontal : .vertical)
                .font(command ? .system(.body, design: .monospaced) : .body)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
                .autocorrectionDisabled(command)
        }
    }

    private func limit(_ title: LocalizedStringKey, value: Binding<UInt32>, zero: LocalizedStringKey) -> some View {
        Stepper(value: value, in: 0...16) {
            HStack {
                Text(title)
                Spacer()
                if value.wrappedValue == 0 {
                    Text(zero).foregroundStyle(VeilTheme.secondaryText)
                } else {
                    Text(verbatim: value.wrappedValue.formatted()).monospacedDigit()
                }
            }
        }
    }

    private func commit() {
        guard !saving, draft.isValid else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await save(ThreadPolicyDraft(draft.policy), original)
                dismiss()
            } catch let error as VPRemoteError where error.error.code == VPErrorCode.commandConflict {
                failure = String(localized: "run.policyChanged")
            } catch {
                failure = AgentLibraryModel.message(error)
            }
        }
    }
}
