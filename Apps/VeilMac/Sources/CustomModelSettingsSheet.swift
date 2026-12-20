import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Capabilities are the user's declarations about an endpoint. Saving
/// rewrites the agent's model entries without contacting the endpoint.
struct CustomModelSettingsSheet: View {
    nonisolated static let levels = VPCustomModelSettings.agentLevels
    nonisolated static let startingLevels: Set<String> = ["off", "low", "medium", "high"]

    struct Draft: Identifiable, Equatable {
        let id: String
        var thinking = false
        var levels = CustomModelSettingsSheet.startingLevels
        var names: [String: String] = [:]
        var values: [String: String] = [:]
        var image = false
        var context = ""
        var maxOutput = ""

        init(id: String, saved: VPCustomModelSettings?) {
            self.id = id
            guard let saved else { return }
            thinking = !saved.efforts.isEmpty
            if thinking { levels = Set(saved.efforts) }
            names = saved.effortNames
            values = saved.effortValues
            image = saved.imageInput
            context = saved.contextWindow > 0 ? String(saved.contextWindow) : ""
            maxOutput = saved.maxOutputTokens > 0 ? String(saved.maxOutputTokens) : ""
        }

        /// Accepts plain token counts and the usual 128k / 1m shorthand.
        static func tokens(_ text: String) -> Int64?? {
            var digits = text.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: ",", with: "")
            guard !digits.isEmpty else { return .some(nil) }
            var scale: Int64 = 1
            if digits.hasSuffix("k") { scale = 1000; digits.removeLast() }
            else if digits.hasSuffix("m") { scale = 1_000_000; digits.removeLast() }
            guard let number = Int64(digits), number > 0, number <= 100_000_000 / scale else { return nil }
            return .some(number * scale)
        }

        var offered: [String] { CustomModelSettingsSheet.levels.filter(levels.contains) }

        func name(_ level: String) -> String {
            let custom = names[level]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return custom.isEmpty ? VeilLabels.effort(level) : custom
        }

        var validLevels: Bool {
            guard thinking else { return true }
            let labels = offered.map(name)
            return Set(labels.map { $0.lowercased() }).count == labels.count
                && labels.allSatisfy(VPCustomModelSettings.validEffortName)
                && offered.allSatisfy { level in
                    let value = values[level]?.trimmingCharacters(in: .whitespaces) ?? ""
                    return value.isEmpty || VPCustomModelSettings.validEffortValue(value)
                }
        }

        var isValid: Bool {
            guard let window = Self.tokens(context), let output = Self.tokens(maxOutput) else { return false }
            if let window, let output, output > window { return false }
            return validLevels && (!thinking || levels.contains { $0 != "off" })
        }

