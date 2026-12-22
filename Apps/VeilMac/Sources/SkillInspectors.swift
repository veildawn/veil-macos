import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension SkillEditingScope {
    @MainActor
    func binding(for skill: VPSkill, host: HostStore) -> Binding<Bool> {
        Binding(
            get: { isOn(skill) },
            set: { value in
                Task { await host.agentLibrary.setSkills(host, ids: [skill.id], scope: self, isOn: value) }
            }
        )
    }
}

private struct SkillHeader<Controls: View>: View {
    let artwork: String
    let name: String
    let source: String
    let version: String
    let builtin: Bool
    let summary: String?
    @ViewBuilder let controls: Controls

    private var byline: String {
        [builtin ? String(localized: "library.skills.builtin") : "", source, version]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 15) {
            SkillArtwork(name: artwork, size: 58)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Text(verbatim: name)
                        .font(.system(size: 21, weight: .semibold))
                        .textSelection(.enabled).lineLimit(2).help(name)
                    Spacer(minLength: 0)
                    controls
                }
                if !byline.isEmpty {
                    Text(verbatim: byline)
                        .font(.callout.monospacedDigit()).foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1).truncationMode(.middle).help(byline).textSelection(.enabled)
                }
                if let summary, !summary.isEmpty {
                    Text(verbatim: summary)
                        .lineLimit(3).lineSpacing(2).help(summary).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 3)
                }
            }
        }
    }
}

private struct SkillActions: View {
    @Environment(HostStore.self) private var host
    let guide: SkillGuide?
    let supportsUpdates: Bool
    let update: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            if let guide { SkillGuideButton(guide: guide) }
            if supportsUpdates {
                Button(action: update) {
                    Label("library.skills.updates.check", systemImage: "arrow.triangle.2.circlepath")
                }
                .help(Text("library.skills.updates.check"))
                .disabled(host.agentLibrary.saving)
            }
        }
        .buttonStyle(.plain)
        .font(.callout.weight(.medium))
        .foregroundStyle(VeilTheme.secondaryText)
        .fixedSize()
    }
}

struct SkillPackageInspector: View {
    @Environment(HostStore.self) private var host
    let package: SkillPackageGroup
    let scope: SkillEditingScope
    let scopeName: String
    let update: () -> Void
    let openSkill: (String) -> Void
    let setAll: (Bool) -> Void

    private var library: AgentLibraryModel { host.agentLibrary }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SkillHeader(artwork: package.artwork, name: package.name, source: package.repo,
                        version: package.version, builtin: package.isBuiltin, summary: package.summary) {
                ViewThatFits(in: .horizontal) {
                    actions
                    actions.labelStyle(.iconOnly)
                }
            }
            .padding(.bottom, 22)
            if scope != .global {
                Label(scopeName, systemImage: scope.icon)
                    .lineLimit(1).font(.callout).foregroundStyle(.secondary).padding(.bottom, 6)
            }
            HStack(spacing: 12) {
                package.countLabel(in: scope).font(.headline.monospacedDigit())
                Spacer(minLength: 0)
                let count = package.skills.filter(scope.isOn).count
                Button(scope.isAgent ? "library.skills.scope.assign_all" : "library.skills.enable_all") { setAll(true) }
                    .disabled(library.saving || count == package.skills.count)
                Button(scope.isAgent ? "library.skills.scope.unassign_all" : "library.skills.disable_all") { setAll(false) }
                    .disabled(library.saving || count == 0)
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .padding(.bottom, 12)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(package.skills, id: \.id) { skill in
                        Button { openSkill(skill.id) } label: { row(skill) }
                            .buttonStyle(.plain)
                        Divider().padding(.leading, 44)
                    }
                }
            }
        }
        .frame(maxWidth: 860)
        .padding(.horizontal, 26).padding(.top, 26)
        .frame(maxWidth: .infinity)
    }

    private func row(_ skill: VPSkill) -> some View {
        HStack(spacing: 12) {
            SkillArtwork(name: skill.name, size: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: skill.name).fontWeight(.semibold)
                Text(verbatim: skill.localizedSummary)
                    .font(.callout).foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2).help(skill.localizedSummary)
            }
            Spacer(minLength: 0)
            if scope.isOn(skill) {
                Label(scope.isAgent ? "library.skills.scope.assigned" : "library.skills.enabled", systemImage: "checkmark")
                    .font(.callout.weight(.medium)).foregroundStyle(VeilTheme.added).fixedSize()
            }
            Image(systemName: "chevron.right").font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private var actions: some View {
        SkillActions(guide: package.guide, supportsUpdates: package.supportsUpdates, update: update)
    }
}

enum SkillTab: CaseIterable {
    case scope, preview, source

    var title: LocalizedStringKey {
        switch self {
        case .preview: "library.skills.document"
        case .source: "inspector.files.mode.source"
        case .scope: "library.skills.scope"
        }
    }

    var icon: String {
        switch self {
        case .preview: "doc.text"
        case .source: "chevron.left.forwardslash.chevron.right"
        case .scope: "slider.horizontal.3"
        }
    }
}

