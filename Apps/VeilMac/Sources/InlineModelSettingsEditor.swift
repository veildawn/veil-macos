import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct InlineModelSettingsEditor: View {
    @Environment(HostStore.self) private var host
    let scope: ModelProviderScope
    let option: VPModelProviderOption
    let modelID: String
    let onSaved: () -> Void

    @State private var draft: ModelSettingsDraft
    @State private var saving = false
    @State private var failure: String?
    @State private var showingAdvanced = false

    private static let contextPresets: [Int64] = [0, 65_536, 131_072, 200_000, 400_000, 1_000_000]
    private static let outputPresets: [Int64] = [0, 8_192, 16_384, 32_768, 65_536, 128_000, 393_216]

    init(scope: ModelProviderScope, option: VPModelProviderOption, modelID: String, onSaved: @escaping () -> Void) {
        self.scope = scope
        self.option = option
        self.modelID = modelID
        self.onSaved = onSaved
        let model = ModelCapabilities(id: modelID, custom: option.custom)
        _draft = State(initialValue: ModelSettingsDraft(model))
    }

    var body: some View {
        let review = draft.review
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("models.parameters.open")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                if let preset = draft.model.preset {
                    Text("providers.models.preset \(preset.source)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(VeilTheme.background, in: Capsule())
                        .overlay(Capsule().strokeBorder(VeilTheme.border.opacity(0.75)))
                }
                Spacer(minLength: 4)
                if review.canRestore {
                    Button("providers.models.restore") {
                        draft.restore()
                        failure = nil
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11.5))
                    .disabled(saving)
                }
                Button("models.parameters.advanced") {
                    showingAdvanced = true
                }
                .buttonStyle(.link)
                .font(.system(size: 11.5))
                .disabled(saving)
            }

            HStack(spacing: 14) {
                tokenControl(title: "providers.models.context", text: $draft.context, presets: Self.contextPresets)
                tokenControl(title: "providers.models.maxOutput", text: $draft.maxOutput, presets: Self.outputPresets)
            }

            HStack(spacing: 14) {
                HStack(spacing: 7) {
                    Text("models.inputs.title")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Label("models.inputs.text", systemImage: "lock.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(VeilTheme.background, in: Capsule())
                        .overlay(Capsule().strokeBorder(VeilTheme.border.opacity(0.75)))
                    Toggle("providers.models.image", isOn: $draft.image)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(.system(size: 12))
                }
                Spacer(minLength: 8)
                Toggle("providers.models.thinking", isOn: $draft.thinking)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 12, weight: .medium))
            }

            if draft.thinking {
                HStack(spacing: 6) {
                    Text("providers.models.levels")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize()
                    ForEach(VPCustomModelSettings.agentLevels, id: \.self) { level in
                        let enabled = draft.levels.contains { $0.id == level }
                        Button {
                            toggleLevel(level)
                        } label: {
                            Text(verbatim: VeilLabels.effort(level))
                                .font(.system(size: 11, weight: enabled ? .semibold : .regular))
                                .foregroundStyle(enabled ? VeilTheme.accent : VeilTheme.secondaryText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(
                                    enabled ? VeilTheme.accent.opacity(0.13) : VeilTheme.background,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(enabled ? VeilTheme.accent.opacity(0.45) : VeilTheme.border)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                }
            }

            if let failure {
                Text(verbatim: failure)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.danger)
            } else if review.issue == .invalidLevels {
                Text("providers.models.invalidLevels")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.danger)
            } else if review.issue != nil {
                Text("providers.models.invalid")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.danger)
            }

            if review.change != nil || saving {
                HStack(spacing: 8) {
                    if saving { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("action.cancel") {
                        draft = ModelSettingsDraft(draft.model)
                        failure = nil
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(saving)
                    Button("action.save") {
                        save(review.change)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(saving || host.connection != .connected || review.change == nil)
                }
            }
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.85)))
        .disabled(saving)
        .sheet(isPresented: $showingAdvanced) {
            CustomModelSettingsSheet(scope: scope, option: option, modelID: modelID)
                .environment(host)
        }
    }

    private func tokenControl(title: LocalizedStringKey, text: Binding<String>, presets: [Int64]) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize()
            HStack(spacing: 2) {
                TextField("providers.models.tokensHint", text: text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12).monospacedDigit())
                    .frame(width: 72)
                Menu {
                    ForEach(presets, id: \.self) { value in
                        Button(value == 0 ? String(localized: "providers.models.tokensHint") : TokenFormat.compact(UInt64(value))) {
                            text.wrappedValue = value == 0 ? "" : String(value)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .frame(width: 16, height: 18)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private func toggleLevel(_ id: String) {
        if draft.levels.contains(where: { $0.id == id }) {
            let remaining = draft.levels.filter { $0.id != id }
            if remaining.contains(where: { $0.id != "off" }) {
                draft.levels = remaining
            }
        } else {
            draft.addLevel(id)
        }
    }

    private func save(_ change: ModelSettingsDraft.Change?) {
        guard !saving, host.connection == .connected, let change else { return }
        let config = change.configuration(for: option.custom)
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await scope.save(host, id: option.id, config: config, modelsOnly: true)
                onSaved()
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
