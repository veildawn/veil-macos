import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct SettingsModelsSection: View {
    private struct Editor: Identifiable {
        let id = UUID()
        let entry: VPSharedModelProvider
        let revision: UInt64
    }

    @Environment(HostStore.self) private var host
    @State private var editor: Editor?
    @State private var deleting: String?
    @State private var saving = false
    @State private var failure: String?

    private var library: AgentLibraryModel { host.agentLibrary }
    private var entries: [VPSharedModelProvider] { library.catalog.sharedProviders }
    private var instances: [VPProviderInstance] {
        AgentOrder.sorted(host.shell.providers.values).filter { $0.capabilities.supportsCustomModelProviders }
    }

    private struct Local: Identifiable {
        let instance: VPProviderInstance
        let option: VPModelProviderOption
        var id: String { instance.id + "/" + option.id }
    }

    private var localProviders: [Local] {
        instances.flatMap { instance in
            instance.capabilities.modelProviders.compactMap { option -> Local? in
                guard option.hasCustom, !entries.contains(where: {
                    $0.option.id == option.id && $0.instanceIds.contains(instance.id)
                }) else { return nil }
                return Local(instance: instance, option: option)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsCard(title: "models.shared.title", subtitle: "models.shared.hint", scope: .host,
                         requiresHost: true, hostConnected: host.isConnected, loading: !library.loaded && library.error == nil,
                         retry: { host.retryNow() }) {
                if let error = failure ?? library.error {
                    Text(verbatim: error).foregroundStyle(VeilTheme.danger)
                }
                HStack {
                    Button {
                        editor = Editor(entry: VPSharedModelProvider(), revision: library.catalog.revision)
                    } label: {
                        Label("providers.custom.add", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!library.loaded)
                    if saving { ProgressView().controlSize(.small) }
                    Spacer()
                    Button { Task { await library.load(host) } } label: {
                        Label("picker.catalog.refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                }
                ForEach(entries, id: \.option.id) { entry in
                    Divider()
                    providerRow(entry)
                }
            }
            if host.isConnected, library.loaded, !localProviders.isEmpty {
                SettingsCard(title: "models.local.title", subtitle: "models.local.hint", scope: .host) {
                    ForEach(localProviders) { local in
                        HStack {
                            AgentTile(local.instance.driver, size: 26)
                            VStack(alignment: .leading) {
                                Text(verbatim: local.option.id).fontWeight(.medium)
                                Text(verbatim: VeilLabels.instance(local.instance)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if entries.contains(where: { $0.option.id == local.option.id }) {
                                Text("models.local.duplicate").foregroundStyle(.secondary)
                            } else {
                                Button("models.local.move") {
                                    change(.promote, local.option.id, local.instance.id)
                                }
                            }
                        }
                    }
                }
            }
        }
        .disabled(saving)
        .task(id: host.connection) {
            if host.isConnected { await library.load(host) }
        }
        .sheet(item: $editor) { item in
            PiCustomProviderSheet(scope: .shared(revision: item.revision), option: item.entry.option, savedIDs: item.entry.modelIds)
                .environment(host)
        }
        .confirmationDialog(Text("models.shared.delete_confirm \(deleting ?? "")"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { id in
            Button("models.shared.delete", role: .destructive) { change(.delete, id) }
            Button("setup.confirm.cancel", role: .cancel) {}
        }
    }

    private func providerRow(_ entry: VPSharedModelProvider) -> some View {
        let id = entry.option.id
        let candidates = instances.filter { instance in
            !entry.instanceIds.contains(instance.id) && !instance.capabilities.modelProviders.contains { $0.id == id }
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                CustomProviderIcon(size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: id).font(.headline)
                    Text(verbatim: entry.option.custom.baseURL)
                        .font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                Spacer()
                Button("providers.custom.edit") {
                    editor = Editor(entry: entry, revision: library.catalog.revision)
                }
                Menu {
                    Button("models.shared.delete", role: .destructive) { deleting = id }
                        .disabled(!entry.instanceIds.isEmpty)
                    if !entry.instanceIds.isEmpty { Text("models.shared.delete_hint") }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            HStack {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(entry.instanceIds, id: \.self) { raw in
                            HStack(spacing: 5) {
                                if let instance = host.shell.providers[raw] {
                                    AgentTile(instance.driver, size: 18)
                                    Text(verbatim: instanceName(instance))
                                } else { Text(verbatim: raw) }
                                Button { change(.unlink, id, raw) } label: {
                                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                                }
                                .buttonStyle(.borderless)
                                .help("models.shared.unlink")
                                .accessibilityLabel(Text("models.shared.unlink"))
                            }
                            .font(.callout)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.quaternary, in: Capsule())
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .frame(height: 28)
                Menu("models.shared.link_instance") {
                    ForEach(candidates, id: \.id) { instance in
                        Button(instanceName(instance)) { change(.link, id, instance.id) }
                    }
                }
                .fixedSize()
                .disabled(candidates.isEmpty)
            }
            ProviderModelsList(scope: .shared(revision: library.catalog.revision),
                               option: entry.option, ids: entry.modelIds)
        }
    }

    private func instanceName(_ instance: VPProviderInstance) -> String {
        let driver = VeilLabels.driver(instance.driver)
        let name = VeilLabels.instance(instance)
        return driver == name ? driver : driver + " · " + name
    }

    private func change(_ action: VPSharedProviderChangeRequest.Action, _ id: String, _ instance: String = "") {
        let revision = library.catalog.revision
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do { try await host.changeSharedProvider(action, id: id, instance: instance, revision: revision) }
            catch { failure = AgentLibraryModel.message(error) }
        }
    }
}

struct ProviderModelsList: View {
    let scope: ModelProviderScope
    let option: VPModelProviderOption
    let ids: [String]
    @State private var filter = ""

    private var visible: [String] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        return ids.count <= 6 || query.isEmpty ? ids : ids.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("agents.models \(ids.count)").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if ids.count > 6 {
                    TextField("providers.models.filter", text: $filter)
                        .textFieldStyle(.roundedBorder).frame(width: 180)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(VeilTheme.surface)
            if visible.isEmpty {
                Text(ids.isEmpty ? "providers.models.empty" : "providers.panel.no_matches")
                    .font(.callout).foregroundStyle(.secondary).padding(12)
            } else if ids.count > 6 {
                ScrollView { rows }.frame(height: 244)
            } else {
                rows
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(VeilTheme.border))
    }

    private var rows: some View {
        LazyVStack(spacing: 0) {
            ForEach(visible, id: \.self) { id in
                Divider()
                HStack(spacing: 10) {
                    Text(verbatim: id).lineLimit(1).truncationMode(.middle).help(id)
                    Spacer(minLength: 4)
                    ModelCapabilitiesSummary(model: ModelCapabilities(id: id, custom: option.custom))
                    ModelSettingsButton(scope: scope, option: option, modelID: id)
                }
                .padding(.horizontal, 12).frame(height: 39)
            }
        }
    }
}

struct ModelCapabilitiesSummary: View {
    let model: ModelCapabilities

    var body: some View {
        if let settings = model.effective {
            HStack(spacing: 8) {
                if !settings.efforts.isEmpty {
                    Image(systemName: "brain").help("providers.models.thinking")
                }
                if settings.imageInput {
                    Image(systemName: "photo").help("providers.models.image")
                }
                if settings.contextWindow > 0 {
                    Text(verbatim: TokenFormat.compact(UInt64(settings.contextWindow)))
                        .monospacedDigit().help("providers.models.context")
                }
                if model.isCustomized {
                    Text("providers.custom.kind").foregroundStyle(VeilTheme.accent)
                } else if let preset = model.preset {
                    Text("models.parameters.builtin").help(Text("providers.models.preset \(preset.source)"))
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize()
        }
    }
}

struct ModelSettingsButton: View {
    let scope: ModelProviderScope
    let option: VPModelProviderOption
    let modelID: String
    private struct Editor: Identifiable {
        let id: String
        let scope: ModelProviderScope
        let option: VPModelProviderOption
    }

    @State private var editor: Editor?

    var body: some View {
        Button {
            editor = Editor(id: modelID, scope: scope, option: option)
        } label: {
            Label("models.parameters.open", systemImage: "slider.horizontal.3")
        }
        .fixedSize()
        .sheet(item: $editor) { item in
            CustomModelSettingsSheet(scope: item.scope, option: item.option, modelID: item.id)
        }
    }
}
