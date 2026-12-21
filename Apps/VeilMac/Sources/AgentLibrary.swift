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

    static func message(_ error: Error) -> String {
        VeilLabels.error((error as? VPRemoteError)?.error ?? VPVeilError(code: VPErrorCode.connectionClosed))
    }
}

private enum Resource: Identifiable {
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

private enum SkillFilter: CaseIterable {
    case all, enabled, disabled

    var title: String.LocalizationValue {
        switch self {
        case .all: "library.skills.all"
        case .enabled: "library.skills.enabled"
        case .disabled: "library.skills.disabled"
        }
    }

    func matches(_ skill: VPSkill) -> Bool {
        self == .all || skill.enabled == (self == .enabled)
    }
}

extension VPSkill {
    var supportsUpdates: Bool { !builtinVersion.isEmpty || !githubURL.isEmpty }
    var versionLabel: String {
        if !builtinVersion.isEmpty { return "v" + builtinVersion }
        if !declaredVersion.isEmpty { return declaredVersion }
        return String(githubRevision.prefix(10))
    }
    var isMattPocock: Bool { !builtinVersion.isEmpty && source == "mattpocock/skills" }

    // A package may ship new skills before the app has translations for them.
    var localizedSummary: String {
        guard !builtinVersion.isEmpty else { return summary }
        if source == "pbakaus/impeccable" { return String(localized: "library.skills.impeccable") }
        guard isMattPocock else { return summary }
        return Bundle.main.localizedString(forKey: "library.skills.summary.\(name)", value: summary, table: nil)
    }
}

private struct SkillsPage: View {
    @Environment(HostStore.self) private var host
    @State private var search = ""
    @State private var filter = SkillFilter.all
    @State private var selection: String?
    @State private var removal: VPSkill?
    @State private var showDetail = false
    @State private var showUpdates = false
    @State private var showGitHub = false

