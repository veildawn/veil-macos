import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension VPCapabilities {
    var bindingHint: LocalizedStringKey {
        bindingAPI == VPCustomModelProvider.messagesAPI ? "models.anthropic.verify" : "models.codex.responses"
    }
}

extension ModelProviderPreset {
    var apiTitle: LocalizedStringKey { VPCustomModelProvider.title(for: api) }
}

extension VPCustomModelProvider {
    var apiTitle: LocalizedStringKey { Self.title(for: api) }

    static func title(for api: String) -> LocalizedStringKey {
        switch api {
        case Self.messagesAPI: "providers.custom.messages"
        case "openai-responses": "providers.custom.responses"
        default: "providers.custom.completions"
        }
    }
}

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

struct SharedProviderEditor: Identifiable, View {
    let id = UUID()
    let entry: VPSharedModelProvider
    let revision: UInt64

    var body: some View {
        PiCustomProviderSheet(scope: .shared(revision: revision), option: entry.option,
                              savedIDs: entry.modelIds, apiKeyMissing: entry.apiKeyMissing)
    }
}

struct PiCustomProviderSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let scope: ModelProviderScope
    let option: VPModelProviderOption
    let apiKeyMissing: Bool
    let requiredAPI: String?
    @State private var bearer: Bool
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
    @State private var presetTag: String
    @State private var catalogFetched = false
    @State private var fetchGeneration = 0

    init(scope: ModelProviderScope, option: VPModelProviderOption, savedIDs: [String] = [],
         initialPreset: String? = nil, apiKeyMissing: Bool = false, requiredAPI: String? = nil) {
        self.scope = scope
        self.option = option
        self.apiKeyMissing = apiKeyMissing
        self.requiredAPI = requiredAPI
        _bearer = State(initialValue: option.custom.anthropicBearer)
        let preferred = requiredAPI.flatMap { api in ModelProviderPreset.all.first { $0.api == api }?.slug }
        _presetTag = State(initialValue: initialPreset ?? preferred ?? (option.hasCustom
            ? ModelProviderPreset.customTag : ModelProviderPreset.defaultPreset.slug))
        _slug = State(initialValue: String(option.id.dropFirst(VPCustomModelProvider.idPrefix.count)))
        _displayName = State(initialValue: option.hasCustom
            ? VPCustomModelProvider.resolvedDisplayName(option.custom.displayName, id: option.id)
            : "")
        _baseURL = State(initialValue: option.custom.baseURL)
        _skipCertificateVerification = State(initialValue: option.custom.skipCertificateVerification)
        _api = State(initialValue: requiredAPI ?? (option.hasCustom ? option.custom.api : "openai-completions"))
        var ids = savedIDs
        if option.hasCustom, case .instance(let provider) = scope {
            ids = provider.models.filter { $0.providerID == option.id }
                .compactMap { VPModelInfo.upstreamID($0.id, provider: option.id) }
        }
        _catalog = State(initialValue: ProviderCatalogDraft(custom: option.custom, savedIDs: ids))
    }

    private var currentPreset: ModelProviderPreset? {
        ModelProviderPreset.all.first { $0.slug == presetTag }
    }
    private var isPreset: Bool {
        !option.hasCustom && presetTag != ModelProviderPreset.customTag
    }
    private var existingProviderIDs: Set<String> {
        var ids = Set(host.agentLibrary.catalog.sharedProviders.map(\.option.id))
        if case .instance(let provider) = scope {
            ids.formUnion(provider.capabilities.modelProviders.map(\.id))
        }
        return ids
    }
    private var effectiveSlug: String {
        guard isPreset, let preset = currentPreset else {
            return slug.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let taken = existingProviderIDs
        if !taken.contains(VPCustomModelProvider.idPrefix + preset.slug) { return preset.slug }
        var index = 2
        while taken.contains(VPCustomModelProvider.idPrefix + "\(preset.slug)-\(index)") { index += 1 }
        return "\(preset.slug)-\(index)"
    }
    private var shared: Bool {
        if case .shared = scope { return true }
        return false
    }
    private var linked: Bool {
        shared && option.hasCustom && host.agentLibrary.catalog.sharedProviders.contains {
            $0.option.id == option.id && !$0.instanceIds.isEmpty
        }
    }
    private var messages: Bool { effectiveAPI == VPCustomModelProvider.messagesAPI }
    private var protocolVariants: [ModelProviderPreset] {
        guard requiredAPI == nil, let vendor = currentPreset?.vendor else { return [] }
        return ModelProviderPreset.all.filter { $0.vendor == vendor && (shared || $0.api != VPCustomModelProvider.messagesAPI) }
    }
    private var plans: [ModelProviderPreset] {
        guard let requiredAPI else { return ModelProviderPreset.codingPlans }
        return ModelProviderPreset.all.filter { $0.api == requiredAPI && $0.isCodingPlan }
    }
    private var standaloneMessages: [ModelProviderPreset] {
        guard shared else { return [] }
        if requiredAPI == nil { return ModelProviderPreset.messagesOnly }
        return ModelProviderPreset.messages.filter { $0.api == requiredAPI && !$0.isCodingPlan }
    }
    private var manualAllowed: Bool { !isPreset || messages || currentPreset?.isCodingPlan == true }

    private var vendorSelection: Binding<String> {
        Binding(get: {
            if protocolVariants.count > 1, let vendor = currentPreset?.vendor { return vendor }
            return presetTag
        }, set: { presetTag = $0 })
    }
    private var effectiveBearer: Bool { messages && (isPreset ? currentPreset?.anthropicBearer == true : bearer) }

    private var effectiveBaseURL: String { isPreset ? (currentPreset?.baseURL ?? baseURL) : baseURL }
    private var effectiveName: String {
        (isPreset ? (currentPreset?.name ?? "") : displayName).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var effectiveAPI: String { isPreset ? (currentPreset?.api ?? "openai-completions") : api }
    private var trimmedURL: String { effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedName: String { effectiveName }
    private var nameInvalid: Bool { !isPreset && !trimmedName.isEmpty && !VPCustomModelProvider.validDisplayName(trimmedName) }
    private var resolvedProviderID: String { option.hasCustom ? option.id : VPCustomModelProvider.idPrefix + effectiveSlug }
    private var namePlaceholder: String {
        let trimmedSlug = effectiveSlug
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
        let keyReady = !(isPreset || apiKeyMissing) || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return !busy && host.connection == .connected && !effectiveSlug.isEmpty && endpointScheme != nil && keyReady
    }
    private var canSave: Bool {
        canFetch && !nameInvalid && !catalog.selected.isEmpty
            && (manualAllowed || (catalogFetched && !connectionChanged))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ModelProviderIcon(id: isPreset ? (currentPreset?.providerID ?? resolvedProviderID) : resolvedProviderID, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.hasCustom ? "models.connection.edit" : "providers.custom.add")
                        .font(.title3.weight(.semibold))
                    Text(currentPreset?.isCodingPlan == true ? "providers.custom.plan.hint"
                         : messages ? "models.anthropic.hint" : "providers.custom.title")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
                .onChange(of: presetTag) { presetDidChange() }
                .onChange(of: baseURL) {
                    skipCertificateVerification = false
                    connectionDidChange()
                }
                .onChange(of: api) {
                    if messages { skipCertificateVerification = false }
                    connectionDidChange()
                }
                .onChange(of: bearer) { connectionDidChange() }
                .onChange(of: skipCertificateVerification) { connectionDidChange() }
                .onChange(of: key) { connectionDidChange() }
            Divider()
            modelSection
            if !key.isEmpty || !option.apiKeyEnvVar.isEmpty || messages || effectiveAPI == "openai-responses" {
                Text(effectiveAPI == "openai-responses" ? "providers.verify.responses" : "providers.verify.one")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let failure {
                Text(verbatim: failure).font(.callout).foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if connectionChanged {
                Text(!manualAllowed ? "providers.custom.refetchRequired" : "providers.custom.changed")
                    .font(.callout).foregroundStyle(.secondary)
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
            if !option.hasCustom {
                GridRow {
                    Text("providers.custom.preset")
                    Picker("providers.custom.preset", selection: vendorSelection) {
                        Section("providers.custom.preset.codingPlans") {
                            ForEach(plans) { preset in
                                Text(verbatim: preset.name).tag(preset.slug)
                            }
                        }
                        if !standaloneMessages.isEmpty {
                            Section("providers.custom.messages") {
                                ForEach(standaloneMessages) { preset in
                                    Text(verbatim: preset.name).tag(preset.slug)
                                }
                            }
                        }
                        if requiredAPI == nil {
                            Section("providers.custom.preset.modelAPIs") {
                                ForEach(ModelProviderPreset.modelAPIs) { preset in
                                    Text(verbatim: preset.name).tag(preset.slug)
                                }
                            }
                            Section("providers.custom.preset.platforms") {
                                ForEach(ModelProviderPreset.platforms) { preset in
                                    Text(verbatim: preset.name).tag(preset.slug)
                                }
                            }
                        }
                        Divider()
                        Text("providers.custom.preset.custom").tag(ModelProviderPreset.customTag)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if shared && !isPreset {
                    GridRow {
                        Color.clear.frame(width: 0, height: 0)
                        Button("providers.custom.importCLI", action: importCLI)
                            .help(Text("providers.custom.importHint"))
                    }
                }
            }
            GridRow {
                Text("providers.custom.id")
                if option.hasCustom || isPreset {
                    Text(verbatim: option.hasCustom ? option.id : resolvedProviderID).fontWeight(.medium).textSelection(.enabled)
                } else {
                    HStack(spacing: 4) {
                        Text("providers.custom.prefix").foregroundStyle(.secondary)
                        TextField("providers.custom.slug", text: $slug)
                    }
                }
            }
            GridRow {
                Text("providers.custom.name")
                if isPreset {
                    Text(verbatim: effectiveName).fontWeight(.medium)
                } else {
                    TextField(namePlaceholder, text: $displayName)
                }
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
                if isPreset {
                    Text(verbatim: trimmedURL).foregroundStyle(.secondary).textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                } else {
                    TextField(String(localized: "providers.custom.urlExample"), text: $baseURL)
                }
            }
            if !isPreset {
                if let scheme = endpointScheme {
                    GridRow {
                        Color.clear.frame(width: 0, height: 0)
                        VStack(alignment: .leading, spacing: 4) {
                            if scheme == "https" && !messages {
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
            }
            GridRow {
                Text("providers.custom.key")
                if isPreset || apiKeyMissing {
                    SecureField(String(localized: "providers.custom.keyPresetHint"), text: $key)
                } else {
                    SecureField(option.apiKeyEnvVar.isEmpty ? String(localized: "providers.custom.keyHint")
                                : String(localized: "providers.custom.keySaved"), text: $key)
                }
            }
            if protocolVariants.count > 1 {
                GridRow {
                    Text("providers.custom.api")
                    Picker("providers.custom.api", selection: $presetTag) {
                        ForEach(protocolVariants) { preset in
                            Text(preset.apiTitle).tag(preset.slug)
                        }
                    }.labelsHidden().pickerStyle(.segmented)
                }
            } else if let preset = currentPreset, requiredAPI != nil || messages {
                GridRow {
                    Text("providers.custom.api")
                    Text(preset.apiTitle).foregroundStyle(.secondary)
                }
            } else if !isPreset && requiredAPI == nil {
                GridRow {
                    Text("providers.custom.api")
                    Picker("providers.custom.api", selection: $api) {
                        Text("providers.custom.completions").tag("openai-completions")
                        Text("providers.custom.responses").tag("openai-responses")
                        if shared { Text("providers.custom.messages").tag(VPCustomModelProvider.messagesAPI) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .disabled(linked)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if messages {
                GridRow {
                    Text("models.anthropic.auth")
                    if isPreset {
                        Text(effectiveBearer ? "models.anthropic.bearer" : "models.anthropic.key")
                    } else {
                        Picker("models.anthropic.auth", selection: $bearer) {
                            Text("models.anthropic.key").tag(false)
                            Text("models.anthropic.bearer").tag(true)
                        }.labelsHidden().pickerStyle(.segmented)
                    }
                }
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
                if manualAllowed {
                    Button { adding = true } label: {
                        Label("providers.custom.manual", systemImage: "plus")
                    }
                    .popover(isPresented: $adding) { manualEntry }
                }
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

    private func importCLI() {
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.message = String(localized: "providers.custom.importHint")
        panel.directoryURL = .homeDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let limit = ProviderConnectionImport.byteLimit
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let bytes = info.fileSize, bytes <= limit else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let data = try file.read(upToCount: limit + 1),
                  let draft = ProviderConnectionImport(data: data, requiredAPI: requiredAPI) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            // Clear the previous key before changing the destination. Saving
            // still goes through the host's normal connection checks.
            presetDidChange()
            api = draft.api
            bearer = draft.bearer
            baseURL = draft.baseURL
            let stem = draft.api == VPCustomModelProvider.messagesAPI ? "claude-proxy" : "codex-proxy"
            var candidate = stem
            var index = 1
            let taken = existingProviderIDs
            while taken.contains(VPCustomModelProvider.idPrefix + candidate) {
                index += 1
                candidate = "\(stem)-\(index)"
            }
            slug = candidate
            displayName = ""
            if !draft.models.isEmpty { load(manual: draft.models) }
        } catch {
            failure = String(localized: "providers.custom.importFailed")
        }
    }

    private func presetDidChange() {
        key = ""
        manualIDs = ""
        skipCertificateVerification = false
        fetchGeneration += 1
        preview?.cancel()
        preview = nil
        failure = nil
        connectionChanged = false
        catalogFetched = false
        filter = ""
        adding = false
        catalog = ProviderCatalogDraft(custom: VPCustomModelProvider(), savedIDs: [])
    }

    private func connectionDidChange() {
        failure = nil
        connectionChanged = !catalog.ids.isEmpty
        if isPreset { catalogFetched = false }
    }

    private func load(manual: [String] = []) {
        guard !busy, canFetch || (!manual.isEmpty && manualAllowed) else { return }
        failure = nil
        fetchGeneration += 1
        let generation = fetchGeneration
        let request = VPProviderCatalogPreviewRequest.with {
            if manual.isEmpty {
                if case .instance(let provider) = scope { $0.instanceID = provider.id }
                $0.id = resolvedProviderID
                $0.editing = option.hasCustom
                $0.baseURL = effectiveBaseURL
                $0.api = effectiveAPI
                $0.anthropicBearer = effectiveBearer
                $0.skipCertificateVerification = isPreset ? false : skipCertificateVerification
                $0.apiKey = key
            } else {
                $0.manualIds = manual
            }
        }
        preview = Task {
            defer { if fetchGeneration == generation { preview = nil } }
            do {
                let result = try await host.request(.providerCatalogPreview, request)
                guard !Task.isCancelled, fetchGeneration == generation else { return }
                catalog.apply(result, adding: !manual.isEmpty)
                if manual.isEmpty {
                    connectionChanged = false
                    catalogFetched = true
                } else { manualIDs = "" }
                filter = ""
            } catch {
                if !Task.isCancelled, fetchGeneration == generation { showError(error) }
            }
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        failure = nil
        var config = catalog.configuration(baseURL: effectiveBaseURL, api: effectiveAPI)
        config.displayName = trimmedName
        config.anthropicBearer = effectiveBearer
        config.skipCertificateVerification = isPreset ? false : skipCertificateVerification
        Task {
            defer { saving = false }
            do {
                try await scope.save(host, id: resolvedProviderID, config: config, key: key, editing: option.hasCustom)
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
        case "anthropic_messages", "verification_failed", "verification_network", "verification_limit":
            failure = AgentLibraryModel.message(error)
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
