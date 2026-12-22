import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VeilClientRuntime
import VeilProtocol
import VeilUI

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

private struct SkillPackageGroup: Identifiable {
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
    var enabledCount: Int { skills.filter(\.enabled).count }
}

struct SkillsPage: View {
    @Environment(HostStore.self) private var host
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var search = ""
    @State private var filter = SkillFilter.all
    @State private var selection: String?
    @State private var selectedPackageID: String?
    @State private var expandedPackages: Set<String> = []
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

    private func columns(width: CGFloat) -> some View {
        let compact = width < 780
        let allGrouped = buildGroups(from: library.catalog.skills)
        let matches = library.catalog.skills.filter(matchesSearch)
        let visible = matches.filter(filter.matches)
        let visibleIDs = Set(visible.map(\.id))

        let standaloneVisible = allGrouped.standalone.filter { visibleIDs.contains($0.id) }
        let packageBySkillID: [String: SkillPackageGroup] = {
            var map: [String: SkillPackageGroup] = [:]
            for pkg in allGrouped.packages {
                for skill in pkg.skills { map[skill.id] = pkg }
            }
            return map
        }()

        let selectedPackage = selectedPackageID.flatMap { id in allGrouped.packages.first { $0.id == id } }
        let selectedSkill = selectedPackage == nil && !visible.isEmpty
            ? (visible.first { $0.id == selection } ?? visible.first)
            : nil
        let hasInspector = selectedPackage != nil || selectedSkill != nil

        return HStack(spacing: 0) {
            if !compact || !showDetail || !hasInspector {
                VStack(spacing: 10) {
                    VStack(spacing: 8) {
                        searchField
                        filterRow(matches: matches, packages: allGrouped.packages)
                    }
                    .padding(.horizontal, 12)

                    Divider()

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
                            LazyVStack(alignment: .leading, spacing: 2) {
                                if !standaloneVisible.isEmpty {
                                    treeSectionHeader("library.skills.standalone")
                                        .padding(.top, 4)
                                    ForEach(standaloneVisible, id: \.id) { skill in
                                        treeSkillRow(skill, indented: false, selected: !compact && selectedSkill?.id == skill.id)
                                    }
                                }

                                let visiblePackages = allGrouped.packages.filter { pkg in
                                    pkg.skills.contains { visibleIDs.contains($0.id) }
                                }
                                if !visiblePackages.isEmpty {
                                    treeSectionHeader("library.skills.packages")
                                        .padding(.top, standaloneVisible.isEmpty ? 4 : 12)
                                    ForEach(visiblePackages) { pkg in
                                        let items = pkg.skills.filter { visibleIDs.contains($0.id) }
                                        let isExpanded = !search.isEmpty || expandedPackages.contains(pkg.id)
                                        let isSelected = !compact && selectedPackage?.id == pkg.id

                                        packageRow(pkg, isExpanded: isExpanded, isSelected: isSelected)

                                        if isExpanded && !items.isEmpty {
                                            VStack(spacing: 1) {
                                                ForEach(items, id: \.id) { skill in
                                                    treeSkillRow(skill, indented: true, selected: !compact && selectedSkill?.id == skill.id)
                                                }
                                            }
                                            .overlay(alignment: .leading) {
                                                Rectangle()
                                                    .fill(VeilTheme.separator)
                                                    .frame(width: 1)
                                                    .padding(.leading, 22)
                                                    .padding(.vertical, 4)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.bottom, 16)
                        }
                    }
                }
                .padding(.top, 12)
                .frame(width: compact || !hasInspector ? width : 300)
            }

            if !compact && hasInspector { Divider() }

            if hasInspector && (!compact || showDetail) {
                VStack(alignment: .leading, spacing: 0) {
                    if compact {
                        Button { showDetail = false } label: { Label("nav.back", systemImage: "chevron.left") }
                            .buttonStyle(.plain).padding([.top, .leading], 16)
                    }
                    if let pkg = selectedPackage {
                        SkillPackageInspector(
                            package: pkg,
                            update: { showUpdates = true },
                            openSkill: { id in
                                selectedPackageID = nil
                                selection = id
                                showDetail = true
                            },
                            setAll: { enabled in
                                let ids = Set(pkg.skills.map(\.id))
                                Task { await library.setSkillsEnabled(host, ids: ids, enabled: enabled) }
                            }
                        )
                        .id("pkg:\(pkg.id)")
                    } else if let current = selectedSkill {
                        let parentPackage = packageBySkillID[current.id]
                        SkillInspector(
                            skill: current,
                            parentPackage: parentPackage,
                            openPackage: parentPackage.map { pkg in
                                {
                                    selection = nil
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
        .onChange(of: hasInspector) { _, present in
            if !present { showDetail = false }
        }
        .onChange(of: compact) { _, _ in showDetail = false }
    }

    private func treeSectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(VeilTheme.tertiaryText)
            .padding(.horizontal, 14)
            .padding(.bottom, 2)
    }

    private func packageRow(_ pkg: SkillPackageGroup, isExpanded: Bool, isSelected: Bool) -> some View {
        HStack(spacing: 4) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0)) {
                    if expandedPackages.contains(pkg.id) {
                        expandedPackages.remove(pkg.id)
                    } else {
                        expandedPackages.insert(pkg.id)
                    }
                }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 18, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(isExpanded ? "library.skills.collapse_all" : "library.skills.expand_all"))

            Button {
                selection = nil
                selectedPackageID = pkg.id
                showDetail = true
            } label: {
                HStack(spacing: 7) {
                    SkillArtwork(name: pkg.artwork, size: 20)
                    Text(verbatim: pkg.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(verbatim: "\(pkg.enabledCount)/\(pkg.skills.count)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(isSelected ? VeilTheme.accent : VeilTheme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(isSelected ? VeilTheme.accent.opacity(0.14) : VeilTheme.surface, in: Capsule())
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .padding(.horizontal, 8)
        .background(isSelected ? VeilTheme.accent.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 6)
    }

    private func treeSkillRow(_ skill: VPSkill, indented: Bool, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                selectedPackageID = nil
                selection = skill.id
                showDetail = true
            } label: {
                HStack(spacing: 8) {
                    SkillArtwork(name: skill.name, size: 20)
                    Text(verbatim: skill.name)
                        .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                        .foregroundStyle(skill.enabled ? VeilTheme.primaryText : VeilTheme.secondaryText)
                        .lineLimit(1)
                    if !skill.projectOverrides.isEmpty {
                        Circle()
                            .fill(VeilTheme.accent)
                            .frame(width: 4.5, height: 4.5)
                            .help(Text("library.project_overrides.badge \(skill.projectOverrides.count)"))
                    }
                    Spacer(minLength: 4)
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])

            Button {
                Resource.skill(skill).update(host, enabled: !skill.enabled)
            } label: {
                Circle()
                    .fill(skill.enabled ? Color.green : VeilTheme.tertiaryText.opacity(0.45))
                    .frame(width: 7, height: 7)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(library.saving)
            .help(Text("library.enabled"))
            .accessibilityLabel(Text(skill.enabled ? "library.skills.enabled" : "library.skills.disabled"))
        }
        .padding(.leading, indented ? 34 : 14)
        .padding(.trailing, 8)
        .background(selected ? VeilTheme.accent.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 6)
    }

    private func filterRow(matches: [VPSkill], packages: [SkillPackageGroup]) -> some View {
        HStack(spacing: 5) {
            ForEach(SkillFilter.allCases, id: \.self) { state in
                let isSelected = filter == state
                let count = matches.filter(state.matches).count
                Button {
                    filter = state
                } label: {
                    Text(verbatim: "\(String(localized: state.title)) \(count)")
                        .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? VeilTheme.accent : VeilTheme.secondaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(isSelected ? VeilTheme.accent.opacity(0.12) : VeilTheme.surface, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 2)
            if !packages.isEmpty {
                let anyExpanded = !expandedPackages.isEmpty
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0)) {
                        expandedPackages = anyExpanded ? [] : Set(packages.map(\.id))
                    }
                } label: {
                    Image(systemName: anyExpanded ? "chevron.up.chevron.down" : "arrow.up.and.down.text.horizontal")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 24, height: 22)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(Text(anyExpanded ? "library.skills.collapse_all" : "library.skills.expand_all"))
                .accessibilityLabel(Text(anyExpanded ? "library.skills.collapse_all" : "library.skills.expand_all"))
            }
        }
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
            selectedPackageID = nil
            selection = library.catalog.skills.first { !previous.contains($0.id) }?.id
            search = ""
            filter = .all
            showDetail = true
        }
    }
}

private struct SkillPackageInspector: View {
    @Environment(HostStore.self) private var host
    let package: SkillPackageGroup
    let update: () -> Void
    let openSkill: (String) -> Void
    let setAll: (Bool) -> Void

    private var library: AgentLibraryModel { host.agentLibrary }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 14) {
                    SkillArtwork(name: package.artwork, size: 54)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(verbatim: package.name).font(.title2.bold()).textSelection(.enabled)
                            if package.isBuiltin {
                                Text("library.skills.builtin")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(VeilTheme.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(VeilTheme.accent.opacity(0.1), in: Capsule())
                            }
                        }
                        Text(verbatim: package.version.isEmpty ? package.repo : "\(package.repo) · \(package.version)")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    if package.supportsUpdates {
                        Button(action: update) {
                            Label("library.skills.updates.check", systemImage: "arrow.triangle.2.circlepath")
                        }.buttonStyle(SecondaryCapsuleStyle()).disabled(library.saving)
                    }
                }

                if let summary = package.summary {
                    Text(verbatim: summary)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("library.skills.enabled_ratio \(package.enabledCount) \(package.skills.count)")
                                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            GeometryReader { proxy in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(VeilTheme.separator)
                                    Capsule()
                                        .fill(VeilTheme.accent)
                                        .frame(width: package.skills.isEmpty ? 0 : proxy.size.width * CGFloat(package.enabledCount) / CGFloat(package.skills.count))
                                }
                            }
                            .frame(maxWidth: 190, maxHeight: 5)
                            .frame(height: 5)
                        }
                        Spacer(minLength: 8)
                        Button("library.skills.enable_all") { setAll(true) }
                            .buttonStyle(SecondaryCapsuleStyle())
                            .disabled(library.saving || package.enabledCount == package.skills.count)
                        Button("library.skills.disable_all") { setAll(false) }
                            .buttonStyle(SecondaryCapsuleStyle())
                            .disabled(library.saving || package.enabledCount == 0)
                    }
                    .padding(14)
                    .background(VeilTheme.surface.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))

                    if let guide = package.guide {
                        SkillGuideButton(guide: guide)
                    }
                }

                Divider()

                Text("library.skills.package_skills").font(.headline)

                LazyVGrid(columns: [
                    GridItem(.adaptive(minimum: 250, maximum: 420), spacing: 10),
                ], spacing: 10) {
                    ForEach(package.skills, id: \.id) { skill in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 9) {
                                Button { openSkill(skill.id) } label: {
                                    HStack(spacing: 9) {
                                        SkillArtwork(name: skill.name, size: 28)
                                        Text(verbatim: skill.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(skill.enabled ? VeilTheme.primaryText : VeilTheme.secondaryText)
                                            .lineLimit(1)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Spacer(minLength: 4)
                                Toggle("library.enabled", isOn: Binding(get: { skill.enabled }, set: { Resource.skill(skill).update(host, enabled: $0) }))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    .disabled(library.saving)
                            }
                            Text(verbatim: skill.localizedSummary)
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(11)
                        .background(
                            skill.enabled ? VeilTheme.surface.opacity(0.65) : VeilTheme.surface.opacity(0.3),
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(VeilTheme.separator, lineWidth: 1)
                        )
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SkillInspector: View {
    @Environment(HostStore.self) private var host
    let skill: VPSkill
    var parentPackage: SkillPackageGroup?
    var openPackage: (() -> Void)?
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
                if let parentPackage, let openPackage {
                    Button(action: openPackage) {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left").font(.system(size: 10.5, weight: .semibold))
                            SkillArtwork(name: parentPackage.artwork, size: 15)
                            Text(verbatim: parentPackage.name)
                            Text("library.skills.package_overview")
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 14) {
                    SkillArtwork(name: skill.name, size: 54)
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
