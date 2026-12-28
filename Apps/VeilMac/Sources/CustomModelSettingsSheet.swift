import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Capabilities are the user's declarations about an endpoint. Saving
/// rewrites the agent's model entries without contacting the endpoint.
struct CustomModelSettingsSheet: View {
    private enum Destination {
        case provider(VPCustomModelProvider)
        case catalog((ModelSettingsDraft.Change?, String?) -> Void)

        var action: LocalizedStringKey {
            switch self {
            case .provider: "action.save"
            case .catalog: "action.done"
            }
        }
    }

    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    private let scope: ModelProviderScope
    private let providerID: String
    private let providerName: String
    private let destination: Destination
    @State private var draft: ModelSettingsDraft
    private var apis: [String] = []
    private var originalAPI = ""
    @State private var selectedAPI = ""
    @FocusState private var focusedLevel: String?
    @State private var saving = false
    @State private var failure: String?

    init(scope: ModelProviderScope, option: VPModelProviderOption, modelID: String) {
        self.scope = scope
        providerID = option.id
        providerName = option.resolvedDisplayName
        destination = .provider(option.custom)
        let model = ModelCapabilities(id: modelID, custom: option.custom)
        _draft = State(initialValue: ModelSettingsDraft(model))
    }

    init(scope: ModelProviderScope, providerID: String, providerName: String? = nil, model: ModelCapabilities,
         apis: [String], pinnedAPI: String?, onApply: @escaping (ModelSettingsDraft.Change?, String?) -> Void) {
        self.scope = scope
        self.providerID = providerID
        self.providerName = VPCustomModelProvider.resolvedDisplayName(providerName, id: providerID)
        destination = .catalog(onApply)
        self.apis = apis
        originalAPI = pinnedAPI ?? ""
        _selectedAPI = State(initialValue: originalAPI)
        _draft = State(initialValue: ModelSettingsDraft(model))
    }

    var body: some View {
        let review = draft.review
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ModelFormIcon(symbol: SettingsCategory.models.icon)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: draft.model.id).font(.title3.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle).help(draft.model.id).textSelection(.enabled)
                    HStack(spacing: 6) {
                        Text(verbatim: providerName).help(providerID)
                        if case .shared = scope { Text("models.shared.badge") }
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if let preset = draft.model.preset {
                    VStack(alignment: .trailing, spacing: 2) {
                        Button("providers.models.restore") {
                            draft.restore()
                            failure = nil
                        }
                        .buttonStyle(.link)
                        .disabled(saving || !review.canRestore)
                        Text("providers.models.preset \(preset.source)").font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
            }
            editor.disabled(saving)
            Group {
                if let failure {
                    Text(verbatim: failure).foregroundStyle(VeilTheme.danger)
                } else if review.issue == .invalidLevels {
                    Text("providers.models.invalidLevels").foregroundStyle(VeilTheme.danger)
                } else if review.issue != nil {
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
                Button(destination.action) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || host.connection != .connected || review.issue != nil ||
                              (review.change == nil && selectedAPI == originalAPI))
            }
        }
        .padding(22)
        .frame(width: 556)
        .interactiveDismissDisabled(saving)
    }

    @ViewBuilder private var editor: some View {
        ModelFormGroup {
            if !apis.isEmpty {
                Picker("providers.routing.title", selection: $selectedAPI) {
                    Text("providers.routing.auto").tag("")
                    ForEach(apis, id: \.self) { api in
                        Text(VPCustomModelProvider.title(for: api)).tag(api)
                    }
                }
                .help("providers.routing.help")
                Divider()
            }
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
                        ForEach(draft.availableLevels, id: \.self) { level in
                            Button(VeilLabels.effort(level)) {
                                draft.addLevel(level)
                                focusedLevel = level
                            }
                        }
                    } label: {
                        Label("providers.models.addLevel", systemImage: "plus")
                    }
                    .fixedSize()
                    .disabled(draft.availableLevels.isEmpty)
                }
            }
            if draft.thinking { levelTable }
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

    private var levelTable: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            GridRow {
                Text("providers.models.level")
                Text("providers.models.levelName")
                Text("providers.models.value")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach($draft.levels) { $level in
                GridRow {
                    Text(verbatim: VeilLabels.effort(level.id)).fixedSize()
                    TextField(VeilLabels.effort(level.id), text: $level.name)
                        .focused($focusedLevel, equals: level.id)
                        .accessibilityLabel(Text("providers.models.levelName"))
                    TextField(level.id == "off" ? String(localized: "providers.models.offHint") : level.id,
                              text: $level.value)
                        .font(.system(size: 12, design: .monospaced))
                        .accessibilityLabel(Text("providers.models.value"))
                    Button {
                        let id = level.id
                        draft.levels.removeAll { $0.id == id }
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
        guard !saving, host.connection == .connected, draft.review.issue == nil else { return }
        let config: VPCustomModelProvider
        switch destination {
        case .catalog(let apply):
            apply(draft.review.change, selectedAPI.isEmpty ? nil : selectedAPI)
            dismiss()
            return
        case .provider(let custom):
            guard let change = draft.review.change else { return }
            config = change.configuration(for: custom)
        }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await scope.save(host, id: providerID, config: config, modelsOnly: true)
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