    private var library: AgentLibraryModel { host.agentLibrary }

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                GlobalPageTitle(image: AgentLibrarySection.skills.icon, title: "library.skills")
            } trailing: {
                ChromeButton("arrow.clockwise", help: "library.refresh") {
                    Task { await library.load(host) }
                }
                if library.catalog.skills.contains(where: \.supportsUpdates) {
                    Button { showUpdates = true } label: {
                        Label("library.skills.updates", systemImage: "arrow.down.circle")
                            .labelStyle(.titleAndIcon)
                    }.buttonStyle(SecondaryCapsuleStyle())
                }
                Button { showGitHub = true } label: {
                    Label("library.skills.github", systemImage: "link")
                }.buttonStyle(SecondaryCapsuleStyle()).disabled(!library.loaded)
                Button { importSkill() } label: {
                    Label("library.import", systemImage: "plus")
                }.buttonStyle(PrimaryCapsuleStyle()).disabled(!library.loaded)
            }
            .disabled(library.saving)
            Divider()
            if let error = library.error {
                Text(verbatim: error).foregroundStyle(VeilTheme.danger).textSelection(.enabled).padding(12)
            }
            if !library.loaded && library.error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if library.catalog.skills.isEmpty {
                ContentUnavailableView {
                    Label("library.skills.empty", systemImage: "puzzlepiece.extension")
                } description: { Text("library.skills.hint") }
            } else {
                GeometryReader { proxy in
                    columns(width: proxy.size.width)
                }
            }
        }
        .disabled(!host.isConnected)
        .loadAgentLibrary(from: host)
        .sheet(isPresented: $showGitHub) {
            GitHubSkillSheet { id in
                selection = id
                search = ""
                filter = .all
                showDetail = true
            }
        }
        .sheet(isPresented: $showUpdates) {
            SkillUpdatesSheet(selection: $selection)
        }
        .alert("library.remove.title", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { skill in
            Button("library.remove", role: .destructive) {
                Task {
                    if await library.save(host, .skillDelete, .with { $0.id = skill.id }) {
                        showDetail = false
                    }
                }
            }
            Button("setup.confirm.cancel", role: .cancel) {}
        } message: { skill in Text("library.remove.detail \(skill.name)") }
    }

    private func columns(width: CGFloat) -> some View {
        let compact = width < 780
        let matches = library.catalog.skills.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.summary.localizedCaseInsensitiveContains(search)
                || $0.source.localizedCaseInsensitiveContains(search)
                || ($0.isMattPocock && "Matt Pocock".localizedCaseInsensitiveContains(search))
                || (!$0.builtinVersion.isEmpty && ($0.localizedSummary.localizedCaseInsensitiveContains(search)
                    || $0.builtinVersion.localizedCaseInsensitiveContains(search)))
        }.sorted { lhs, rhs in
            if lhs.isMattPocock != rhs.isMattPocock { return rhs.isMattPocock }
            return !lhs.builtinVersion.isEmpty && rhs.builtinVersion.isEmpty
        }
        let visible = matches.filter(filter.matches)
        let current = visible.first { $0.id == selection } ?? visible.first
        return HStack(spacing: 0) {
            if !compact || !showDetail || current == nil {
                VStack(spacing: 12) {
                    controls(matches)
                    if visible.isEmpty {
                        ContentUnavailableView {
                            Label("library.skills.no_matches", systemImage: "magnifyingglass")
                        } actions: {
                            Button("library.skills.reset") {
                                filter = .all
                                search = ""
                            }
                        }
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 2, pinnedViews: [.sectionHeaders]) {
                                ForEach(visible.filter { !$0.isMattPocock }, id: \.id) { skill in
                                    row(skill, selected: !compact && current?.id == skill.id)
                                }
                                let collection = visible.filter(\.isMattPocock)
                                if let first = collection.first {
                                    Section {
                                        ForEach(collection, id: \.id) { skill in
                                            row(skill, selected: !compact && current?.id == skill.id)
                                        }
                                    } header: {
                                        HStack(spacing: 8) {
                                            SkillArtwork(name: "mattpocock", size: 20)
                                            Text("library.skills.matt").font(.headline)
                                            Text(verbatim: String(collection.count)).foregroundStyle(.secondary)
                                            Spacer()
                                            Text("library.skills.version \(first.builtinVersion)").monospacedDigit()
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(.horizontal, 14).padding(.vertical, 10)
                                        .background(VeilTheme.background)
                                    }
                                }
                            }.padding(.horizontal, 12)
                        }
                    }
                }
                .padding(.top, 16)
                .frame(width: compact || visible.isEmpty ? width : min(560, width * 0.49))
            }
            if !compact && current != nil { Divider() }
            if let current, !compact || showDetail {
                VStack(alignment: .leading, spacing: 0) {
                    if compact {
                        Button { showDetail = false } label: { Label("nav.back", systemImage: "chevron.left") }
                            .buttonStyle(.plain).padding([.top, .leading], 16)
                    }
                    SkillInspector(skill: current, replace: { importSkill(replacing: current.id) },
                                   remove: { removal = current }, update: { showUpdates = true },
                                   refreshed: { selection = $0 })
                        .id(current.id)
                }
            }
        }
        .onChange(of: current?.id) { _, id in
            if id == nil { showDetail = false }
        }
        .onChange(of: compact) { _, _ in showDetail = false }
    }

    private func controls(_ matches: [VPSkill]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                searchField.frame(minWidth: 170)
                filters(matches).fixedSize()
            }
            VStack(spacing: 10) {
                searchField
                filters(matches)
            }
        }.padding(.horizontal, 18)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("library.search", text: $search).textFieldStyle(.plain)
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(Text("library.clear"))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8))
    }

    private func filters(_ matches: [VPSkill]) -> some View {
        Picker("library.enabled", selection: $filter) {
            ForEach(SkillFilter.allCases, id: \.self) { state in
                Text(verbatim: "\(String(localized: state.title))  \(matches.filter(state.matches).count)").tag(state)
            }
        }.labelsHidden().pickerStyle(.segmented).help(Text("library.scope"))
    }

    private func row(_ skill: VPSkill, selected: Bool) -> some View {
        HStack(spacing: 12) {
            Button {
                selection = skill.id
                showDetail = true
            } label: {
                HStack(spacing: 13) {
                    SkillIcon(skill: skill, size: 42)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 7) {
                            Text(verbatim: skill.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                            if !skill.builtinVersion.isEmpty && !skill.isMattPocock {
                                Text("library.skills.builtin").font(.caption.weight(.medium)).foregroundStyle(VeilTheme.accent)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(VeilTheme.accent.opacity(0.1), in: Capsule())
                            }
                            if !skill.versionLabel.isEmpty && !skill.isMattPocock {
                                Text(verbatim: skill.versionLabel).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        Text(verbatim: skill.localizedSummary).foregroundStyle(.secondary).lineLimit(2)
                        if !skill.projectOverrides.isEmpty {
                            Text("library.project_overrides.badge \(skill.projectOverrides.count)").font(.caption).foregroundStyle(VeilTheme.accent)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 16).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            Toggle("library.enabled", isOn: Binding(get: { skill.enabled }, set: { Resource.skill(skill).update(host, enabled: $0) }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(library.saving).help(Text("library.enabled"))
        }
        .padding(.horizontal, 14)
        .background(selected ? VeilTheme.accent.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .bottom) { if !selected { Divider().padding(.leading, 69) } }
    }

    private func importSkill(replacing id: String = "") {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.folder, .init(filenameExtension: "md") ?? .plainText]
        panel.message = String(localized: "library.skills.import_hint")
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.resolvingSymlinksInPath().path
        let previous = Set(library.catalog.skills.map(\.id))
        Task {
            guard await library.save(host, .skillPut, .with { $0.id = id; $0.importPath = path }) else { return }
            selection = library.catalog.skills.first { !previous.contains($0.id) }?.id
            search = ""
            filter = .all
            showDetail = true
        }
    }
}

private struct SkillIcon: View {
    let skill: VPSkill
    let size: CGFloat

    private var artwork: (String, Color) {
        let words = Set(skill.name.lowercased().split { !$0.isLetter })
        if words.contains("tdd") { return ("checkmark.seal", .green) }
        if words.contains("bugs") { return ("ladybug", .orange) }
        if words.contains("grill") || words.contains("ask") { return ("bubble.left.and.bubble.right", .teal) }
        if words.contains("handoff") { return ("arrow.left.arrow.right", .blue) }
        if words.contains("domain") || words.contains("codebase") { return ("square.3.layers.3d", .indigo) }
        if words.contains("impeccable") { return ("paintpalette", .indigo) }
        if !words.isDisjoint(with: ["code", "review", "git"]) { return ("chevron.left.forwardslash.chevron.right", .purple) }
        if !words.isDisjoint(with: ["release", "notes", "docs"]) { return ("doc.text", .green) }
        if !words.isDisjoint(with: ["design", "ui", "web"]) { return ("desktopcomputer", .blue) }
        if words.contains("pdf") { return ("doc.richtext", .orange) }
        if words.contains("test") { return ("testtube.2", .pink) }
        if words.contains("translate") { return ("character.bubble", .yellow) }
        return ("puzzlepiece.extension", .indigo)
    }

    var body: some View {
        if !skill.builtinVersion.isEmpty {
            SkillArtwork(name: skill.name, size: size)
        } else {
            let (symbol, tint) = artwork
            Image(systemName: symbol).font(.system(size: size * 0.46, weight: .medium)).foregroundStyle(tint)
                .frame(width: size, height: size).background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.25))
        }
    }
}

private struct SkillInspector: View {
    @Environment(HostStore.self) private var host
    let skill: VPSkill
    let replace: () -> Void
    let remove: () -> Void
    let update: () -> Void
    let refreshed: (String) -> Void
    @State private var source = false
    @State private var markdown: String?
    @State private var failure: String?
    private var library: AgentLibraryModel { host.agentLibrary }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    SkillIcon(skill: skill, size: 54)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: skill.name).font(.title2.bold()).textSelection(.enabled)
                        HStack(spacing: 6) {
                            Circle().fill(skill.enabled ? Color.green : Color.secondary).frame(width: 7, height: 7)
                            Text(skill.enabled ? "library.skills.enabled" : "library.skills.disabled").foregroundStyle(.secondary)
                        }.help(Text("library.enabled"))
                    }
                    Spacer()
                    if skill.builtinVersion.isEmpty {
                        Menu {
                            Button("library.replace", action: replace)
                            Button("library.remove", role: .destructive, action: remove)
                        } label: { Image(systemName: "ellipsis.circle").font(.title2) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel(Text("library.actions")).disabled(library.saving)
                    } else {
                        Text("library.skills.builtin").foregroundStyle(.secondary)
                    }
                }
                if !skill.builtinVersion.isEmpty {
                    Text(verbatim: skill.localizedSummary).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                metadata
                Divider()
                HStack {
                    Label { Text("library.skills.document").font(.headline) } icon: { Image(systemName: "doc.text") }
                    Spacer()
                    Picker("library.preview", selection: $source) {
                        Text("inspector.files.mode.preview").tag(false)
                        Text("inspector.files.mode.source").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                if let failure {
                    Text(verbatim: failure).foregroundStyle(VeilTheme.danger)
                    Button("library.refresh") { Task { await loadPreview() } }
                } else if let markdown {
                    if source {
                        Text(verbatim: markdown).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                            .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 8))
                    } else {
                        MarkdownView(previewBody(markdown)).textSelection(.enabled)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: library.catalog.revision) { await loadPreview() }
    }

    private func loadPreview() async {
        do {
            let result: VPSkillPreview = try await host.request(.skillPreview, VPLibraryRequest.with { $0.id = skill.id })
            guard !Task.isCancelled else { return }
            failure = nil
            markdown = result.markdown
        } catch {
            if !Task.isCancelled { failure = AgentLibraryModel.message(error) }
        }
    }

    // Keep the YAML header intact in source mode only.
    private func previewBody(_ text: String) -> String {
        guard text.hasPrefix("---") else { return text }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return text }
        return lines.dropFirst(end + 1).joined(separator: "\n")
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 11) {
            if !skill.supportsUpdates {
                LabeledContent("library.source") { Text(verbatim: skill.source).textSelection(.enabled) }
                if !skill.versionLabel.isEmpty { Text(verbatim: skill.versionLabel).foregroundStyle(.secondary) }
            } else {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: skill.source).font(.callout.weight(.medium)).textSelection(.enabled)
                        Text(verbatim: skill.versionLabel).monospacedDigit().foregroundStyle(.secondary)
                        if !skill.githubURL.isEmpty, let link = URL(string: "https://github.com/\(skill.source)/tree/\(skill.githubRevision)") {
                            Link(destination: link.appendingPathComponent(skill.githubFolder)) {
                                Text(verbatim: (skill.githubFolder.isEmpty ? "/" : skill.githubFolder) + " · " + skill.githubRevision.prefix(10))
                            }.font(.caption)
                        }
                    }
                    Spacer()
                    Button(action: update) {
                        Label("library.skills.updates.check", systemImage: "arrow.triangle.2.circlepath")
                    }.buttonStyle(SecondaryCapsuleStyle()).disabled(library.saving)
                }
                if let guide = SkillGuide(skill: skill) {
                    SkillGuideButton(guide: guide)
                }
            }
            if !skill.sourcePath.isEmpty {
                Divider()
                LabeledContent("library.source_path") {
                    Text(verbatim: (skill.sourcePath as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle).help(skill.sourcePath)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(skill.sourcePath, forType: .string)
                    } label: { Label("agents.copy_path", systemImage: "doc.on.doc") }
                    .labelStyle(.iconOnly).buttonStyle(.plain).help(Text("agents.copy_path"))
                }
            }
            Divider()
            DisclosureGroup {
                assignments
            } label: {
                HStack {
                    Text("library.skills.scope")
                    Spacer()
                    if skill.projectOverrides.isEmpty {
                        Text("board.project.all").foregroundStyle(.secondary)
                    } else {
                        Text("library.project_overrides.badge \(skill.projectOverrides.count)").foregroundStyle(.secondary)
                    }
                }
            }
            if !skill.sourcePath.isEmpty {
                Button {
                    Task {
                        let previous = Set(library.catalog.skills.map(\.id))
                        if await library.save(host, .skillPut, .with {
                            $0.id = skill.id
                            $0.refreshFromSource = true
                        }), let replacement = library.catalog.skills.first(where: { !previous.contains($0.id) }) {
                            refreshed(replacement.id)
                        }
                    }
                } label: { Label("library.refresh_source", systemImage: "arrow.triangle.2.circlepath") }
                .buttonStyle(SecondaryCapsuleStyle()).disabled(library.saving)
            }
        }
    }

    private var assignments: some View {
        let item = Resource.skill(skill)
        let ids = Set(library.catalog.environments.filter(\.skills).map(\.instanceID))
        let providers = AgentOrder.sorted(ids.compactMap { host.shell.providers[$0] })
        return VStack(alignment: .leading, spacing: 10) {
            Text("library.scope").foregroundStyle(.secondary)
            Text("library.assignments").font(.headline)
            if providers.isEmpty { Text("library.no.compatible").foregroundStyle(.secondary) }
            ForEach(providers, id: \.id) { provider in
                Toggle(isOn: Binding(get: { !item.excluded.contains(provider.id) },
                                     set: { _ in item.update(host, instance: provider.id) })) {
                    Text(verbatim: VeilLabels.instance(provider))
                }.toggleStyle(.checkbox).disabled(!skill.isActiveAnywhere)
            }
            ProjectOverridesEditor(globalEnabled: skill.enabled, overrides: skill.projectOverrides,
                                   projects: Array(host.shell.projects.values), disabled: library.saving,
                                   onChange: { item.update(host, projectOverrides: $0) })
        }.padding(.vertical, 10).disabled(library.saving)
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