struct SkillInspector: View {
    @Environment(HostStore.self) private var host
    let skill: VPSkill
    let scope: SkillEditingScope
    let providers: [VPProviderInstance]
    @Binding var tab: SkillTab
    var parentPackage: SkillPackageGroup?
    var openPackage: (() -> Void)?
    let replace: () -> Void
    let remove: () -> Void
    let update: () -> Void
    let refreshed: (String) -> Void
    @State private var markdown: String?
    @State private var failure: String?
    private var library: AgentLibraryModel { host.agentLibrary }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let parentPackage, let openPackage {
                Button(action: openPackage) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                        Text(verbatim: parentPackage.name).lineLimit(1)
                        Text("library.skills.package_overview")
                    }
                    .font(.callout.weight(.medium)).foregroundStyle(VeilTheme.link)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 14)
            }
            SkillHeader(artwork: skill.name, name: skill.name, source: skill.source,
                        version: skill.versionLabel, builtin: !skill.builtinVersion.isEmpty,
                        summary: skill.localizedSummary) {
                if skill.builtinVersion.isEmpty {
                    Menu {
                        Button("library.replace", action: replace)
                        Button("library.remove", role: .destructive, action: remove)
                    } label: { Image(systemName: "ellipsis.circle").font(.title2) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(Text("library.actions")).disabled(library.saving)
                }
            }
            sourceDetails
            ViewThatFits(in: .horizontal) {
                HStack { tabs; Spacer(minLength: 16); actions }
                HStack { tabs; Spacer(minLength: 8); actions.labelStyle(.iconOnly) }
                VStack(alignment: .leading) { actions; tabs }
            }
            .padding(.top, 16)
            .overlay(alignment: .bottom) { Divider() }

            ScrollView {
                tabContent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 20)
            }
            .id(tab)
            .id(scope)
        }
        .frame(maxWidth: 800)
        .padding(.horizontal, 26).padding(.top, 26)
        .frame(maxWidth: .infinity)
        .task(id: tab == .scope ? nil : library.catalog.revision) {
            if tab != .scope { await loadPreview() }
        }
    }

    private var actions: some View {
        SkillActions(guide: SkillGuide(skill: skill), supportsUpdates: skill.supportsUpdates, update: update)
    }

    private var tabs: some View {
        HStack(spacing: 20) {
            ForEach(SkillTab.allCases, id: \.self) { item in
                let selected = tab == item
                Button { tab = item } label: {
                    Label(item.title, systemImage: item.icon)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? VeilTheme.link : VeilTheme.secondaryText)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                        .overlay(alignment: .bottom) {
                            if selected { Rectangle().fill(VeilTheme.link).frame(height: 2) }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
    }

    @ViewBuilder private var tabContent: some View {
        if tab == .scope {
            assignments
        } else if let failure {
            VStack(alignment: .leading) {
                Text(verbatim: failure).foregroundStyle(VeilTheme.danger)
                Button("library.refresh") { Task { await loadPreview() } }
            }
        } else if let markdown {
            if tab == .source {
                Text(verbatim: markdown).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 8))
            } else {
                MarkdownView(previewBody(markdown)).textSelection(.enabled)
            }
        } else {
            ProgressView().controlSize(.small)
        }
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

    @ViewBuilder private var sourceDetails: some View {
        if !skill.githubURL.isEmpty,
           let link = URL(string: "https://github.com/\(skill.source)/tree/\(skill.githubRevision)") {
            Link(destination: link.appendingPathComponent(skill.githubFolder)) {
                Text(verbatim: (skill.githubFolder.isEmpty ? "/" : skill.githubFolder) + " · " + skill.githubRevision.prefix(10))
                    .lineLimit(1).truncationMode(.middle)
            }
            .font(.callout).padding(.top, 10)
        }
        if !skill.sourcePath.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "folder").accessibilityLabel(Text("library.source_path"))
                Text(verbatim: (skill.sourcePath as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1).truncationMode(.middle).help(skill.sourcePath)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(skill.sourcePath, forType: .string)
                } label: { Label("agents.copy_path", systemImage: "doc.on.doc") }
                .labelStyle(.iconOnly).buttonStyle(.plain).help(Text("agents.copy_path"))
                Spacer(minLength: 0)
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
            .font(.callout).foregroundStyle(.secondary).padding(.top, 12)
        }
    }

    private var assignments: some View {
        let item = Resource.skill(skill)
        let projects = ProjectOverridesEditor(
            globalEnabled: skill.enabled, overrides: skill.projectOverrides,
            projects: Array(host.shell.projects.values), disabled: library.saving,
            focusedProjectID: scope.projectID, showsSkillHeading: true,
            onChange: { item.update(host, projectOverrides: $0) }
        )
        return VStack(alignment: .leading, spacing: 24) {
            if scope.isAgent {
                agentAssignments
                projects
            } else {
                projects
                agentAssignments
            }
        }
        .disabled(library.saving)
    }

    private var agentAssignments: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("library.assignments").font(.headline)
                Text("library.skills.scope.agent_hint")
                    .font(.callout).foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if providers.isEmpty {
                Text("library.no.compatible").foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12, alignment: .leading)], spacing: 4) {
                    ForEach(providers, id: \.id) { provider in
                        Toggle(isOn: SkillEditingScope.agent(provider.id).binding(for: skill, host: host)) {
                            HStack(spacing: 7) {
                                AgentLogo(provider.driver, size: 17)
                                Text(verbatim: VeilLabels.instance(provider)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .toggleStyle(.checkbox)
                        .padding(.horizontal, 8).padding(.vertical, 8)
                        .background(scope == .agent(provider.id) ? VeilTheme.accent.opacity(0.1) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }
}
