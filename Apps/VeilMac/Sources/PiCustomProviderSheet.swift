import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension VPCapabilities {
    var bindingHint: LocalizedStringKey {
        bindingAPI == VPCustomModelProvider.messagesAPI ? "models.anthropic.verify" : "models.codex.responses"
    }
}

extension VPCustomModelProvider {
    static func title(for api: String) -> LocalizedStringKey {
        switch api {
        case Self.messagesAPI: "providers.custom.messages"
        case Self.responsesAPI: "providers.custom.responses"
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
    @State private var slug: String
    @State private var displayName: String
    @State private var endpoints: ProviderEndpointDraft
    @State private var copiedURL: String?
    @State private var failedAPI: String?
    @State private var skipCertificateVerification: Bool
    @State private var key = ""
    @State private var catalog: ProviderCatalogDraft
    @State private var filter = ""
    @State private var manualIDs = ""
    @State private var adding = false
    @State private var editor: ModelCapabilities?
    @State private var preview: Task<Void, Never>?
    @State private var saving = false
    @State private var failure: String?
    @State private var failureDetail: String?
    @State private var connectionChanged = false
    @State private var presetTag: String
    @State private var fetchGeneration = 0

    init(scope: ModelProviderScope, option: VPModelProviderOption, savedIDs: [String] = [],
         initialPreset: String? = nil, apiKeyMissing: Bool = false, requiredAPI: String? = nil) {
        self.scope = scope
        self.option = option
        self.apiKeyMissing = apiKeyMissing
        self.requiredAPI = requiredAPI
        let preferred = requiredAPI.flatMap { api in ModelProviderPreset.all.first { $0.supports(api) }?.slug }
        _presetTag = State(initialValue: initialPreset ?? preferred ?? (option.hasCustom
            ? ModelProviderPreset.customTag : ModelProviderPreset.defaultPreset.slug))
        _slug = State(initialValue: String(option.id.dropFirst(VPCustomModelProvider.idPrefix.count)))
        _displayName = State(initialValue: option.hasCustom
            ? VPCustomModelProvider.resolvedDisplayName(option.custom.displayName, id: option.id)
            : "")
        var draft = ProviderEndpointDraft(custom: option.custom)
        if let preset = Self.savedPreset(option.custom) { draft.values = preset.endpointURLs }
        _endpoints = State(initialValue: draft)
        _skipCertificateVerification = State(initialValue: option.custom.skipCertificateVerification)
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
    private var modelAPIs: [ModelProviderPreset] {
        let presets = ModelProviderPreset.modelAPIs + ModelProviderPreset.additionalAPIs
        return presets.filter { $0.supports(shared ? requiredAPI : VPCustomModelProvider.completionsAPI) }
    }

    private static func savedPreset(_ custom: VPCustomModelProvider) -> ModelProviderPreset? {
        guard custom.automaticRoutes, !custom.skipCertificateVerification else { return nil }
        return ModelProviderPreset.all.first { preset in
            // The host adds /v1 when saving a bare origin such as Anthropic's.
            preset.baseURL == custom.baseURL ||
                (URL(string: preset.baseURL)?.path.isEmpty == true && preset.baseURL + "/v1" == custom.baseURL)
        }
    }

    // Verified addresses of a preset are only a subset of its candidates.
    // Keep automatic discovery until the user actually edits an address.
    private var routingPreset: ModelProviderPreset? {
        if isPreset { return currentPreset }
        guard !skipCertificateVerification, let preset = Self.savedPreset(option.custom),
              preset.endpointURLs == endpoints.addresses else { return nil }
        return preset
    }
    private var effectiveBaseURL: String { routingPreset?.baseURL ?? "" }
    private var addresses: [String: String] { routingPreset != nil ? [:] : endpoints.addresses }
    private var endpointAPIs: [String] { VPCustomModelProvider.providerAPIs }
    private var routingAPIs: [String] {
        let urls = routingPreset?.endpointURLs ?? endpoints.addresses
        return endpointAPIs.filter { urls[$0] != nil }
    }
    private var effectiveName: String {
        (isPreset ? (currentPreset?.name ?? "") : displayName).trimmingCharacters(in: .whitespacesAndNewlines)
    }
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

    private var busy: Bool { saving || preview != nil }
    private var publicCatalog: Bool { ProviderCatalogTemplates.byBaseURL[effectiveBaseURL] != nil }
    private var keyReady: Bool {
        !(isPreset || apiKeyMissing) || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var canFetch: Bool {
        let urlsReady = routingPreset != nil ? !trimmedURL.isEmpty : !addresses.isEmpty && endpoints.invalidAPI == nil
        return !busy && host.connection == .connected && !effectiveSlug.isEmpty && urlsReady && (publicCatalog || keyReady)
    }
    private var canSave: Bool {
        canFetch && keyReady && !nameInvalid && !catalog.selected.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ModelProviderIcon(id: isPreset ? (currentPreset?.providerID ?? resolvedProviderID) : resolvedProviderID, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.hasCustom ? "models.connection.edit" : "providers.custom.add")
                        .font(.title3.weight(.semibold))
                    Text(!isPreset ? "providers.custom.endpointsHint"
                         : currentPreset?.isCodingPlan == true ? "providers.custom.plan.hint"
                         : "providers.custom.title")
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
                .onChange(of: endpoints.values) {
                    skipCertificateVerification = false
                    connectionDidChange()
                }
                .onChange(of: skipCertificateVerification) { connectionDidChange() }
                .onChange(of: key) {
                    if publicCatalog { failedAPI = nil; failure = nil; failureDetail = nil }
                    else { connectionDidChange() }
                }
            Divider()
            modelSection
                .onChange(of: routingAPIs, initial: true) { catalog.availableAPIs = routingAPIs }
            Text("providers.verify.automatic")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let failure {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let failedAPI { Text(VPCustomModelProvider.title(for: failedAPI)).bold() }
                        Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.callout).foregroundStyle(VeilTheme.danger)
                    if let failureDetail {
                        Text(verbatim: failureDetail)
                            .font(.caption)
                            .foregroundStyle(VeilTheme.danger.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            } else if connectionChanged {
                Text("providers.custom.changed")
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
            CustomModelSettingsSheet(scope: scope, providerID: id, providerName: name, model: item,
                                     apis: routingAPIs, pinnedAPI: catalog.apiOverrides[item.id]) { change, api in
                if let change { catalog.apply(change) }
                catalog.setAPI(api, for: item.id)
            }
        }
    }

    private var connection: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
            if !option.hasCustom {
                GridRow {
                    Text("providers.custom.preset")
                    Picker("providers.custom.preset", selection: $presetTag) {
                        Section("providers.custom.preset.codingPlans") {
                            ForEach(ModelProviderPreset.codingPlans.filter { $0.supports(requiredAPI) }) { preset in
                                Text(verbatim: preset.name).tag(preset.slug)
                            }
                        }
                        Section("providers.custom.preset.modelAPIs") {
                            ForEach(modelAPIs) { preset in
                                Text(verbatim: preset.name).tag(preset.slug)
                            }
                        }
                        Section("providers.custom.preset.platforms") {
                            ForEach(ModelProviderPreset.platforms.filter { $0.supports(requiredAPI) }) { preset in
                                Text(verbatim: preset.name).tag(preset.slug)
                            }
                        }
                        Divider()
                        Text("providers.custom.preset.custom").tag(ModelProviderPreset.customTag)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
            if isPreset, let preset = currentPreset {
                ForEach(endpointAPIs, id: \.self) { api in
                    if let url = preset.endpointURLs[api] {
                        GridRow {
                            Text(VPCustomModelProvider.title(for: api))
                            presetAddress(url)
                        }
                    }
                }
            } else {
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
                endpointRows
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
        }
        .controlSize(.large)
        .textFieldStyle(.roundedBorder)
        .task(id: copiedURL) {
            guard copiedURL != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copiedURL = nil }
        }
    }

    private func presetAddress(_ url: String) -> some View {
        let copied = copiedURL == url
        return HStack(spacing: 6) {
            Text(verbatim: url)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                copyToPasteboard(url)
                copiedURL = url
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12))
                    .foregroundStyle(copied ? VeilTheme.added : VeilTheme.secondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(copied ? "settings.copied" : "browser.copy_address")
            .accessibilityLabel(Text(copied ? "settings.copied" : "browser.copy_address"))
            .accessibilityValue(Text(verbatim: url))
        }
    }

    private func exampleURL(_ api: String) -> String {
        let path = switch api {
        case VPCustomModelProvider.messagesAPI: "messages"
        case VPCustomModelProvider.responsesAPI: "responses"
        default: "chat/completions"
        }
        return "https://api.example.com/v1/" + path
    }

    @ViewBuilder private var endpointRows: some View {
        ForEach(endpointAPIs, id: \.self) { api in
            GridRow {
                Text(VPCustomModelProvider.title(for: api))
                TextField(VPCustomModelProvider.title(for: api), text: Binding(
                    get: { endpoints.values[api] ?? "" },
                    set: { endpoints.values[api] = $0 }
                ), prompt: Text(verbatim: exampleURL(api)))
                .labelsHidden()
                .accessibilityLabel(Text(VPCustomModelProvider.title(for: api)))
            }
        }
        if let invalid = endpoints.invalidAPI {
            GridRow {
                Text(VPCustomModelProvider.title(for: invalid))
                Text("providers.custom.urlHostHint").fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout).foregroundStyle(VeilTheme.danger)
        } else if !addresses.isEmpty {
            if !endpoints.usesHTTP && requiredAPI == nil && endpoints.addresses[VPCustomModelProvider.messagesAPI] == nil {
                GridRow {
                    Color.clear.frame(width: 0, height: 0)
                    Toggle("providers.custom.skipCertificateVerification", isOn: $skipCertificateVerification)
                        .toggleStyle(.checkbox).controlSize(.regular)
                }
            }
            if endpoints.usesHTTP || skipCertificateVerification {
                GridRow {
                    Color.clear.frame(width: 0, height: 0)
                    Label(endpoints.usesHTTP ? "providers.custom.httpWarning" : "providers.custom.certificateWarning",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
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
                Text(publicCatalog ? "providers.custom.publicCatalog" : "providers.custom.intro")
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
        let selectable = rows.filter(catalog.isSupported)
        let allSelected = !selectable.isEmpty && selectable.allSatisfy(catalog.isSelected)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(allSelected ? "providers.custom.clearSelection" : "providers.custom.selectAll") {
                    catalog.select(selectable, enabled: !allSelected)
                }
                .buttonStyle(.link).disabled(selectable.isEmpty)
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
            .frame(height: CGFloat(min(isPreset ? 4 : 3, catalog.ids.count)) * 40)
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
            .disabled(!catalog.isSupported(id))
            Spacer(minLength: 4)
            ViewThatFits(in: .horizontal) {
                ModelCapabilitiesSummary(model: model)
                Color.clear.frame(width: 0, height: 0)
            }
            Menu {
                Picker("providers.routing.title", selection: Binding(
                    get: { catalog.apiOverrides[id] ?? "" },
                    set: { catalog.setAPI($0.isEmpty ? nil : $0, for: id) }
                )) {
                    Text("providers.routing.auto").tag("")
                    ForEach(routingAPIs, id: \.self) { api in
                        Text(VPCustomModelProvider.title(for: api)).tag(api)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                ModelProtocolLabel(apis: catalog.apis(for: id), pinned: catalog.apiOverrides[id] != nil)
            }
            .menuStyle(.borderlessButton).controlSize(.small).fixedSize()
            .accessibilityLabel(Text("providers.routing.title"))
            .help("providers.routing.help")
            Button { editor = model } label: {
                Label("models.parameters.open", systemImage: "slider.horizontal.3")
            }
            .fixedSize().disabled(!selected)
        }
        .padding(.horizontal, 12).frame(height: 39)
    }

    private func presetDidChange() {
        copiedURL = nil
        key = ""
        manualIDs = ""
        skipCertificateVerification = false
        fetchGeneration += 1
        preview?.cancel()
        preview = nil
        failedAPI = nil
        failure = nil
        failureDetail = nil
        connectionChanged = false
        filter = ""
        adding = false
        catalog = ProviderCatalogDraft(custom: VPCustomModelProvider(), savedIDs: [])
        catalog.availableAPIs = routingAPIs
    }

    private func connectionDidChange() {
        failedAPI = nil
        failure = nil
        failureDetail = nil
        connectionChanged = !catalog.ids.isEmpty
    }

    private func load(manual: [String] = []) {
        guard !busy, canFetch || !manual.isEmpty else { return }
        failedAPI = nil
        failure = nil
        failureDetail = nil
        fetchGeneration += 1
        let generation = fetchGeneration
        let request = VPProviderCatalogPreviewRequest.with {
            if manual.isEmpty {
                if case .instance(let provider) = scope { $0.instanceID = provider.id }
                $0.id = resolvedProviderID
                $0.editing = option.hasCustom
                $0.baseURL = effectiveBaseURL
                $0.apiBaseUrls = addresses
                $0.anthropicBearer = option.custom.anthropicBearer
                $0.skipCertificateVerification = isPreset ? false : skipCertificateVerification
                if $0.catalogTemplates == nil { $0.apiKey = key }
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
        failedAPI = nil
        failure = nil
        failureDetail = nil
        var config = catalog.configuration(baseURL: effectiveBaseURL)
        config.apiBaseUrls = addresses
        config.displayName = trimmedName
        config.requiredApi = requiredAPI ?? ""
        config.anthropicBearer = option.custom.anthropicBearer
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
        failureDetail = nil
        guard let error = error as? VPRemoteError else {
            failure = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            return
        }
        failedAPI = error.error.args["api"]
        switch error.error.args["field"] ?? error.error.args["reason"] {
        case "anthropic_messages", "verification_failed", "verification_network", "verification_limit":
            failure = AgentLibraryModel.verificationHeadline(error) ?? AgentLibraryModel.message(error)
            failureDetail = AgentLibraryModel.verificationContext(error.error.args)
        case "incompatible_api": failure = String(localized: "providers.verify.incompatible")
        case "api": failure = String(localized: "providers.verify.failed")
        case "base_url": failure = String(localized: "providers.custom.badURL")
        case "model_provider": failure = String(localized: "providers.custom.badID")
        case "display_name": failure = String(localized: "providers.custom.badName")
        case "api_key", "auth": failure = String(localized: "providers.custom.badKey")
        case "manual_models": failure = String(localized: "providers.custom.badModels")
        case "model_settings": failure = String(localized: "providers.models.invalid")
        case "preset_catalog": failure = String(localized: "providers.custom.publicCatalogFailed")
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
