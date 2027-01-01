import AppKit
import UniformTypeIdentifiers
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

enum AgentLibrarySection: String, CaseIterable, Sendable {
    case skills, mcp

    var title: LocalizedStringKey { self == .skills ? "library.skills" : "library.mcp" }
    var icon: Image { self == .skills ? Image(systemName: "puzzlepiece.extension") : Image(.mcpMark) }
}

@MainActor @Observable
final class AgentLibraryModel {
    var catalog = VPAgentLibrary()
    var skillTokenConfigured = false
    var skillTokenRevision = 0
    var loaded = false
    var saving = false
    var error: String?
    var testing: Set<String> = []
    var results: [String: Result<[String], VPRemoteError>] = [:]
    var testedAt: [String: Date] = [:]
    var batchTesting = false

    func detach() {
        catalog = VPAgentLibrary()
        loaded = false
        results.removeAll()
        testedAt.removeAll()
        batchTesting = false
        error = nil
    }

    func load(_ host: HostStore) async {
        // Resolve links before scheduling balances so a shared key is queried
        // only once, even when several instances are ready at startup.
        defer { host.syncProviderBalances() }
        do {
            let response: VPAgentLibrary = try await host.request(.environmentList, VPLibraryRequest())
            if response.revision >= catalog.revision || !loaded { catalog = response }
            loaded = true
            error = nil
        } catch { self.error = Self.message(error) }
    }

    @discardableResult
    func save(_ host: HostStore, _ operation: VPOp<VPLibraryRequest, VPAgentLibrary>, _ request: VPLibraryRequest) async -> Bool {
        guard !saving else { return false }
        saving = true
        defer { saving = false }
        var request = request
        request.revision = catalog.revision
        do {
            let response: VPAgentLibrary = try await host.request(operation, request)
            catalog = response
            error = nil
            results[request.id] = nil
            testedAt[request.id] = nil
            return true
        } catch {
            let conflict = (error as? VPRemoteError)?.error.code == VPErrorCode.libraryConflict
            if conflict { await load(host) }
            if !request.expectedVersion.isEmpty && (request.githubURL.isEmpty || conflict) {
                self.error = conflict ? String(localized: "library.skills.updates.changed") : String(localized: "library.skills.failed")
            } else {
                self.error = Self.message(error)
            }
            return false
        }
    }

    func test(_ host: HostStore, id: String) async {
        guard testing.insert(id).inserted else { return }
        defer { testing.remove(id) }
        do {
            let result: VPMcpTestResult = try await host.request(.mcpTest, VPLibraryRequest.with { $0.id = id })
            results[id] = .success(result.tools)
            testedAt[id] = Date()
        } catch let failure as VPRemoteError {
            results[id] = .failure(failure)
            testedAt[id] = Date()
        } catch {
            self.error = Self.message(error)
        }
    }

    func testAll(_ host: HostStore) async {
        guard !batchTesting else { return }
        batchTesting = true
        defer { batchTesting = false }
        var ids: [String] = []
        if catalog.hasBuiltinMcp, catalog.builtinMcp.available {
            ids.append(catalog.builtinMcp.name)
        }
        ids.append(contentsOf: catalog.servers.filter(\.isActiveAnywhere).map(\.id))
        for id in ids {
            await test(host, id: id)
        }
    }

    func saveBatch(_ host: HostStore, imports: [MCPImport]) async -> [String] {
        var createdIDs: [String] = []
        for item in imports {
            let existingIDs = Set(catalog.servers.map(\.id))
            let request = VPLibraryRequest.with {
                $0.server = item.server
                $0.secrets = item.fields
            }
            guard await save(host, .mcpPut, request) else { break }
            if let created = catalog.servers.first(where: { !existingIDs.contains($0.id) }) {
                createdIDs.append(created.id)
            }
        }
        return createdIDs
    }

