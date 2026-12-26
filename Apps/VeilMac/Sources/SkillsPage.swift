import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VeilClientRuntime
import VeilProtocol
import VeilUI

private enum SkillFilter: CaseIterable {
    case all, enabled, disabled

    func title(in scope: SkillEditingScope) -> String.LocalizationValue {
        switch self {
        case .all: "library.skills.all"
        case .enabled: scope.isAgent ? "library.skills.scope.assigned" : "library.skills.enabled"
        case .disabled: scope.isAgent ? "library.skills.scope.unassigned" : "library.skills.disabled"
        }
    }

    func matches(_ skill: VPSkill, in scope: SkillEditingScope) -> Bool {
        self == .all || scope.isOn(skill) == (self == .enabled)
    }
}

extension SkillEditingScope {
    var isAgent: Bool {
        if case .agent = self { return true }
        return false
    }

    var projectID: String? {
        if case .project(let id) = self { return id }
        return nil
    }

    var icon: String {
        switch self {
        case .global: "globe"
        case .project: "folder"
        case .agent: "person.crop.circle"
        }
    }

    var hint: LocalizedStringKey {
        switch self {
        case .global: "library.enabled"
        case .project: "library.skills.scope.project_hint"
        case .agent: "library.skills.scope.agent_hint"
        }
    }
}

struct SkillPackageGroup: Identifiable {
    let id: String
    let name: String
    let repo: String
    let version: String
    let artwork: String
    let isBuiltin: Bool
    let summary: String?
    let skills: [VPSkill]

    var supportsUpdates: Bool { skills.contains(where: \.supportsUpdates) }
    var guide: SkillGuide? { skills.lazy.compactMap(SkillGuide.init(skill:)).first }
    func countLabel(in scope: SkillEditingScope) -> Text {
        let count = skills.filter(scope.isOn).count
        if scope.isAgent {
            return Text("library.skills.scope.assigned") + Text(verbatim: " \(count) / \(skills.count)")
        }
        return Text("library.skills.enabled_ratio \(count) \(skills.count)")
    }
}

private struct SkillCandidate: Identifiable {
    let skill: VPWorkspaceSkill
    let agent: String
    let folder: URL

    var id: String { folder.path }
}

struct SkillsPage: View {
    @Environment(HostStore.self) private var host
    @State private var scope = SkillEditingScope.global
    @State private var tab = SkillTab.scope
    @State private var search = ""
    @State private var filter = SkillFilter.all
    @State private var selection: String?
    @State private var selectedPackageID: String?
    @State private var expandedPackages: Set<String> = []
    @State private var removal: VPSkill?
    @State private var pendingImport: SkillCandidate?
    @State private var showDetail = false
    @State private var showUpdates = false
    @State private var showGitHub = false
    @State private var showMarket = false

