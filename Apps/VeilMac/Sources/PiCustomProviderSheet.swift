import SwiftUI
import VeilClientRuntime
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

struct PiCustomProviderSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let scope: ModelProviderScope
    let option: VPModelProviderOption
    @State private var slug: String
    @State private var displayName: String
    @State private var baseURL: String
    @State private var skipCertificateVerification: Bool
    @State private var api: String
    @State private var key = ""
    @State private var catalog: ProviderCatalogDraft
    @State private var filter = ""
    @State private var manualIDs = ""
    @State private var adding = false
    @State private var editor: ModelCapabilities?
    @State private var preview: Task<Void, Never>?
    @State private var saving = false
    @State private var failure: String?
    @State private var connectionChanged = false

    init(scope: ModelProviderScope, option: VPModelProviderOption, savedIDs: [String] = []) {
        self.scope = scope
        self.option = option
        _slug = State(initialValue: String(option.id.dropFirst(VPCustomModelProvider.idPrefix.count)))
        _displayName = State(initialValue: option.hasCustom
            ? VPCustomModelProvider.resolvedDisplayName(option.custom.displayName, id: option.id)
            : "")
        _baseURL = State(initialValue: option.custom.baseURL)
        _skipCertificateVerification = State(initialValue: option.custom.skipCertificateVerification)
        _api = State(initialValue: option.hasCustom ? option.custom.api : "openai-completions")
        var ids = savedIDs
        if option.hasCustom, case .instance(let provider) = scope {
            ids = provider.models.filter { $0.providerID == option.id }
                .compactMap { VPModelInfo.upstreamID($0.id, provider: option.id) }
        }
        _catalog = State(initialValue: ProviderCatalogDraft(custom: option.custom, savedIDs: ids))
    }

    private var trimmedURL: String { baseURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedName: String { displayName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameInvalid: Bool { !trimmedName.isEmpty && !VPCustomModelProvider.validDisplayName(trimmedName) }
    private var resolvedProviderID: String { option.hasCustom ? option.id : VPCustomModelProvider.idPrefix + slug }
    private var namePlaceholder: String {
        let trimmedSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard option.hasCustom || !trimmedSlug.isEmpty else {
            return String(localized: "providers.custom.nameHint")
        }
        return VPCustomModelProvider.defaultDisplayName(for: option.hasCustom ? option.id : VPCustomModelProvider.idPrefix + trimmedSlug)
    }

    private var endpointScheme: String? {
        guard let parts = URLComponents(string: trimmedURL),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty else { return nil }
        return scheme
    }

    private var busy: Bool { saving || preview != nil }
    private var canFetch: Bool {
        !busy && host.connection == .connected && !slug.isEmpty && endpointScheme != nil
    }
    private var canSave: Bool { canFetch && !nameInvalid && !catalog.selected.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                CustomProviderIcon(size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.hasCustom ? "models.connection.edit" : "providers.custom.add")
                        .font(.title3.weight(.semibold))
                    Text("providers.custom.title").foregroundStyle(.secondary)
                }
                Spacer()
                Group {
                    switch scope {
                    case .instance(let provider): Text(verbatim: VeilLabels.instance(provider))
                    case .shared: Text("models.shared.badge")
                    }
                }
                .lineLimit(1).foregroundStyle(.secondary)
            }
            connection
                .disabled(busy)
                .onChange(of: baseURL) {
                    skipCertificateVerification = false
                    connectionDidChange()
                }
                .onChange(of: skipCertificateVerification) { connectionDidChange() }
                .onChange(of: key) { connectionDidChange() }
            Divider()
            modelSection
            if let failure {
                Text(verbatim: failure).font(.callout).foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if connectionChanged {
                Text("providers.custom.changed").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving {
                    ProgressView().controlSize(.small)
                    Text("providers.custom.saving").foregroundStyle(.secondary)
                } else {
                    Label("providers.custom.help", systemImage: "lock.shield")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("action.save") { save() }
                    .keyboardShortcut(catalog.ids.isEmpty ? nil : .defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(width: 608)
        .interactiveDismissDisabled(saving)
        .onDisappear { preview?.cancel() }
        .sheet(item: $editor) { item in
            let id = resolvedProviderID
            let name = VPCustomModelProvider.resolvedDisplayName(trimmedName, id: id)
            CustomModelSettingsSheet(scope: scope, providerID: id, providerName: name, model: item) { change in
                catalog.apply(change)
            }
        }
    }

    private var connection: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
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
                Text("providers.custom.name")
                TextField(namePlaceholder, text: $displayName)
            }
            if nameInvalid {
                GridRow {
                    Color.clear.frame(width: 0, height: 0)
                    Text("providers.custom.badName")
                        .font(.callout).foregroundStyle(VeilTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            GridRow {
                Text("providers.custom.url")
                TextField(String(localized: "providers.custom.urlExample"), text: $baseURL)
            }
            if let scheme = endpointScheme {
                GridRow {
                    Color.clear.frame(width: 0, height: 0)
                    VStack(alignment: .leading, spacing: 4) {
                        if scheme == "https" {
                            Toggle("providers.custom.skipCertificateVerification", isOn: $skipCertificateVerification)
                                .toggleStyle(.checkbox)
                                .controlSize(.regular)
                        }
                        if scheme == "http" || skipCertificateVerification {
                            Label(scheme == "http" ? "providers.custom.httpWarning" : "providers.custom.certificateWarning",
                                  systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } else if !trimmedURL.isEmpty {
                GridRow {
                    Color.clear.frame(width: 0, height: 0)
                    Text("providers.custom.urlHostHint")
                        .font(.callout).foregroundStyle(VeilTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .controlSize(.large)
        .textFieldStyle(.roundedBorder)
    }

    private var visible: [String] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? catalog.ids : catalog.ids.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("models.connection.catalog").font(.headline)
                if !catalog.ids.isEmpty {
                    Text("providers.custom.selected \(catalog.selected.count) \(catalog.ids.count)")
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                if preview != nil { ProgressView().controlSize(.small) }
                Button { adding = true } label: {
                    Label("providers.custom.manual", systemImage: "plus")
                }
                .popover(isPresented: $adding) { manualEntry }
                Button { load() } label: {
                    if catalog.ids.isEmpty {
                        Label("providers.custom.fetch", systemImage: "arrow.down.circle")
                    } else {
                        Label("providers.custom.refresh", systemImage: "arrow.clockwise")
                    }
                }
                .keyboardShortcut(catalog.ids.isEmpty ? .defaultAction : nil)
                .disabled(!canFetch)
            }
            if catalog.ids.isEmpty {
                Text("providers.custom.intro")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                modelList
            }
        }
        .disabled(busy || host.connection != .connected)
    }

    private var parsedIDs: [String] {
        manualIDs.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace }).map(String.init)
    }

    private var manualEntry: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("providers.custom.ids").font(.headline)
            TextField("providers.custom.idHint", text: $manualIDs, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2...5)
            HStack {
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { adding = false }
                    .keyboardShortcut(.cancelAction)
                Button("providers.custom.manual") {
                    adding = false
                    load(manual: parsedIDs)
                }
                .disabled(parsedIDs.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 330).padding(16)
    }

    private var modelList: some View {
        let rows = visible
        let allSelected = !rows.isEmpty && rows.allSatisfy(catalog.isSelected)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(allSelected ? "providers.custom.clearSelection" : "providers.custom.selectAll") {
                    catalog.select(rows, enabled: !allSelected)
                }
                .buttonStyle(.link).disabled(rows.isEmpty)
                Text("providers.custom.matched \(catalog.presetCount)")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                TextField("providers.models.filter", text: $filter)
                    .textFieldStyle(.roundedBorder).frame(width: 180)
            }
            .padding(.horizontal, 12).frame(height: 38)
            .background(VeilTheme.surface)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if rows.isEmpty {
                        Text("providers.panel.no_matches").foregroundStyle(.secondary).padding()
                    }
                    ForEach(rows, id: \.self) { id in
                        modelRow(id)
                        if id != rows.last { Divider().padding(.leading, 38) }
                    }
                }
            }
            .frame(height: CGFloat(min(5, catalog.ids.count)) * 40)
        }
        .background(VeilTheme.background)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(VeilTheme.border))
    }

    private func modelRow(_ id: String) -> some View {
        let selected = catalog.isSelected(id)
        let model = catalog.capabilities(for: id)
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { catalog.isSelected(id) }, set: { catalog.select([id], enabled: $0) })) {
                Text(verbatim: id).lineLimit(1).truncationMode(.middle).help(id)
            }
            .toggleStyle(.checkbox)
            Spacer(minLength: 4)
            if model.effective == nil {
                Text("providers.models.tokensHint").font(.caption).foregroundStyle(.secondary)
            } else {
                ModelCapabilitiesSummary(model: model)
            }
            Button { editor = model } label: {
                Label("models.parameters.open", systemImage: "slider.horizontal.3")
            }
            .fixedSize().disabled(!selected)
        }
        .padding(.horizontal, 12).frame(height: 39)
    }

    private func connectionDidChange() {
        failure = nil
        connectionChanged = !catalog.ids.isEmpty
    }

    private func load(manual: [String] = []) {
        guard !busy, canFetch || !manual.isEmpty else { return }
        failure = nil
        let request = VPProviderCatalogPreviewRequest.with {
            if manual.isEmpty {
                if case .instance(let provider) = scope { $0.instanceID = provider.id }
                $0.id = "veil-" + slug
                $0.editing = option.hasCustom
                $0.baseURL = baseURL
                $0.skipCertificateVerification = skipCertificateVerification
                $0.apiKey = key
            } else {
                $0.manualIds = manual
            }
        }
        preview = Task {
            defer { preview = nil }
            do {
                let result = try await host.request(.providerCatalogPreview, request)
                guard !Task.isCancelled else { return }
                catalog.apply(result, adding: !manual.isEmpty)
                if manual.isEmpty { connectionChanged = false }
                else { manualIDs = "" }
                filter = ""
            } catch {
                if !Task.isCancelled { showError(error) }
            }
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        failure = nil
        var config = catalog.configuration(baseURL: baseURL, api: api)
        config.displayName = trimmedName
        config.skipCertificateVerification = skipCertificateVerification
        Task {
            defer { saving = false }
            do {
                try await scope.save(host, id: "veil-" + slug, config: config, key: key, editing: option.hasCustom)
                key = ""
                dismiss()
            } catch {
                showError(error)
            }
        }
    }

    private func showError(_ error: Error) {
        guard let error = error as? VPRemoteError else {
            failure = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            return
        }
        switch error.error.args["field"] ?? error.error.args["reason"] {
        case "base_url": failure = String(localized: "providers.custom.badURL")
        case "model_provider": failure = String(localized: "providers.custom.badID")
        case "display_name": failure = String(localized: "providers.custom.badName")
        case "api_key", "auth": failure = String(localized: "providers.custom.badKey")
        case "manual_models": failure = String(localized: "providers.custom.badModels")
        case "model_settings": failure = String(localized: "providers.models.invalid")
        case "models_config": failure = String(localized: "providers.custom.badConfig")
        case "network", "catalog", "empty": failure = String(localized: "providers.custom.fetchFailed")
        default: failure = ErrorText.describe(error.error)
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