    func setSkills(_ host: HostStore, ids: Set<String>, scope: SkillEditingScope, isOn: Bool) async {
        let targets = catalog.skills.filter { ids.contains($0.id) && scope.isOn($0) != isOn }
        for target in targets {
            let updated = scope.setting(target, to: isOn)
            let request = VPLibraryRequest.with {
                $0.id = updated.id
                $0.skill = updated
            }
            guard await save(host, .skillPut, request) else { break }
        }
    }

    static func githubMessage(_ error: Error) -> String? {
        guard let remote = error as? VPRemoteError else { return nil }
        if remote.error.args["reason"] == "github_token" { return String(localized: "settings.github.invalid") }
        guard remote.error.args["reason"] == "github_rate_limit" else { return nil }
        if let timestamp = remote.error.args["reset"].flatMap(TimeInterval.init), timestamp > Date().timeIntervalSince1970 {
            let time = Date(timeIntervalSince1970: timestamp).formatted(date: .omitted, time: .shortened)
            return String(localized: "library.skills.github.limited \(time)")
        }
        return String(localized: "library.skills.github.limited")
    }

    static func verificationHeadline(_ remote: VPRemoteError) -> String? {
        switch remote.error.args["reason"] {
        case "anthropic_messages": String(localized: "models.anthropic.failed")
        case "verification_failed": String(localized: "providers.verify.failed")
        case "verification_network": String(localized: "providers.verify.network")
        case "verification_limit": String(localized: "providers.verify.limit")
        default: nil
        }
    }

    static func verificationContext(_ args: [String: String]) -> String? {
        let model = args["model"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = args["detail"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let attempted = args["attempted"].flatMap(Int.init) ?? 0
        if !model.isEmpty {
            if attempted > 1 {
                return detail.isEmpty
                    ? String(localized: "providers.verify.models \(attempted) \(model)")
                    : String(localized: "providers.verify.modelsDetail \(attempted) \(model) \(detail)")
            }
            return detail.isEmpty
                ? String(localized: "providers.verify.model \(model)")
                : String(localized: "providers.verify.modelDetail \(model) \(detail)")
        }
        return detail.isEmpty ? nil : detail
    }

    static func message(_ error: Error) -> String {
        if let remote = error as? VPRemoteError {
            if let headline = verificationHeadline(remote) {
                let context = verificationContext(remote.error.args)
                return context.map { headline + "\n" + $0 } ?? headline
            }
            switch remote.error.args["reason"] {
            case "auth": return String(localized: "providers.custom.badKey")
            case "network": return String(localized: "providers.custom.fetchFailed")
            default: break
            }
        }
        return githubMessage(error) ?? VeilLabels.error((error as? VPRemoteError)?.error ?? VPVeilError(code: VPErrorCode.connectionClosed))
    }
}

enum Resource: Identifiable {
    case skill(VPSkill), server(VPMcpServer)
    var id: String { switch self { case .skill(let s): s.id; case .server(let s): s.id } }
    var excluded: [String] { switch self { case .skill(let s): s.excludedInstances; case .server(let s): s.excludedInstances } }
    var isActiveAnywhere: Bool { switch self { case .skill(let s): s.isActiveAnywhere; case .server(let s): s.isActiveAnywhere } }
    var isSkill: Bool { if case .skill = self { return true }; return false }
    func supported(_ row: VPAgentEnvironment) -> Bool {
        switch self {
        case .skill: row.skills
        case .server(let s): s.supports(row)
        }
    }

    @MainActor
    func update(_ host: HostStore, enabled: Bool? = nil, instance: String? = nil, projectOverrides: [String: Bool]? = nil) {
        var ids = Set(excluded)
        if let instance, !ids.insert(instance).inserted { ids.remove(instance) }
        var request = VPLibraryRequest()
        request.id = id
        switch self {
        case .skill(var skill):
            skill.enabled = enabled ?? skill.enabled
            skill.excludedInstances = ids.sorted()
            if let projectOverrides { skill.projectOverrides = projectOverrides }
            request.skill = skill
        case .server(var server):
            server.enabled = enabled ?? server.enabled
            server.excludedInstances = ids.sorted()
            if let projectOverrides { server.projectOverrides = projectOverrides }
            request.server = server
        }
        Task { await host.agentLibrary.save(host, isSkill ? .skillPut : .mcpPut, request) }
    }
}

extension View {
    /// Both the sidebar pages and the per-agent sheet need fresh assignments after reconnecting.
    func loadAgentLibrary(from host: HostStore) -> some View {
        let providers = AgentOrder.sorted(host.shell.providers.values)
        return task(id: host.connection == .connected ? providers.map { [$0.id, $0.version, $0.error.code] } : nil) {
            if host.connection == .connected { await host.agentLibrary.load(host) }
        }
    }
}

struct AgentLibraryPage: View {
    let section: AgentLibrarySection

    var body: some View {
        switch section {
        case .mcp: MCPPage()
        case .skills: SkillsPage()
        }
    }
}

struct LibrarySearchField: View {
    @Binding var text: String
    let placeholder: LocalizedStringKey
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .font(.system(size: 12))
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .buttonStyle(.plain)
                .help(Text("action.clear_search"))
                .accessibilityLabel(Text("action.clear_search"))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(focused ? VeilTheme.link : VeilTheme.border))
    }
}

