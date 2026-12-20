import SwiftUI
import VeilProtocol
import VeilUI

enum ModelProviderScope {
    case instance(VPProviderInstance)
    case shared(revision: UInt64)

    @MainActor
    func save(_ host: HostStore, id: String, config: VPCustomModelProvider, key: String = "",
              editing: Bool = true, modelsOnly: Bool = false) async throws {
        switch self {
        case .instance(let provider):
            _ = try await host.setProviderAPIKey(instance: provider.id, apiKey: key, modelProvider: id,
                                                custom: config, editingCustom: editing, modelSettingsOnly: modelsOnly)
        case .shared(let revision):
            try await host.changeSharedProvider(modelsOnly ? .models : (editing ? .edit : .create),
                                                id: id, revision: revision, custom: config, key: key)
        }
    }
}

/// Discovery runs on explicit save, never while the user is typing an endpoint.
struct PiCustomProviderSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let scope: ModelProviderScope
    let option: VPModelProviderOption
    @State private var slug: String
    @State private var baseURL: String
    @State private var api: String
    @State private var key = ""
    @State private var manualIDs: String
    @State private var automatic: Bool
    @State private var supplement: Bool
    @State private var saving = false
    @State private var failure: String?

    init(scope: ModelProviderScope, option: VPModelProviderOption) {
        self.scope = scope
        self.option = option
        _slug = State(initialValue: String(option.id.dropFirst("veil-".count)))
        _baseURL = State(initialValue: option.custom.baseURL)
        _supplement = State(initialValue: !option.custom.manualModelIds.isEmpty)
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
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                CustomProviderIcon(size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.hasCustom ? "models.connection.edit" : "providers.custom.add")
                        .font(.title3.weight(.semibold))
                    HStack(spacing: 6) {
                        Text("providers.custom.title")
                        switch scope {
                        case .instance(let provider): Text(verbatim: VeilLabels.instance(provider))
                        case .shared: Text("models.shared.badge")
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            ModelFormGroup {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                    GridRow {
                        Text("providers.custom.id")
                        if option.hasCustom {
                            Text(verbatim: option.id).fontWeight(.medium).textSelection(.enabled)
                        } else {
                            HStack(spacing: 4) {
                                Text("providers.custom.prefix").foregroundStyle(.secondary)
                                TextField("providers.custom.slug", text: $slug)
                            }
                        }
                    }
                    GridRow {
                        Text("providers.custom.url")
                        TextField(String(localized: "providers.custom.urlExample"), text: $baseURL)
                    }
                    GridRow {
                        Text("providers.custom.key")
                        SecureField(option.apiKeyEnvVar.isEmpty ? String(localized: "providers.custom.keyHint")
                                    : String(localized: "providers.custom.keySaved"), text: $key)
                    }
                    GridRow {
                        Text("providers.custom.api")
                        Picker("providers.custom.api", selection: $api) {
                            Text("providers.custom.completions").tag("openai-completions")
                            Text("providers.custom.responses").tag("openai-responses")
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(maxWidth: .infinity)
                    }
                }
                .controlSize(.large)
                .textFieldStyle(.roundedBorder)
            }
            .disabled(saving)
            ModelFormGroup {
                HStack {
                    Label("models.connection.catalog", systemImage: "list.bullet")
                        .fontWeight(.medium)
                    Spacer()
                    Toggle("providers.custom.auto", isOn: $automatic)
                        .toggleStyle(.switch).controlSize(.small)
                }
                if automatic {
                    DisclosureGroup("models.connection.supplement", isExpanded: $supplement) {
                        manualField.padding(.top, 6)
                    }
                } else {
                    manualField
                }
            }
            .disabled(saving)
            Label("providers.custom.help", systemImage: "lock.shield")
                .font(.callout).foregroundStyle(.secondary)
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
        .frame(width: 556)
        .interactiveDismissDisabled(saving)
    }

    private var manualField: some View {
        TextField("providers.custom.idHint", text: $manualIDs, axis: .vertical)
            .textFieldStyle(.roundedBorder).lineLimit(2...5)
            .accessibilityLabel(Text("providers.custom.ids"))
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
            if !option.custom.supportsModelSettingsTarget { $0.models = option.custom.models }
        }
        Task {
            defer { saving = false }
            do {
                try await scope.save(host, id: "veil-" + slug, config: config, key: key, editing: option.hasCustom)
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

struct ModelFormGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(VeilTheme.border))
    }
}

struct CustomProviderIcon: View {
    let size: CGFloat

    var body: some View {
        Image("CustomProvider")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct ModelFormIcon: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(VeilTheme.accent)
            .frame(width: 40, height: 40)
            .background(VeilTheme.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 11))
    }
}