        var settings: VPCustomModelSettings {
            VPCustomModelSettings.with {
                $0.id = id
                if thinking {
                    $0.efforts = offered
                    for level in $0.efforts {
                        if let name = names[level]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                            $0.effortNames[level] = name
                        }
                        let value = values[level]?.trimmingCharacters(in: .whitespaces) ?? ""
                        if !value.isEmpty, level == "off" || value != level { $0.effortValues[level] = value }
                    }
                }
                $0.imageInput = image
                $0.contextWindow = (Self.tokens(context) ?? nil) ?? 0
                $0.maxOutputTokens = (Self.tokens(maxOutput) ?? nil) ?? 0
            }
        }

        var isCustomized: Bool { thinking || image || !context.isEmpty || !maxOutput.isEmpty }
    }

    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let scope: ModelProviderScope
    let option: VPModelProviderOption
    private let preset: VPCustomModelPreset?
    private let original: VPCustomModelSettings?
    @State private var draft: Draft
    @FocusState private var focusedLevel: String?
    @State private var saving = false
    @State private var failure: String?

    init(scope: ModelProviderScope, option: VPModelProviderOption, modelID: String) {
        self.scope = scope
        self.option = option
        let saved = option.custom.models.first { $0.id == modelID }
        let matched = option.custom.presets.first { $0.settings.id == modelID }
        original = saved
        preset = matched
        _draft = State(initialValue: Draft(id: modelID, saved: saved ?? matched?.settings))
    }

    private var overrideSettings: VPCustomModelSettings? {
        let settings = draft.settings
        if let preset { return settings == preset.settings ? nil : settings }
        return draft.isCustomized ? settings : nil
    }

    private var canSave: Bool {
        !saving && host.connection == .connected && draft.isValid && overrideSettings != original
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ModelFormIcon(symbol: SettingsCategory.models.icon)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: draft.id).font(.title3.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle).help(draft.id).textSelection(.enabled)
                    HStack(spacing: 6) {
                        Text(verbatim: option.id)
                        if case .shared = scope { Text("models.shared.badge") }
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if let preset {
                    VStack(alignment: .trailing, spacing: 2) {
                        Button("providers.models.restore") {
                            draft = Draft(id: draft.id, saved: preset.settings)
                            failure = nil
                        }
                        .buttonStyle(.link)
                        .disabled(saving || (draft.isValid && overrideSettings == nil))
                        Text("providers.models.preset \(preset.source)").font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
            }
            editor.disabled(saving)
            Group {
                if let failure {
                    Text(verbatim: failure).foregroundStyle(VeilTheme.danger)
                } else if !draft.validLevels {
                    Text("providers.models.invalidLevels").foregroundStyle(VeilTheme.danger)
                } else if !draft.isValid {
                    Text("providers.models.invalid").foregroundStyle(VeilTheme.danger)
                } else {
                    Text("providers.models.help").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("action.save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(width: 556)
        .interactiveDismissDisabled(saving)
    }

    @ViewBuilder private var editor: some View {
        ModelFormGroup {
            HStack(spacing: 20) {
                tokenField("providers.models.context", $draft.context, help: "models.help.context")
                tokenField("providers.models.maxOutput", $draft.maxOutput, help: "models.help.output")
            }
            Divider()
            HStack(spacing: 6) {
                Text("models.inputs.title").fontWeight(.medium)
                ParameterHelp("models.help.inputs")
                Spacer()
                Label("models.inputs.text", systemImage: "lock.fill")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
                Toggle("providers.models.image", isOn: $draft.image)
                    .toggleStyle(.switch).controlSize(.small).padding(.leading, 8)
            }
        }
        ModelFormGroup {
            HStack {
                Toggle("providers.models.thinking", isOn: $draft.thinking)
                    .toggleStyle(.switch).controlSize(.small)
                Spacer()
                if draft.thinking {
                    Menu {
                        ForEach(Self.levels.filter { !draft.levels.contains($0) }, id: \.self) { level in
                            Button(VeilLabels.effort(level)) {
                                draft.levels.insert(level)
                                focusedLevel = level
                            }
                        }
                    } label: {
                        Label("providers.models.addLevel", systemImage: "plus")
                    }
                    .fixedSize()
                    .disabled(draft.levels.count == Self.levels.count)
                }
            }
            if draft.thinking { levelTable($draft) }
        }
    }

    private func tokenField(_ title: LocalizedStringKey, _ text: Binding<String>, help: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(title).fontWeight(.medium)
                ParameterHelp(help)
            }
            HStack {
                TextField("providers.models.tokensHint", text: text).textFieldStyle(.roundedBorder)
                Text("providers.models.tokens").foregroundStyle(.secondary)
            }
        }
    }

    private func field(_ values: Binding<[String: String]>, _ level: String) -> Binding<String> {
        Binding(get: { values.wrappedValue[level] ?? "" },
                set: { values.wrappedValue[level] = $0.isEmpty ? nil : $0 })
    }

    private func levelTable(_ draft: Binding<Draft>) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            GridRow {
                Text("providers.models.level")
                Text("providers.models.levelName")
                Text("providers.models.value")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(draft.wrappedValue.offered, id: \.self) { level in
                GridRow {
                    Text(verbatim: VeilLabels.effort(level)).fixedSize()
                    TextField(VeilLabels.effort(level), text: field(draft.names, level))
                        .focused($focusedLevel, equals: level)
                        .accessibilityLabel(Text("providers.models.levelName"))
                    TextField(level == "off" ? String(localized: "providers.models.offHint") : level,
                              text: field(draft.values, level))
                        .font(.system(size: 12, design: .monospaced))
                        .accessibilityLabel(Text("providers.models.value"))
                    Button {
                        draft.wrappedValue.levels.remove(level)
                        draft.wrappedValue.names[level] = nil
                        draft.wrappedValue.values[level] = nil
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("providers.models.removeLevel")
                    .accessibilityLabel(Text("providers.models.removeLevel"))
                }
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private func save() {
        guard canSave else { return }
        saving = true
        failure = nil
        let config = VPCustomModelProvider.with {
            if option.custom.supportsModelSettingsTarget {
                $0.modelSettingsTarget = draft.id
            } else {
                // Legacy hosts replace the whole list, even for a one-model edit.
                $0.models = option.custom.models.filter { $0.id != draft.id }
            }
            if let overrideSettings { $0.models.append(overrideSettings) }
        }
        Task {
            defer { saving = false }
            do {
                try await scope.save(host, id: option.id, config: config, modelsOnly: true)
                dismiss()
            } catch let error as VPRemoteError {
                switch error.error.args["field"] ?? error.error.args["reason"] {
                case "model_settings": failure = String(localized: "providers.models.invalid")
                case "models_config": failure = String(localized: "providers.custom.badConfig")
                default: failure = ErrorText.describe(error.error)
                }
            } catch {
                failure = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}

private struct ParameterHelp: View {
    let message: LocalizedStringKey
    @State private var showing = false

    init(_ message: LocalizedStringKey) { self.message = message }

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(message))
        .help(Text(message))
        .popover(isPresented: $showing) {
            Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                .frame(width: 246, alignment: .leading).padding(12)
        }
    }
}