struct LibraryFilterBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) { content }
            .padding(3)
            .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 9))
    }
}

struct LibraryFilterSegment: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: String
    let count: Int?
    let active: Bool
    var alert = false
    var showsMenu = false

    var body: some View {
        let fill = colorScheme == .dark ? Color.white.opacity(0.19) : VeilTheme.surfaceRaised
        let title = Text(verbatim: count.map { "\(label) \($0)" } ?? label)
        HStack(spacing: 3) {
            ViewThatFits(in: .horizontal) {
                title
                title.font(.system(size: 10, weight: .medium))
                Text(verbatim: label)
            }
            if showsMenu {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
        }
        .font(.system(size: 11.5, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(alert ? VeilTheme.danger : (active ? VeilTheme.primaryText : VeilTheme.composerSecondaryText))
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, minHeight: 24)
        .background(active ? fill : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .accessibilityLabel(title)
        .help(title)
    }
}

extension VPSkill {
    var supportsUpdates: Bool { (!builtinVersion.isEmpty && source != "Veil") || !githubURL.isEmpty }
    var isMattPocock: Bool { !builtinVersion.isEmpty && source == "mattpocock/skills" }
    var isAnthropicDocuments: Bool { !builtinVersion.isEmpty && source == "anthropics/skills" }
    var isUnslop: Bool { !builtinVersion.isEmpty && source == "heydamir/unslop" }
    var isCommitPinnedBuiltin: Bool { isAnthropicDocuments || isUnslop }
    var isBuiltinCollection: Bool { isMattPocock || isAnthropicDocuments }
    var versionLabel: String {
        if isCommitPinnedBuiltin { return String(builtinVersion.prefix(10)) }
        if !builtinVersion.isEmpty { return "v" + builtinVersion }
        if !declaredVersion.isEmpty { return declaredVersion }
        return String(githubRevision.prefix(10))
    }

    // A package may ship new skills before the app has translations for them.
    var localizedSummary: String {
        guard !builtinVersion.isEmpty else { return summary }
        if source == "pbakaus/impeccable" { return String(localized: "library.skills.impeccable") }
        if isUnslop { return String(localized: "library.skills.unslop") }
        if source == "Veil" && name == "veil-skill-creator" { return String(localized: "library.skills.creator") }
        guard isMattPocock || isAnthropicDocuments else { return summary }
        return Bundle.main.localizedString(forKey: "library.skills.summary.\(name)", value: summary, table: nil)
    }
}

struct AgentEnvironmentSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    let setup: SetupStore
    @State private var console = false
    private var library: AgentLibraryModel { host.agentLibrary }
    private var resources: [Resource] { library.catalog.skills.map(Resource.skill) + library.catalog.servers.map(Resource.server) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                AgentTile(provider.driver, size: 36)
                Text(verbatim: VeilLabels.instance(provider)).font(.title2.weight(.semibold))
                Spacer()
                Button("agents.done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let error = library.error { Text(verbatim: error).foregroundStyle(VeilTheme.danger) }
            if let row = library.catalog.environments.first(where: { $0.instanceID == provider.id }) {
                if row.isolated {
                    Label("library.isolated", systemImage: "lock.shield").font(.headline)
                    Text(verbatim: row.home).font(.system(.caption, design: .monospaced)).textSelection(.enabled).foregroundStyle(.secondary)
                    Button("library.configure") {
                        Task {
                            if !setup.isRunning { await host.startSetup(instance: provider.id, action: .configure) }
                            console = true
                        }
                    }.buttonStyle(SecondaryCapsuleStyle())
                    Form {
                        Section {
                            grant("library.git", row, \.gitConfig)
                            grant("library.ssh", row, \.sshAgent)
                            grant("library.npm", row, \.npmConfig)
                        } header: { Text("library.grants") } footer: { Text("library.grants.hint") }
                        Section {
                            let list = resources.filter { $0.supported(row) && $0.isActiveAnywhere }
                            let service = library.catalog.builtinMcp
                            if service.instanceIds.contains(provider.id) {
                                LabeledContent {
                                    if !service.available { Text("library.builtin.unavailable").foregroundStyle(VeilTheme.warning) }
                                    else if service.tools.isEmpty { Text("library.builtin.noTools").foregroundStyle(VeilTheme.warning) }
                                    else { Text("library.builtin.automatic").foregroundStyle(.secondary) }
                                } label: {
                                    Label { Text("library.builtin") } icon: { MCPIcon(artwork: .mcpBuiltin, size: 18) }
                                }
                            } else if list.isEmpty { Text("library.none").foregroundStyle(.secondary) }
                            ForEach(list) { item in
                                Toggle(isOn: Binding(get: { !item.excluded.contains(provider.id) },
                                                     set: { _ in item.update(host, instance: provider.id) })) {
                                    switch item {
                                    case .skill(let skill):
                                        Label { Text(verbatim: skill.name) } icon: { Image(systemName: "doc.text") }
                                    case .server(let server):
                                        let entry = library.catalog.mcpCatalog.first { $0.compatID == server.compatID }
                                        Label { Text(verbatim: server.displayName(entry: entry)) } icon: {
                                            MCPIcon(artwork: server.artwork, size: 18)
                                        }
                                    }
                                }
                            }
                        } header: { Text("library.assignments") } footer: { Text("library.scope") }
                    }.formStyle(.grouped).disabled(library.saving)
                } else {
                    Text(verbatim: VeilLabels.error(VPVeilError(code: row.reason))).foregroundStyle(VeilTheme.warning)
                }
            } else if !library.loaded { ProgressView() }
            else { Text("library.no.compatible") }
            Spacer(minLength: 0)
        }
        .frame(width: 520, height: 500).padding(22)
        .loadAgentLibrary(from: host)
        .sheet(isPresented: $console) { SetupOutputSheet(provider: provider, setup: setup) }
    }

    private func grant(_ label: LocalizedStringKey, _ row: VPAgentEnvironment,
                       _ key: WritableKeyPath<VPAgentEnvironment, Bool>) -> some View {
        Toggle(label, isOn: Binding(get: { row[keyPath: key] }, set: { value in
            var changed = row
            changed[keyPath: key] = value
            Task { await library.save(host, .environmentPut, .with { $0.environment = changed }) }
        }))
    }
}