    private var library: AgentLibraryModel { host.agentLibrary }

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                if showMarket {
                    Button { showMarket = false } label: {
                        Label("library.skills", systemImage: "chevron.left")
                    }.buttonStyle(.plain)
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    Text("library.skills.market").fontWeight(.medium)
                } else {
                    GlobalPageTitle(image: AgentLibrarySection.skills.icon, title: "library.skills")
                }
            } trailing: {
                if !showMarket {
                    ChromeButton("arrow.clockwise", help: "library.refresh") {
                        Task { await library.load(host) }
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { libraryActions }
                            .buttonStyle(SecondaryCapsuleStyle()).fixedSize()
                        Menu { libraryActions } label: {
                            Label("library.actions", systemImage: "ellipsis.circle")
                                .labelStyle(.iconOnly)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    }
                    Button { showMarket = true } label: {
                        Label("library.skills.market", systemImage: "storefront")
                    }.buttonStyle(PrimaryCapsuleStyle()).disabled(!library.loaded)
                }
            }
            .disabled(library.saving)
            Divider()
            if let error = library.error {
                Text(verbatim: error).foregroundStyle(VeilTheme.danger).textSelection(.enabled).padding(12)
            }
            if !library.loaded && library.error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showMarket {
                SkillMarketView { id in
                    selectedPackageID = nil
                    selection = id
                    filter = .all
                    search = ""
                    tab = .scope
                    showDetail = true
                    showMarket = false
                }
            } else if library.catalog.skills.isEmpty && !library.catalog.environments.contains(where: { !$0.importableSkills.isEmpty }) {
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
                selectedPackageID = nil
                selection = id
                search = ""
                filter = .all
                showDetail = true
            }
        }
        .sheet(isPresented: $showUpdates) {
            SkillUpdatesSheet(selection: $selection)
        }
        .onChange(of: selection) { _, newValue in
            if newValue != nil { selectedPackageID = nil }
        }
        .alert("library.import", isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }),
               presenting: pendingImport) { candidate in
            Button("library.import") { saveImport(path: candidate.folder.path) }
            Button("setup.confirm.cancel", role: .cancel) {}
        } message: { candidate in
            Text(verbatim: candidate.skill.name + "\n" + candidate.folder.path + "\n\n" + String(localized: "library.skills.import_confirm"))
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

    @ViewBuilder private var libraryActions: some View {
        if library.catalog.skills.contains(where: \.supportsUpdates) {
            Button { showUpdates = true } label: {
                Label("library.skills.updates", systemImage: "arrow.down.circle")
            }
        }
        Button { showGitHub = true } label: {
            Label("library.skills.github", systemImage: "link")
        }.disabled(!library.loaded)
        Button { importSkill() } label: {
            Label("library.import", systemImage: "plus")
        }.disabled(!library.loaded)
    }

    private func buildGroups(from allSkills: [VPSkill]) -> (standalone: [VPSkill], packages: [SkillPackageGroup]) {
        let sorted = allSkills.sorted { lhs, rhs in
            if lhs.isMattPocock != rhs.isMattPocock { return rhs.isMattPocock }
            if !lhs.builtinVersion.isEmpty != !rhs.builtinVersion.isEmpty { return !lhs.builtinVersion.isEmpty }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        var packages: [SkillPackageGroup] = []
        var groupedIDs: Set<String> = []

        let matt = sorted.filter(\.isMattPocock)
        if let first = matt.first {
            groupedIDs.formUnion(matt.map(\.id))
            packages.append(SkillPackageGroup(
                id: "mattpocock/skills",
                name: String(localized: "library.skills.matt"),
                repo: first.source,
                version: first.versionLabel,
                artwork: "mattpocock",
                isBuiltin: true,
                summary: String(localized: "library.skills.matt.summary"),
                skills: matt
            ))
        }

        let anthropicDocs = sorted.filter(\.isAnthropicDocuments)
        if let first = anthropicDocs.first {
            groupedIDs.formUnion(anthropicDocs.map(\.id))
            packages.append(SkillPackageGroup(
                id: "anthropics/skills",
                name: String(localized: "library.skills.anthropic_docs"),
                repo: first.source,
                version: first.versionLabel,
                artwork: "anthropic-docs",
                isBuiltin: true,
                summary: String(localized: "library.skills.anthropic_docs.summary"),
                skills: anthropicDocs
            ))
        }

        let githubByRepo = Dictionary(grouping: sorted.filter { !$0.isBuiltinCollection && !$0.githubURL.isEmpty }, by: \.source)
        for repo in githubByRepo.keys.sorted() {
            guard let items = githubByRepo[repo], items.count >= 2, let first = items.first else { continue }
            groupedIDs.formUnion(items.map(\.id))
            packages.append(SkillPackageGroup(
                id: repo,
                name: repo,
                repo: repo,
                version: first.versionLabel,
                artwork: first.name,
                isBuiltin: false,
                summary: nil,
                skills: items
            ))
        }

        let standalone = sorted.filter { !groupedIDs.contains($0.id) }
        return (standalone, packages)
    }

    private func matchesSearch(_ skill: VPSkill) -> Bool {
        search.isEmpty
            || skill.name.localizedCaseInsensitiveContains(search)
            || skill.summary.localizedCaseInsensitiveContains(search)
            || skill.source.localizedCaseInsensitiveContains(search)
            || (skill.isMattPocock && (String(localized: "library.skills.matt").localizedCaseInsensitiveContains(search)
                || "Matt Pocock".localizedCaseInsensitiveContains(search)))
            || (skill.isAnthropicDocuments && (String(localized: "library.skills.anthropic_docs").localizedCaseInsensitiveContains(search)
                || "Anthropic".localizedCaseInsensitiveContains(search)))
            || (!skill.builtinVersion.isEmpty && (skill.localizedSummary.localizedCaseInsensitiveContains(search)
                || skill.builtinVersion.localizedCaseInsensitiveContains(search)))
    }

    private var importCandidates: [SkillCandidate] {
        guard filter == .all, scope == .global else { return [] }
        return library.catalog.environments.flatMap { row -> [SkillCandidate] in
            let agent = host.shell.providers[row.instanceID].map { VeilLabels.instance($0) } ?? row.instanceID
            return row.importableSkills.compactMap { skill in
                guard search.isEmpty || skill.name.localizedCaseInsensitiveContains(search)
                    || skill.summary.localizedCaseInsensitiveContains(search)
                    || agent.localizedCaseInsensitiveContains(search) else { return nil }
                return SkillCandidate(skill: skill, agent: agent,
                                      folder: URL(fileURLWithPath: row.home).appendingPathComponent(skill.relativePath))
            }
        }
    }

    private var providers: [VPProviderInstance] {
        let ids = Set(library.catalog.environments.filter(\.skills).map(\.instanceID))
        return AgentOrder.sorted(ids.compactMap { host.shell.providers[$0] })
    }

    private var scopeName: String {
        switch scope {
        case .global: String(localized: "library.skills.scope.global")
        case .project(let id): host.shell.projects[id]?.displayName(in: host.shell.projects) ?? ""
        case .agent(let id): host.shell.providers[id].map { VeilLabels.instance($0) } ?? ""
        }
    }

    private var scopePicker: some View {
        let lookup = host.shell.projects
        let projects = lookup.values.sorted {
            $0.displayName(in: lookup).localizedStandardCompare($1.displayName(in: lookup)) == .orderedAscending
        }
        return Menu {
            Picker("library.skills.scope", selection: $scope) {
                Text("library.skills.scope.global").tag(SkillEditingScope.global)
                if !projects.isEmpty {
                    Section("sidebar.projects") {
                        ForEach(projects, id: \.id) { project in
                            Text(verbatim: project.displayName(in: lookup)).tag(SkillEditingScope.project(project.id))
                        }
                    }
                }
                if !providers.isEmpty {
                    Section("library.assignments") {
                        ForEach(providers, id: \.id) { provider in
                            Text(verbatim: VeilLabels.instance(provider)).tag(SkillEditingScope.agent(provider.id))
                        }
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: scope.icon)
                    .frame(width: 14)
                Text("library.skills.scope")
                    .fixedSize()
                Spacer(minLength: 4)
                Text(verbatim: scopeName)
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.horizontal, 9)
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(Text("library.skills.scope"))
        .accessibilityValue(Text(verbatim: scopeName))
        .help(Text(verbatim: scopeName))
        .disabled(library.saving)
        .onChange(of: scope) {
            tab = .scope
            filter = .all
        }
        .onChange(of: Set(lookup.keys), initial: true) { _, ids in
            if let id = scope.projectID, !ids.contains(id) { scope = .global }
        }
        .onChange(of: providers.map(\.id), initial: true) { _, ids in
            if case .agent(let id) = scope, !ids.contains(id) { scope = .global }
        }
    }

    private func columns(width: CGFloat) -> some View {
        let compact = width < 780
        let allGrouped = buildGroups(from: library.catalog.skills)
        let candidates = importCandidates
        let matches = library.catalog.skills.filter(matchesSearch)
        let visible = matches.filter { filter.matches($0, in: scope) }
        let visibleIDs = Set(visible.map(\.id))

        let standaloneVisible = allGrouped.standalone.filter { visibleIDs.contains($0.id) }
        let packageBySkillID: [String: SkillPackageGroup] = {
            var map: [String: SkillPackageGroup] = [:]
            for pkg in allGrouped.packages {
                for skill in pkg.skills { map[skill.id] = pkg }
            }
            return map
        }()

        let visiblePackages = allGrouped.packages.filter { pkg in
            pkg.skills.contains { visibleIDs.contains($0.id) }
        }
        let selectedPackage = filtering ? nil : visiblePackages.first { $0.id == selectedPackageID }
        // Prefer the first visible standalone skill, then the first package or search result.
        let firstPackage = visiblePackages.first
        let fallback = standaloneVisible.first ?? firstPackage.flatMap { pkg in
            filtering ? pkg.skills.first { visibleIDs.contains($0.id) } : nil
        }
        let currentSkill = selectedPackage == nil ? (visible.first { $0.id == selection } ?? fallback) : nil
        let currentPackage = selectedPackage ?? (currentSkill == nil ? firstPackage : nil)
        let hasInspector = currentPackage != nil || currentSkill != nil

        return HStack(spacing: 0) {
            if !compact || !showDetail || !hasInspector {
                VStack(spacing: 0) {
                    VStack(spacing: 8) {
                        scopePicker
                        LibrarySearchField(text: $search, placeholder: "library.search")
                        filterRow(matches: matches)
                    }
                    .padding(8)
                    Divider()

                    if visible.isEmpty && candidates.isEmpty {
                        if compact { noMatches }
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                if !candidates.isEmpty {
                                    treeSectionHeader("library.skills.importable").padding(.top, 4)
                                    ForEach(candidates) { candidate in candidateRow(candidate) }
                                }
                                if !standaloneVisible.isEmpty {
                                    treeSectionHeader("library.skills.standalone")
                                        .padding(.top, 4)
                                    ForEach(standaloneVisible, id: \.id) { skill in
                                        treeSkillRow(skill, compactRow: false, selected: !compact && currentSkill?.id == skill.id)
                                    }
                                }

                                if !visiblePackages.isEmpty {
                                    if filtering {
                                        ForEach(visiblePackages) { pkg in
                                            Text(verbatim: pkg.name)
                                                .font(.callout.weight(.semibold))
                                                .foregroundStyle(VeilTheme.secondaryText)
                                                .padding(.horizontal, 18).padding(.top, 10)
                                            ForEach(pkg.skills.filter { visibleIDs.contains($0.id) }, id: \.id) { skill in
                                                treeSkillRow(skill, compactRow: true, selected: !compact && currentSkill?.id == skill.id)
                                            }
                                        }
                                    } else {
                                        HStack {
                                            treeSectionHeader("library.skills.packages")
                                            Spacer()
                                            let allExpanded = visiblePackages.allSatisfy { expandedPackages.contains($0.id) }
                                            Button(allExpanded ? "library.skills.collapse_all" : "library.skills.expand_all") {
                                                expandedPackages = allExpanded ? [] : Set(visiblePackages.map(\.id))
                                            }
                                            .buttonStyle(.plain).font(.callout)
                                            .foregroundStyle(VeilTheme.link).padding(.trailing, 18)
                                        }
                                        .padding(.top, standaloneVisible.isEmpty ? 4 : 12)
                                        ForEach(visiblePackages) { pkg in
                                            let expanded = expandedPackages.contains(pkg.id)
                                            let containsCurrent = currentSkill.flatMap { packageBySkillID[$0.id] }?.id == pkg.id
                                            let selected = currentPackage?.id == pkg.id || (!expanded && containsCurrent)
                                            packageRow(pkg, isSelected: !compact && selected, expanded: expanded)
                                            if expanded {
                                                ForEach(pkg.skills, id: \.id) { skill in
                                                    treeSkillRow(skill, compactRow: true, selected: !compact && currentSkill?.id == skill.id)
                                                        .padding(.leading, 18)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.top, 4)
                            .padding(.bottom, 16)
                        }
                    }
                }
                .frame(width: compact ? width : 312)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(VeilTheme.surface.opacity(0.65))
            }

            if !compact {
                Divider()
                if !hasInspector {
                    if candidates.isEmpty { noMatches }
                    else { ContentUnavailableView("library.skills.importable", systemImage: "tray.and.arrow.down",
                                                  description: Text("library.skills.import_confirm")) }
                }
            }

            if hasInspector && (!compact || showDetail) {
                VStack(alignment: .leading, spacing: 0) {
                    if compact {
                        Button { showDetail = false } label: { Label("nav.back", systemImage: "chevron.left") }
                            .buttonStyle(.plain).padding([.top, .leading], 16)
                    }
                    if let pkg = currentPackage {
                        SkillPackageInspector(
                            package: pkg, scope: scope, scopeName: scopeName,
                            update: { showUpdates = true },
                            openSkill: { id in
                                selectedPackageID = nil
                                expandedPackages.insert(pkg.id)
                                selection = id
                                showDetail = true
                            },
                            setAll: { enabled in
                                let ids = Set(pkg.skills.map(\.id))
                                Task { [scope] in await library.setSkills(host, ids: ids, scope: scope, isOn: enabled) }
                            }
                        )
                        .id("pkg:\(pkg.id)")
                    } else if let current = currentSkill {
                        let parentPackage = packageBySkillID[current.id]
                        SkillInspector(
                            skill: current, scope: scope, providers: providers, tab: $tab,
                            parentPackage: parentPackage,
                            openPackage: parentPackage.map { pkg in
                                {
                                    selection = nil
                                    filter = .all
                                    search = ""
                                    selectedPackageID = pkg.id
                                    showDetail = true
                                }
                            },
                            replace: { importSkill(replacing: current.id) },
                            remove: { removal = current },
                            update: { showUpdates = true },
                            refreshed: {
                                selectedPackageID = nil
                                selection = $0
                            }
                        )
                        .id(current.id)
                    }
                }
            }
        }
        .onChange(of: currentSkill?.id) { _, id in
            if let id, let package = packageBySkillID[id], !filtering {
                expandedPackages.insert(package.id)
            }
        }
        .onChange(of: hasInspector) { _, present in
            if !present { showDetail = false }
        }
        .onChange(of: compact) { _, _ in showDetail = false }
    }

    private var noMatches: some View {
        ContentUnavailableView {
            Label("library.skills.no_matches", systemImage: "magnifyingglass")
        } actions: {
            Button("library.skills.reset") {
                filter = .all
                search = ""
            }
        }
    }

    private var filtering: Bool { !search.isEmpty || filter != .all }

    private func treeSectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.horizontal, 18)
    }

    private func candidateRow(_ candidate: SkillCandidate) -> some View {
        HStack(spacing: 8) {
            SkillArtwork(name: candidate.skill.name, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: candidate.skill.name).fontWeight(.medium).lineLimit(1)
                Text(verbatim: candidate.agent).font(.callout).foregroundStyle(VeilTheme.secondaryText).lineLimit(1)
            }
            .help(Text(verbatim: candidate.skill.summary + "\n" + candidate.folder.path))
            Spacer(minLength: 0)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([candidate.folder])
            } label: {
                Label("inspector.files.reveal", systemImage: "folder").labelStyle(.iconOnly)
            }
            .buttonStyle(.plain).help(Text("inspector.files.reveal"))
            Button("library.import") { pendingImport = candidate }
                .controlSize(.small).fixedSize().disabled(library.saving)
        }
        .padding(.horizontal, 18).padding(.vertical, 7)
    }

    private func packageRow(_ pkg: SkillPackageGroup, isSelected: Bool, expanded: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                selection = nil
                selectedPackageID = pkg.id
                expandedPackages.insert(pkg.id)
                showDetail = true
            } label: {
                HStack(spacing: 10) {
                    SkillArtwork(name: pkg.artwork, size: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: pkg.name).fontWeight(.medium).lineLimit(1)
                        pkg.countLabel(in: scope)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Button {
                if expanded { expandedPackages.remove(pkg.id) }
                else { expandedPackages.insert(pkg.id) }
            } label: {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 34, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: pkg.name) + Text(" ") + Text(expanded ? "library.skills.collapse" : "library.skills.expand"))
            .help(Text(expanded ? "library.skills.collapse" : "library.skills.expand"))
        }
        .modifier(SkillListRow(selected: isSelected))
    }

    private func treeSkillRow(_ skill: VPSkill, compactRow: Bool, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                selectedPackageID = nil
                selection = skill.id
                showDetail = true
            } label: {
                HStack(spacing: 10) {
                    SkillArtwork(name: skill.name, size: compactRow ? 22 : 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: skill.name).fontWeight(.medium).lineLimit(1)
                        if !compactRow && !skill.localizedSummary.isEmpty {
                            Text(verbatim: skill.localizedSummary)
                                .font(.callout).foregroundStyle(VeilTheme.secondaryText).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: skill.name + "\n" + skill.localizedSummary))
            .accessibilityAddTraits(selected ? .isSelected : [])

            Toggle(isOn: scope.binding(for: skill, host: host)) {
                Text(verbatim: skill.name + " · " + scopeName)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .fixedSize()
            .help(Text(scope.hint))
            .disabled(library.saving)
        }
        .modifier(SkillListRow(selected: selected))
    }

    private func filterRow(matches: [VPSkill]) -> some View {
        LibraryFilterBar {
            ForEach(SkillFilter.allCases, id: \.self) { state in
                Button {
                    filter = state
                } label: {
                    LibraryFilterSegment(
                        label: String(localized: state.title(in: scope)),
                        count: matches.filter { state.matches($0, in: scope) }.count,
                        active: filter == state
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(filter == state ? .isSelected : [])
            }
        }
    }

    private func importSkill(replacing id: String = "") {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.folder, .init(filenameExtension: "md") ?? .plainText]
        panel.message = String(localized: "library.skills.import_hint")
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saveImport(path: url.resolvingSymlinksInPath().path, replacing: id)
    }

    private func saveImport(path: String, replacing id: String = "") {
        let previous = Set(library.catalog.skills.map(\.id))
        Task {
            guard await library.save(host, .skillPut, .with { $0.id = id; $0.importPath = path }) else { return }
            selectedPackageID = nil
            selection = library.catalog.skills.first { !previous.contains($0.id) }?.id
            search = ""
            filter = .all
            showDetail = true
        }
    }
}

private struct SkillListRow: ViewModifier {
    let selected: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content.padding(.horizontal, 10).padding(.vertical, 7)
            .background(selected ? VeilTheme.accent.opacity(0.14) : hovering ? VeilTheme.rowHover : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .onHover { hovering = $0 }
            .padding(.horizontal, 8)
    }
}
