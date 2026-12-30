import SwiftUI
import VeilClientRuntime
import VeilUI

/// A revision stays in the composer until the user actually sends it.
struct ThreadRunGoal: View {
    private enum Intent: Hashable { case append, replace, undo }

    @Environment(WindowModel.self) private var window
    @Environment(\.isSecondarySplitPane) private var secondary
    let objective: String
    let canUndo: Bool
    let canEdit: Bool
    let draft: ThreadDraftModel
    @State private var expanded = false
    @State private var editing = false
    @State private var intent = Intent.append
    @State private var change = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let long = objective.utf8.count > 500 || objective.lazy.filter(\.isNewline).prefix(7).count >= 7
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("run.goal").font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .help(Text("run.goalHint"))
                Spacer()
                if canEdit {
                    Button("run.editGoal") { editing = true }
                        .buttonStyle(.link).foregroundStyle(VeilTheme.link)
                        .disabled(!draft.isEmpty)
                        .help(Text(draft.isEmpty ? "run.goalHint" : "run.hasDraft"))
                        .accessibilityIdentifier("run.goal.edit")
                        .popover(isPresented: $editing) { revisionForm }
                }
            }
            Text(verbatim: HiddenControlVisuals.visualize(objective))
                .textSelection(.enabled)
                .lineLimit(long && !expanded ? 6 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(2)
            if long {
                Button(expanded ? "panel.show_less" : "sidebar.show_more") { expanded.toggle() }
                    .buttonStyle(.link).foregroundStyle(VeilTheme.link).font(.callout)
            }
        }
        .onChange(of: objective) { expanded = false; editing = false }
        .onChange(of: canUndo) { if !canUndo && intent == .undo { intent = .append } }
    }

    private var message: String? {
        if intent == .undo { return canUndo ? String(localized: "run.promptUndo") : nil }
        let content = change.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return nil }
        let prefix = intent == .append ? String(localized: "run.promptAppend") : String(localized: "run.promptReplace")
        return prefix + (prefix.hasSuffix(":") ? " " : "") + content
    }

    private var revisionForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("run.editGoal", selection: $intent) {
                Text("run.goalAdd").tag(Intent.append)
                Text("run.goalReplace").tag(Intent.replace)
                if canUndo { Text("run.goalUndo").tag(Intent.undo) }
            }
            .labelsHidden()
            .accessibilityIdentifier("run.goal.intent")
            if intent != .undo {
                TextField(intent == .append ? "run.goalAdd" : "run.goalReplace", text: $change, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...6)
                    .focused($fieldFocused)
                    .onAppear { fieldFocused = true }
                    .accessibilityIdentifier("run.goal.input")
            }
            Text(intent == .undo ? "run.goalUndoHint" : (intent == .append ? "run.goalKeepPlan" : "run.goalResetPlan"))
                .font(.callout).foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("orchestration.cancel") { editing = false }
                    .keyboardShortcut(.cancelAction)
                Button("run.toDraft") {
                    guard canEdit, let message, draft.prepareFollowUp(message) else { return }
                    editing = false
                    change = ""
                    intent = .append
                    if !secondary { window.focusComposer() }
                }
                .disabled(message == nil || !draft.isEmpty || !canEdit)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("run.goal.stage")
            }
        }
        .padding(16).frame(width: 328)
        .background(VeilTheme.surface)
    }
}
