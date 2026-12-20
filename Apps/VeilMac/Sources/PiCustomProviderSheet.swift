import SwiftUI
import VeilProtocol
import VeilUI

/// Discovery runs on explicit save, never while the user is typing an endpoint.
struct PiCustomProviderSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    let option: VPModelProviderOption
    @State private var slug: String
    @State private var baseURL: String
    @State private var api: String
    @State private var key = ""
    @State private var manualIDs: String
    @State private var automatic: Bool
    @State private var saving = false
    @State private var failure: String?

    init(provider: VPProviderInstance, option: VPModelProviderOption) {
        self.provider = provider
        self.option = option
        _slug = State(initialValue: String(option.id.dropFirst("veil-".count)))
        _baseURL = State(initialValue: option.custom.baseURL)
        _automatic = State(initialValue: !option.custom.manualOnly)
        _api = State(initialValue: option.hasCustom ? option.custom.api : "openai-completions")
        _manualIDs = State(initialValue: option.custom.manualModelIds.joined(separator: ", "))
    }

    private var modelIDs: [String] {
        manualIDs.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace }).map(String.init)
    }

    private var canSave: Bool {
        !saving && host.connection == .connected && !slug.isEmpty &&
            !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (automatic || !modelIDs.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AgentTile(provider.driver, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("providers.custom.title").font(.title3.weight(.semibold))
                    Text(verbatim: VeilLabels.instance(provider)).foregroundStyle(.secondary)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("providers.custom.id")
                    HStack(spacing: 4) {
                        Text("providers.custom.prefix").foregroundStyle(.secondary)
                        TextField("providers.custom.slug", text: $slug)
                            .disabled(option.hasCustom)
                    }
                }
                GridRow {
                    Text("providers.custom.url")
                    TextField(String(localized: "providers.custom.urlExample"), text: $baseURL)
                        .frame(minWidth: 338, maxWidth: .infinity)
                }
                GridRow {
                    Text("providers.custom.api")
                    Picker("providers.custom.api", selection: $api) {
                        Text("providers.custom.completions").tag("openai-completions")
                        Text("providers.custom.responses").tag("openai-responses")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    Text("providers.custom.key")
                    SecureField(option.apiKeyEnvVar.isEmpty ? String(localized: "providers.custom.keyHint")
                                                            : String(localized: "providers.custom.keySaved"), text: $key)
                }
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    Toggle("providers.custom.auto", isOn: $automatic)
                }
                GridRow {
                    Text("providers.custom.ids")
                    TextField("providers.custom.idHint", text: $manualIDs, axis: .vertical)
                        .lineLimit(1...4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textFieldStyle(.roundedBorder)
            .disabled(saving)

            Label("providers.custom.help", systemImage: "lock.shield")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure {
                Text(verbatim: failure).font(.callout).foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if saving {
                    ProgressView().controlSize(.small)
                    Text("providers.custom.saving").foregroundStyle(.secondary)
                }
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button {
                    save()
                } label: {
                    if automatic { Text("providers.custom.fetch") }
                    else { Text("providers.custom.manual") }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(width: 510)
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        guard canSave else { return }
        saving = true
        failure = nil
        let config = VPCustomModelProvider.with {
            $0.baseURL = baseURL
            $0.api = api
            $0.manualModelIds = modelIDs
            $0.manualOnly = !automatic
            // Per-model capabilities are edited in the model settings sheet.
            $0.models = option.custom.models
        }
        Task {
            defer { saving = false }
            do {
                _ = try await host.setProviderAPIKey(instance: provider.id, apiKey: key, modelProvider: "veil-" + slug,
                                                     custom: config, editingCustom: option.hasCustom)
                key = ""
                dismiss()
            } catch let error as VPRemoteError {
                switch error.error.args["field"] ?? error.error.args["reason"] {
                case "base_url": failure = String(localized: "providers.custom.badURL")
                case "model_provider": failure = String(localized: "providers.custom.badID")
                case "api_key", "auth": failure = String(localized: "providers.custom.badKey")
                case "manual_models": failure = String(localized: "providers.custom.badModels")
                case "models_config": failure = String(localized: "providers.custom.badConfig")
                case "network", "catalog", "empty": failure = String(localized: "providers.custom.fetchFailed")
                default: failure = ErrorText.describe(error.error)
                }
            } catch {
                failure = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}
