import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct SettingsModelsSection: View {
    private enum Selection: Hashable {
        case shared(String)
        case local(String)
    }

    private struct Local: Identifiable {
        let instance: VPProviderInstance
        let option: VPModelProviderOption
        var id: String { instance.id + "/" + option.id }
    }

    @Environment(HostStore.self) private var host
    @State private var selection: Selection?
    @State private var editor: SharedProviderEditor?
    @State private var deleting: String?
    @State private var modelFilter = ""
    @State private var expandedModelID: String?
    @State private var saving = false
    @State private var failure: String?

    private var library: AgentLibraryModel { host.agentLibrary }
    private var entries: [VPSharedModelProvider] { library.catalog.sharedProviders }
    private var instances: [VPProviderInstance] {
        AgentOrder.sorted(host.shell.providers.values).filter {
            $0.capabilities.supportsCustomModelProviders || $0.capabilities.bindingAPI != nil
        }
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

    private var activeSelection: Selection? {
        if let selection {
            switch selection {
            case .shared(let id) where entries.contains(where: { $0.option.id == id }):
                return selection
            case .local(let id) where localProviders.contains(where: { $0.id == id }):
                return selection
            default:
                break
            }
        }
        if let first = entries.first { return .shared(first.option.id) }
        if let firstLocal = localProviders.first { return .local(firstLocal.id) }
        return nil
    }

    var body: some View {
        Group {
            if !host.isConnected {
                SettingsCard(title: "models.shared.title", subtitle: "models.shared.hint", scope: .host,
                             requiresHost: true, hostConnected: false, loading: false,
                             retry: { host.retryNow() }) { EmptyView() }
                Spacer(minLength: 0)
            } else if !library.loaded && library.error == nil {
                SettingsCard(title: "models.shared.title", subtitle: "models.shared.hint", scope: .host,
                             requiresHost: true, hostConnected: true, loading: true,
                             retry: { host.retryNow() }) { EmptyView() }
                Spacer(minLength: 0)
            } else {
                workbench
            }
        }
        .disabled(saving)
        .task(id: host.connection) {
            if host.isConnected { await library.load(host) }
        }
        .sheet(item: $editor) { $0.environment(host) }
        .confirmationDialog(Text("models.shared.delete_confirm \(deletingDisplayName)"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { id in
            Button("models.shared.delete", role: .destructive) { change(.delete, id) }
            Button("setup.confirm.cancel", role: .cancel) {}
        }
    }

    private var deletingDisplayName: String {
        guard let deleting else { return "" }
        return entries.first { $0.option.id == deleting }?.option.resolvedDisplayName
            ?? VPCustomModelProvider.defaultDisplayName(for: deleting)
    }

    // MARK: - Master-Detail Workbench

    private var workbench: some View {
        HStack(spacing: 0) {
            providerRail
            Rectangle().fill(VeilTheme.separator).frame(width: 1)
            detailCanvas
        }
        .background(VeilTheme.background)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.8)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var providerRail: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("models.shared.title")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if saving {
                    ProgressView().controlSize(.mini)
                }
                Button {
                    Task { await library.load(host) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("picker.catalog.refresh")
                .accessibilityLabel(Text("picker.catalog.refresh"))

                Button {
                    editor = SharedProviderEditor(entry: VPSharedModelProvider(), revision: library.catalog.revision)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(VeilTheme.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!library.loaded)
                .help("providers.custom.add")
                .accessibilityLabel(Text("providers.custom.add"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().overlay(VeilTheme.separator)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if entries.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: SettingsCategory.models.icon)
                                .font(.system(size: 20))
                                .foregroundStyle(VeilTheme.tertiaryText)
                            Text("models.rail.empty")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    } else {
                        ForEach(entries, id: \.option.id) { entry in
                            railSharedRow(entry, selected: activeSelection == .shared(entry.option.id))
                        }
                    }

                    if !localProviders.isEmpty {
                        HStack(spacing: 6) {
                            Text("models.local.pending")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(VeilTheme.warning)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(verbatim: "\(localProviders.count)")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(VeilTheme.warning)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(VeilTheme.warning.opacity(0.14), in: Capsule())
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 14)
                        .padding(.bottom, 4)

                        ForEach(localProviders) { local in
                            railLocalRow(local, selected: activeSelection == .local(local.id))
                        }
                    }
                }
                .padding(8)
            }
        }
        .frame(width: 218)
        .frame(maxHeight: .infinity)
        .background(VeilTheme.surface.opacity(0.65))
    }

    private func railSharedRow(_ entry: VPSharedModelProvider, selected: Bool) -> some View {
        let id = entry.option.id
        return Button {
            selection = .shared(id)
            modelFilter = ""
            expandedModelID = nil
            failure = nil
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ModelProviderIcon(id: id, size: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: entry.option.resolvedDisplayName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(verbatim: hostDisplay(entry.option.custom.baseURL))
                            .font(.system(size: 10.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 6) {
                    if entry.apiKeyMissing {
                        Text("models.connection.key_missing")
                            .font(.system(size: 10.5))
                            .foregroundStyle(VeilTheme.warning)
                    } else {
                        Text("agents.models \(entry.modelIds.count)")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if entry.instanceIds.isEmpty {
                        Text("models.unlinked")
                            .font(.system(size: 10))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .lineLimit(1)
                    } else {
                        HStack(spacing: -4) {
                            ForEach(Array(entry.instanceIds.prefix(3)), id: \.self) { raw in
                                if let instance = host.shell.providers[raw] {
                                    AgentTile(instance.driver, size: 16)
                                        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(VeilTheme.background, lineWidth: 1))
                                }
                            }
                        }
                        Text(verbatim: "\(entry.instanceIds.count)")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(VeilTheme.added)
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(
                selected ? VeilTheme.surfaceRaised : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(VeilTheme.accent.opacity(0.45))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func railLocalRow(_ local: Local, selected: Bool) -> some View {
        let duplicate = entries.contains { $0.option.id == local.option.id }
        return Button {
            selection = .local(local.id)
            failure = nil
        } label: {
            HStack(spacing: 8) {
                AgentTile(local.instance.driver, size: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: local.option.resolvedDisplayName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Group {
                        if duplicate {
                            Text("models.local.conflict")
                                .foregroundStyle(VeilTheme.danger)
                        } else {
                            Text(verbatim: instanceName(local.instance))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    .font(.system(size: 10.5))
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                selected ? VeilTheme.surfaceRaised : VeilTheme.warning.opacity(0.05),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(selected ? VeilTheme.warning.opacity(0.6) : VeilTheme.warning.opacity(0.22))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Detail Canvas

    @ViewBuilder
    private var detailCanvas: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = failure ?? library.error {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(VeilTheme.danger)
                    Text(verbatim: error)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if failure != nil {
                        Button { failure = nil } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(VeilTheme.danger)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("action.dismiss"))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(VeilTheme.danger.opacity(0.08))
                Divider().overlay(VeilTheme.danger.opacity(0.25))
            }

            switch activeSelection {
            case .shared(let id):
                if let entry = entries.first(where: { $0.option.id == id }) {
                    sharedDetail(entry)
                } else {
                    emptyDetail
                }
            case .local(let id):
                if let local = localProviders.first(where: { $0.id == id }) {
                    localMigrationDetail(local)
                } else {
                    emptyDetail
                }
            case nil:
                emptyDetail
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VeilTheme.background)
    }

    private var emptyDetail: some View {
        VStack(spacing: 14) {
            Image(systemName: SettingsCategory.models.icon)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(VeilTheme.link)
                .frame(width: 58, height: 58)
                .background(VeilTheme.badge.opacity(0.1), in: Circle())
                .accessibilityHidden(true)
            Text("models.empty.title")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            Text("models.shared.hint")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button {
                editor = SharedProviderEditor(entry: VPSharedModelProvider(), revision: library.catalog.revision)
            } label: {
                Label("providers.custom.add", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!library.loaded)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func linkRestriction(_ instance: VPProviderInstance, _ entry: VPSharedModelProvider) -> LocalizedStringKey? {
        if entry.instanceIds.contains(instance.id) { return nil }
        if instance.capabilities.bindingAPI != nil {
            if entries.contains(where: { $0.instanceIds.contains(instance.id) }) { return "models.codex.bound" }
            guard instance.state == .notLoggedIn, instance.capabilities.supportsCustomModelProviders,
                  !host.setupStore(for: instance.id).isRunning else { return "models.codex.empty" }
            guard entry.option.custom.canLink(to: instance.capabilities) else { return instance.capabilities.bindingHint }
        } else if !entry.option.custom.canLink(to: instance.capabilities) {
            return "models.anthropic.exclusive"
        }
        if entry.apiKeyMissing { return "models.connection.key_missing" }
        if instance.capabilities.modelProviders.contains(where: { $0.id == entry.option.id }) {
            return "models.instances.conflict_hint"
        }
        return nil
    }

    private func sharedDetail(_ entry: VPSharedModelProvider) -> some View {
        let id = entry.option.id
        let custom = entry.option.custom
        let isHTTP = ProviderEndpointDraft(custom: custom).usesHTTP
        let hasKey = !entry.option.apiKeyEnvVar.isEmpty
        let query = modelFilter.trimmingCharacters(in: .whitespaces)
        let visibleModels = query.isEmpty
            ? entry.modelIds
            : entry.modelIds.filter { $0.localizedCaseInsensitiveContains(query) }
        let orphanedIDs = entry.instanceIds.filter { host.shell.providers[$0] == nil }

        return VStack(alignment: .leading, spacing: 0) {
            // Provider Header + One-Click Instance Strip
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    ModelProviderIcon(id: id, size: 38)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Text(verbatim: entry.option.resolvedDisplayName)
                                .font(.system(size: 15.5, weight: .semibold))
                                .foregroundStyle(VeilTheme.primaryText)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if custom.availableAPIs.count == 1 {
                                ModelTagPill(title: VPCustomModelProvider.title(for: custom.api), tint: VeilTheme.link, filled: true)
                            }
                            if custom.skipCertificateVerification || isHTTP {
                                ModelTagPill(
                                    title: isHTTP ? "models.connection.http" : "providers.custom.skipCertificateVerification",
                                    icon: "exclamationmark.triangle", tint: VeilTheme.warning, filled: true
                                )
                            }
                        }
                        if custom.availableAPIs.count > 1 {
                            HStack(spacing: 5) {
                                ForEach(custom.availableAPIs, id: \.self) { api in
                                    ModelTagPill(title: VPCustomModelProvider.title(for: api), tint: VeilTheme.link, filled: true)
                                }
                            }
                        }
                        HStack(spacing: 6) {
                            Text(verbatim: id)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(VeilTheme.tertiaryText)
                                .lineLimit(1)
                                .textSelection(.enabled)
                            Text(verbatim: "·")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.tertiaryText)
                            Text(verbatim: custom.apiBaseUrls[custom.api] ?? custom.baseURL)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .layoutPriority(1)
                            if entry.apiKeyMissing {
                                Label("models.connection.key_missing", systemImage: "key.slash")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(VeilTheme.warning)
                            } else {
                                Image(systemName: hasKey ? "key.fill" : "key.slash")
                                    .font(.system(size: 10))
                                    .foregroundStyle(hasKey ? VeilTheme.added : VeilTheme.tertiaryText)
                                    .help(hasKey ? "models.connection.key_saved" : "models.connection.no_key")
                            }
                        }
                    }
                    Spacer(minLength: 6)
                    HStack(spacing: 6) {
                        Button("providers.custom.edit") {
                            editor = SharedProviderEditor(entry: entry, revision: library.catalog.revision)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        Menu {
                            Button("models.shared.delete", role: .destructive) { deleting = id }
                                .disabled(!entry.instanceIds.isEmpty)
                            if !entry.instanceIds.isEmpty {
                                Text("models.shared.delete_hint")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.system(size: 15))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel(Text("action.more"))
                    }
                }

                // One-Click Instance Link Strip
                HStack(spacing: 8) {
                    Text("models.shared.link_instance")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize()

                    if instances.isEmpty && orphanedIDs.isEmpty {
                        Text("models.instances.none")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    } else {
                        ScrollView(.horizontal) {
                            HStack(spacing: 6) {
                                ForEach(instances, id: \.id) { instance in
                                    let linked = entry.instanceIds.contains(instance.id)
                                    let restriction = linkRestriction(instance, entry)
                                    let blocked = restriction != nil
                                    Button {
                                        change(linked ? .unlink : .link, id, instance.id)
                                    } label: {
                                        HStack(spacing: 5) {
                                            AgentTile(instance.driver, size: 16)
                                            Text(verbatim: instanceName(instance))
                                                .font(.system(size: 11.5, weight: linked ? .medium : .regular))
                                            Image(systemName: linked ? "checkmark.circle.fill" : (blocked ? "lock.fill" : "plus.circle"))
                                                .font(.system(size: 11))
                                                .foregroundStyle(linked ? VeilTheme.added : (blocked ? VeilTheme.warning : VeilTheme.tertiaryText))
                                        }
                                        .foregroundStyle(linked ? VeilTheme.primaryText : VeilTheme.secondaryText)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(linked ? VeilTheme.added.opacity(0.11) : VeilTheme.surface, in: Capsule())
                                        .overlay(Capsule().strokeBorder(linked ? VeilTheme.added.opacity(0.38) : VeilTheme.border.opacity(0.8)))
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(blocked)
                                    .help(restriction ?? (linked ? "models.instances.unlink_hint" : "models.instances.link_hint"))
                                }
                                ForEach(orphanedIDs, id: \.self) { raw in
                                    HStack(spacing: 5) {
                                        Text(verbatim: raw)
                                            .font(.system(size: 11.5))
                                        Button {
                                            change(.unlink, id, raw)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 9, weight: .semibold))
                                        }
                                        .buttonStyle(.borderless)
                                        .help("models.shared.unlink")
                                        .accessibilityLabel(Text("models.shared.unlink"))
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(VeilTheme.surface, in: Capsule())
                                    .overlay(Capsule().strokeBorder(VeilTheme.border))
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                    }
                }
                if custom.availableAPIs.contains(VPCustomModelProvider.messagesAPI) {
                    Text("models.anthropic.verify").font(.caption).foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .background(VeilTheme.background)

            Divider().overlay(VeilTheme.separator)

            // Model Table Header & Filter
            HStack(spacing: 10) {
                Text("agents.models \(entry.modelIds.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                if !entry.modelIds.isEmpty {
                    Text("models.expand_hint")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if entry.modelIds.count > 4 {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.tertiaryText)
                        TextField("providers.models.filter", text: $modelFilter)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5))
                        if !modelFilter.isEmpty {
                            Button { modelFilter = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(VeilTheme.tertiaryText)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("picker.search.clear"))
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(width: 165)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(VeilTheme.surface.opacity(0.65))

            Divider().overlay(VeilTheme.separator)

            // Scrollable Model List with Inline Parameter Accordion
            if visibleModels.isEmpty {
                VStack(spacing: 8) {
                    Text(entry.modelIds.isEmpty ? "providers.models.empty" : "providers.panel.no_matches")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visibleModels, id: \.self) { modelID in
                            let model = ModelCapabilities(id: modelID, custom: custom)
                            let isExpanded = expandedModelID == modelID
                            VStack(spacing: 0) {
                                Button {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        expandedModelID = isExpanded ? nil : modelID
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(VeilTheme.tertiaryText)
                                            .frame(width: 12)
                                        Text(verbatim: modelID)
                                            .font(.system(size: 12.5, weight: isExpanded ? .semibold : .regular))
                                            .foregroundStyle(VeilTheme.primaryText)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(modelID)
                                        Spacer(minLength: 6)
                                        rowCapabilities(model)
                                    }
                                    .padding(.horizontal, 16)
                                    .frame(height: 40)
                                    .background(isExpanded ? VeilTheme.accent.opacity(0.06) : Color.clear)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if isExpanded {
                                    InlineModelSettingsEditor(
                                        scope: .shared(revision: library.catalog.revision),
                                        option: entry.option,
                                        modelID: modelID,
                                        onSaved: {
                                            withAnimation(.easeOut(duration: 0.16)) {
                                                expandedModelID = nil
                                            }
                                        }
                                    )
                                    .id("\(id)/\(modelID)/\(library.catalog.revision)")
                                    .environment(host)
                                    .padding(.horizontal, 16)
                                    .padding(.bottom, 12)
                                    .padding(.top, 2)
                                }
                                Divider().overlay(VeilTheme.separator.opacity(0.65)).padding(.leading, 36)
                            }
                        }
                    }
                }
                .background(VeilTheme.background)
            }
        }
    }

    private func rowCapabilities(_ model: ModelCapabilities) -> some View {
        HStack(spacing: 7) {
            if let settings = model.effective {
                if !settings.efforts.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "brain")
                        Text(verbatim: "\(settings.efforts.count)")
                    }
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
                    .help("providers.models.thinking")
                }
                if settings.imageInput {
                    Image(systemName: "photo")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .help("providers.models.image")
                }
                if settings.contextWindow > 0 {
                    Text(verbatim: TokenFormat.compact(UInt64(settings.contextWindow)))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(minWidth: 38, alignment: .trailing)
                        .help("providers.models.context")
                }
                if model.isCustomized {
                    ModelTagPill(title: "providers.custom.kind", tint: VeilTheme.accent, filled: true)
                } else if let preset = model.preset {
                    ModelTagPill(title: "models.parameters.builtin", tint: VeilTheme.secondaryText)
                        .help(Text("providers.models.preset \(preset.source)"))
                } else {
                    Text("providers.models.tokensHint")
                        .font(.system(size: 10.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
            } else {
                Text("providers.models.tokensHint")
                    .font(.system(size: 10.5))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
        }
        .fixedSize()
    }

    private func localMigrationDetail(_ local: Local) -> some View {
        let duplicate = entries.contains { $0.option.id == local.option.id }
        let modelCount = local.instance.models.filter { $0.providerID == local.option.id }.count

        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                AgentTile(local.instance.driver, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(verbatim: local.option.resolvedDisplayName)
                            .font(.system(size: 16, weight: .semibold))
                            .textSelection(.enabled)
                        ModelTagPill(title: "models.local.badge", tint: VeilTheme.warning, filled: true)
                    }
                    Text(verbatim: instanceName(local.instance))
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("providers.custom.id")
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 78, alignment: .leading)
                    Text(verbatim: local.option.id)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("providers.custom.url")
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 78, alignment: .leading)
                    Text(verbatim: local.option.custom.baseURL)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("providers.custom.api")
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 78, alignment: .leading)
                    ForEach(local.option.custom.availableAPIs, id: \.self) { api in
                        ModelTagPill(title: VPCustomModelProvider.title(for: api), tint: VeilTheme.link, filled: true)
                    }
                }
                if modelCount > 0 {
                    HStack(alignment: .firstTextBaseline) {
                        Text("providers.custom.ids")
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(width: 78, alignment: .leading)
                        Text("models.local.count_models \(modelCount)")
                    }
                }
            }
            .font(.system(size: 12.5))
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.75)))

            if duplicate {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(VeilTheme.danger)
                    Text("models.local.duplicate")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.danger)
                }
                .padding(12)
                .background(VeilTheme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.danger.opacity(0.25)))
            } else {
                if !local.option.apiKeyEnvVar.isEmpty {
                    Text("providers.verify.automatic").font(.caption).foregroundStyle(.secondary)
                }
                Text("models.local.hint")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    change(.promote, local.option.id, local.instance.id, selectAfter: .shared(local.option.id))
                } label: {
                    Label("models.local.move", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.borderedProminent)
            }
            Spacer()
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Helpers

    private func hostDisplay(_ rawURL: String) -> String {
        URLComponents(string: rawURL)?.host ?? rawURL
    }

    private func instanceName(_ instance: VPProviderInstance) -> String {
        let driver = VeilLabels.driver(instance.driver)
        let name = VeilLabels.instance(instance)
        return driver == name ? driver : driver + " · " + name
    }

    private func change(
        _ action: VPSharedProviderChangeRequest.Action,
        _ id: String,
        _ instance: String = "",
        selectAfter: Selection? = nil
    ) {
        let revision = library.catalog.revision
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await host.changeSharedProvider(action, id: id, instance: instance, revision: revision)
                if let selectAfter {
                    selection = selectAfter
                }
            } catch {
                failure = AgentLibraryModel.message(error)
            }
        }
    }
}

private struct ModelTagPill: View {
    let title: LocalizedStringKey
    var icon: String? = nil
    var tint: Color = VeilTheme.secondaryText
    var filled: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .medium))
            }
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(filled ? tint.opacity(0.12) : VeilTheme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(filled ? tint.opacity(0.24) : VeilTheme.border.opacity(0.75)))
    }
}

// MARK: - Shared Model List Components (Used by ModelProvidersPanel & AgentsAccountInspectorTabs)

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
