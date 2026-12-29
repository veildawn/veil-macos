import SwiftUI
import VeilProtocol
import VeilUI

struct SettingsProxySection: View {
    @Environment(HostStore.self) private var host
    @State private var draft: String?

    private var library: AgentLibraryModel { host.agentLibrary }
    private var address: String { library.catalog.proxyURL }
    private var normalized: String? { AgentProxy.normalized(draft ?? address) }
    private var canSave: Bool { normalized != nil && normalized != address && !library.saving }

    var body: some View {
        SettingsCard(title: "settings.proxy.address", subtitle: "settings.nav.proxy.desc", scope: .host,
                     requiresHost: true, hostConnected: host.isConnected, loading: !library.loaded && library.error == nil,
                     retry: { host.retryNow() }) {
            if library.loaded {
                HStack(spacing: 12) {
                    TextField(String("http://127.0.0.1:7890"), text: Binding(get: { draft ?? address }, set: { draft = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityLabel(Text("settings.proxy.address"))
                        .onSubmit(save)
                    Button("action.save", action: save)
                        .buttonStyle(PrimaryCapsuleStyle())
                        .disabled(!canSave)
                }
                .disabled(library.saving)
                if normalized == "", !address.isEmpty {
                    Text("settings.proxy.clear").foregroundStyle(VeilTheme.warning)
                } else {
                    Text("settings.proxy.format")
                        .foregroundStyle(normalized == nil ? VeilTheme.danger : VeilTheme.secondaryText)
                }
                Divider()
                Label("settings.proxy.guide", systemImage: "checkmark.square")
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = library.error {
                Text(verbatim: error).foregroundStyle(VeilTheme.danger)
                if !library.loaded {
                    Button("host.retry") { Task { await library.load(host) } }
                }
            }
        }
        .font(.callout)
        .task(id: host.connection) {
            draft = nil
            if host.isConnected { await library.load(host) }
        }
    }

    private func save() {
        guard canSave, let normalized else { return }
        Task {
            if await library.save(host, .agentProxyPut, .with({ $0.proxyURL = normalized })) {
                draft = nil
            }
        }
    }
}

struct AgentProxyControl: View {
    @Environment(HostStore.self) private var host
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.openSettings) private var openSettings
    let row: VPAgentEnvironment

    var body: some View {
        let library = host.agentLibrary
        let address = library.catalog.proxyURL
        agentSectionCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Toggle("agents.proxy.enable", isOn: Binding(get: { row.useProxy }, set: { value in
                        var changed = row
                        changed.useProxy = value
                        Task { await library.save(host, .environmentPut, .with { $0.environment = changed }) }
                    }))
                    .toggleStyle(.checkbox)
                    .disabled(address.isEmpty || library.saving || !host.isConnected)
                    .fixedSize()
                    if !address.isEmpty {
                        Text(verbatim: address)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1).truncationMode(.middle)
                            .help(address)
                    }
                    Spacer(minLength: 0)
                    Button("settings.nav.proxy") {
                        navigation.requestedCategory = .proxy
                        openSettings()
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
                if let error = library.error {
                    Text(verbatim: error).font(.callout).foregroundStyle(VeilTheme.danger)
                }
            }
        }
    }
}
