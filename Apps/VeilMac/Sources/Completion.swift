import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// A thread referenced with `@thread` (THR-04): the agent gets a compact
/// brief on it ahead of the message.
typealias ComposerThreadRef = DraftThreadRef

/// What triggered the completion panel (`@`, `/`, or `$`).
enum CompletionTrigger: Equatable { case at, slash, dollar }

/// Where a `/` or `$` completion entry came from.
enum SlashEntrySource: Equatable {
    case projectSkill
    case addedSkill
    case builtinSkill
    case builtinCommand
}

enum CompletionTokenScanner {
    static func scan(string: NSString, cursor: Int) -> (trigger: CompletionTrigger, token: NSRange, query: String)? {
        guard cursor <= string.length else { return nil }
        var index = cursor
        while index > 0 {
            let char = string.character(at: index - 1)
            if char == 64 || char == 36 || char == 47 { // '@', '$', or '/'
                let location = index - 1
                let atStart = location == 0
                let previous = atStart ? nil : UnicodeScalar(string.character(at: location - 1)).map { Character($0) }
                let trigger: CompletionTrigger = char == 64 ? .at : (char == 36 ? .dollar : .slash)
                let boundary = previous.map { charValue in
                    switch trigger {
                    case .at:
                        TeamPlan.isMentionBoundary(charValue) || !charValue.isASCII
                    case .slash, .dollar:
                        TimelineCommand.isBoundary(charValue, before: trigger == .slash ? "/" : "$")
                    }
                } ?? false
                if atStart || boundary {
                    // `${name}` is shell parameter syntax, not a skill mention.
                    if trigger == .dollar, cursor > location + 1,
                       string.character(at: location + 1) == 123 { return nil }
                    let token = NSRange(location: location, length: cursor - location)
                    let query = string.substring(with: NSRange(location: location + 1, length: token.length - 1))
                    // A complete ID resolves separately. Unknown IDs stay ordinary text.
                    if trigger == .at, TypeID.isValid(query, prefix: "thr") { return nil }
                    return (trigger, token, query)
                }
                break
            }
            if char == 0xFFFC { break }
            if let scalar = UnicodeScalar(char), CharacterSet.whitespacesAndNewlines.contains(scalar) { break }
            index -= 1
        }
        return nil
    }
}

/// One row in the `@` or `/` completion panel.
enum CompletionItem: Identifiable {
    case file(path: String)
    case thread(id: String, title: String, driver: String)
    case browserPage(surfaceID: String, label: String, title: String, url: String)
    case role(VPRoleProfile)
    /// A team member to address with `@` (MA-50).
    case member(VPTeamMember)
    case model(row: ModelPickerRow)
    case command(name: String, detail: String, inputHint: String, appendSpace: Bool, source: SlashEntrySource)

    var id: String {
        switch self {
        case let .file(path): "file\t\(path)"
        case let .thread(id, _, _): "thread\t\(id)"
        case let .browserPage(surfaceID, _, _, _): "browser\t\(surfaceID)"
        case let .role(role): "role\t\(role.id)"
        case let .member(member): "member\t\(member.id)"
        case let .model(row): "model\t\(row.id)"
        case let .command(name, _, _, _, source): "command\t\(source)\t\(name)"
        }
    }
}

enum CompletionKey { case up, down, accept, cancel }

/// Resolves `/` and `$` completion entries for the selected agent instance and project,
/// separating project-local skills, user-added skills, and built-in skills/commands.
enum SlashCompletionResolver {
    typealias Entry = (name: String, detail: String, inputHint: String, appendSpace: Bool, source: SlashEntrySource)

    // Sent messages use the same names and precedence, without the menu's 50-row limit.
    static func entries(trigger: CompletionTrigger, inThread: Bool, projectID: String?,
                        provider: VPProviderInstance?, library: VPAgentLibrary, libraryLoaded: Bool,
                        workspaceSkills: [VPWorkspaceSkill]) -> (project: [Entry], added: [Entry], builtin: [Entry]) {
        let instanceID = provider?.id
        let envSupportsSkills: Bool = if let instanceID, libraryLoaded {
            library.environments.first(where: { $0.instanceID == instanceID })?.skills == true
        } else {
            instanceID != nil
        }

        let prefix = trigger == .dollar ? "" : (provider?.capabilities.skillCommandPrefix ?? "")
        var claimedNames: Set<String> = []

        var projectEntries: [Entry] = []
        for skill in workspaceSkills {
            let rawName = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawName.isEmpty else { continue }
            let commandName = prefix.isEmpty ? rawName : "\(prefix)\(rawName)"
            guard claimedNames.insert(rawName.lowercased()).inserted else { continue }
            claimedNames.insert(commandName.lowercased())
            let detail = skill.summary.isEmpty ? skill.relativePath : skill.summary
            projectEntries.append((commandName, detail, skill.relativePath, true, .projectSkill))
        }

        var addedEntries: [Entry] = []
        if let instanceID, envSupportsSkills {
            for skill in library.skills where skill.isEnabled(forProject: projectID) && !skill.excludedInstances.contains(instanceID) {
                let rawName = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawName.isEmpty else { continue }
                let commandName = prefix.isEmpty ? rawName : "\(prefix)\(rawName)"
                guard claimedNames.insert(rawName.lowercased()).inserted else { continue }
                claimedNames.insert(commandName.lowercased())
                addedEntries.append((commandName, skill.localizedSummary, "", true, .addedSkill))
            }
        }

        // The provider can still advertise a previous projection until its next session opens.
        let managed = Set(library.skills.map { $0.name.lowercased() })
        var builtinEntries: [Entry] = []
        var seenBuiltins: Set<String> = []
        let canCompact = trigger == .slash && inThread && provider?.capabilities.compaction == true
        for command in provider?.slashCommands ?? [] {
            if trigger == .dollar, command.kind != .skill { continue }
            let trimmed = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
            guard !normalized.isEmpty else { continue }
            let key = normalized.lowercased()
            let skillPrefix = provider?.capabilities.skillCommandPrefix.lowercased() ?? ""
            let rawKey = key.hasPrefix(skillPrefix) ? String(key.dropFirst(skillPrefix.count)) : key
            if command.kind == .skill && managed.contains(rawKey) { continue }
            if claimedNames.contains(key) || !seenBuiltins.insert(key).inserted { continue }
            if key == "compact" {
                guard canCompact else { continue }
                let detail = command.description_p.isEmpty ? String(localized: "completion.command.compact") : command.description_p
                builtinEntries.append((normalized, detail, command.inputHint, false, .builtinCommand))
                continue
            }
            let source: SlashEntrySource = command.kind == .skill ? .builtinSkill : .builtinCommand
            let detail = command.kind == .skill
                ? Bundle.main.localizedString(forKey: "library.skills.summary.\(rawKey)", value: command.description_p, table: nil)
                : command.description_p
            builtinEntries.append((normalized, detail, command.inputHint, true, source))
        }
        if canCompact, !seenBuiltins.contains("compact"), !claimedNames.contains("compact") {
            builtinEntries.append(("compact", String(localized: "completion.command.compact"), "", false, .builtinCommand))
        }

        return (projectEntries, addedEntries, builtinEntries)
    }

    /// Keep the trigger in the key. Some providers offer /skill:name but $name.
    @MainActor static func catalog(inThread: Bool, projectID: String?, provider: VPProviderInstance?,
                                   library: VPAgentLibrary, libraryLoaded: Bool, workspaceSkills: [VPWorkspaceSkill],
                                   matching tokens: Set<String>? = nil) -> [String: TimelineCommand] {
        var result: [String: TimelineCommand] = [:]
        for marker in ["/", "$"] {
            if let tokens, !tokens.contains(where: { $0.hasPrefix(marker) }) { continue }
            let groups = entries(trigger: marker == "/" ? .slash : .dollar, inThread: inThread,
                                 projectID: projectID, provider: provider, library: library,
                                 libraryLoaded: libraryLoaded, workspaceSkills: workspaceSkills)
            for entry in groups.project + groups.added + groups.builtin {
                let key = marker + entry.name.lowercased()
                guard tokens?.contains(key) != false else { continue }
                let icon = entry.source == .builtinCommand ? nil : SkillArtwork.commandIcon(entry.name, isSkill: true)
                result[key] = TimelineCommand(icon: icon, detail: entry.detail)
            }
        }
        return result
    }

    static func resolve(trigger: CompletionTrigger = .slash, query: String, inThread: Bool,
                        projectID: String? = nil, provider: VPProviderInstance?,
                        library: VPAgentLibrary, libraryLoaded: Bool,
                        workspaceSkills: [VPWorkspaceSkill] = [])
        -> (projectSkills: [CompletionItem], addedSkills: [CompletionItem], commands: [CompletionItem]) {
        let lowered = query.lowercased()
        let (projectEntries, addedEntries, builtinEntries) = entries(
            trigger: trigger, inThread: inThread, projectID: projectID, provider: provider,
            library: library, libraryLoaded: libraryLoaded, workspaceSkills: workspaceSkills
        )
        func filterAndSort(_ list: [Entry]) -> [CompletionItem] {
            list.filter { entry in
                lowered.isEmpty
                    || entry.name.lowercased().contains(lowered)
                    || entry.detail.lowercased().contains(lowered)
                    || entry.inputHint.lowercased().contains(lowered)
            }
            .sorted { a, b in
                let ap = !lowered.isEmpty && a.name.lowercased().hasPrefix(lowered)
                let bp = !lowered.isEmpty && b.name.lowercased().hasPrefix(lowered)
                if ap != bp { return ap }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            .prefix(50)
            .map { .command(name: $0.name, detail: $0.detail, inputHint: $0.inputHint, appendSpace: $0.appendSpace, source: $0.source) }
        }

        let project = filterAndSort(projectEntries)
        let added = Array(filterAndSort(addedEntries).prefix(max(0, 50 - project.count)))
        let remainingBudget = max(0, 50 - project.count - added.count)
        let builtins = Array(filterAndSort(builtinEntries).prefix(remainingBudget))
        return (project, added, builtins)
    }
}

/// What the `@` / `/` / `$` completion panel shows (THR-04, THR-10): workspace files,
/// other threads, live browser pages, models, or slash commands and skills.
/// Files are matched on the host; threads, models, and commands filter locally.
@MainActor @Observable
final class CompletionModel {
    var trigger: CompletionTrigger?
    /// Non-nil while the panel is open: the token text after `@`, `/`, or `$`.
    var query: String?
    var files: [String] = []
    var threads: [CompletionItem] = []
    var browserPages: [CompletionItem] = []
    var members: [CompletionItem] = []
    var roles: [CompletionItem] = []
    var models: [CompletionItem] = []
    var projectSkills: [CompletionItem] = []
    var addedSkills: [CompletionItem] = []
    var commands: [CompletionItem] = []
    var selection = 0

    // The list and the editor must use the same order, including after async file results arrive.
    var sections: [(header: String, items: [CompletionItem])] {
        let groups: [(header: String, items: [CompletionItem])]
        if trigger == .slash || trigger == .dollar {
            groups = [
                ("completion.section.project_skills", projectSkills),
                ("completion.section.added_skills", addedSkills),
                (trigger == .dollar ? "completion.section.builtin_skills" : "completion.section.builtin_commands", commands)
            ]
        } else {
            groups = [
                ("completion.section.files", files.map { .file(path: $0) }),
                ("completion.section.browser_pages", browserPages),
                ("completion.section.members", members),
                ("completion.section.threads", threads),
                ("orchestration.roles", roles),
                ("completion.section.models", models)
            ]
        }
        return groups.filter { !$0.items.isEmpty }
    }

    var items: [CompletionItem] { sections.flatMap(\.items) }
    var selectedItem: CompletionItem? {
        let items = self.items
        return items.indices.contains(selection) ? items[selection] : nil
    }
    var isOpen: Bool { query != nil }

    func select(_ item: CompletionItem) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return false }
        selection = index
        return true
    }

    func move(_ delta: Int) {
        let count = items.count
        guard count > 0 else { return }
        selection = (selection + delta + count) % count
    }

    func clamp() {
        let count = items.count
        selection = count == 0 ? 0 : min(selection, count - 1)
    }
}

/// A scrollable menu sharing the composer's width. Only mixed results need section titles.
struct CompletionPanel: View {
    @Environment(HostStore.self) private var host
    let model: CompletionModel
    let onSelect: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var overflow: VerticalEdge.Set = []
    @State private var pointerSelection: String?

    private static let inset: CGFloat = 7
    private static let rowHeight: CGFloat = 28.5
    private static let headerHeight: CGFloat = 24
    private static let fadeHeight: CGFloat = 20
    static let minHeight = rowHeight + 2 * inset

    static func height(for model: CompletionModel) -> CGFloat {
        let sections = model.sections
        let rows = sections.reduce(0) { $0 + $1.items.count }
        let headers = sections.count > 1 ? sections.count : 0
        return min(320, max(minHeight, CGFloat(rows) * rowHeight + CGFloat(headers) * headerHeight + 2 * inset))
    }

    private enum Anchor: Hashable { case top, row(String) }

    var body: some View {
        let sections = model.sections
        let selectedID = model.selectedItem?.id
        let loadInstances = Set(sections.flatMap(\.items).compactMap { item -> String? in
            guard case let .model(row) = item, row.model?.reportsLoad == true else { return nil }
            return row.provider.id
        })
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if sections.isEmpty {
                        Text("completion.empty")
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.horizontal, 8)
                            .frame(height: Self.rowHeight)
                    }
                    ForEach(sections, id: \.header) { section in
                        if sections.count > 1 {
                            Text(LocalizedStringKey(section.header))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .frame(height: Self.headerHeight)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(section.items) { item in
                            button(for: item, selected: item.id == selectedID)
                                .background {
                                    // Keep keyboard selection clear of the fades without enlarging the hit area.
                                    Color.clear.frame(height: Self.rowHeight + 2 * Self.fadeHeight)
                                        .allowsHitTesting(false)
                                        .id(Anchor.row(item.id))
                                }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Self.inset)
                .id(Anchor.top)
                .onGeometryChange(for: VerticalEdge.Set.self) { geometry in
                    guard let visible = geometry.bounds(of: .scrollView) else { return [] }
                    var edges: VerticalEdge.Set = []
                    if visible.minY > 1 { edges.insert(.top) }
                    if visible.maxY < geometry.size.height - 1 { edges.insert(.bottom) }
                    return edges
                } action: { overflow = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .mask {
                VStack(spacing: 0) {
                    if overflow.contains(.top) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: Self.fadeHeight)
                    }
                    Color.black
                    if overflow.contains(.bottom) {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: Self.fadeHeight)
                    }
                }
            }
            .onChange(of: selectedID) { _, id in
                defer { pointerSelection = nil }
                guard let id, id != pointerSelection else { return }
                if model.selection == 0 {
                    proxy.scrollTo(Anchor.top, anchor: .top)
                } else {
                    proxy.scrollTo(Anchor.row(id))
                }
            }
            .onChange(of: model.query) {
                proxy.scrollTo(Anchor.top, anchor: .top)
            }
        }
        .font(.system(size: 13))
        .background(VeilTheme.background)
        .clipShape(shape)
        .task(id: loadInstances) { await host.modelLoads.monitor(loadInstances, host: host) }
        .overlay(shape.strokeBorder(contrast == .increased ? VeilTheme.secondaryText : VeilTheme.border.opacity(0.7)).allowsHitTesting(false))
    }

    private func button(for item: CompletionItem, selected: Bool) -> some View {
        let highlight = VeilTheme.primaryText.opacity(contrast == .increased ? 0.16 : 0.065)
        return Button {
            if model.select(item) { onSelect() }
        } label: {
            CompletionRow(item: item, commandPrefix: model.trigger == .dollar ? "$" : "/", selected: selected)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Self.rowHeight)
                .background(selected ? highlight : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onContinuousHover { phase in
            // Scrolling or filtering beneath a stationary pointer must not change the selection.
            guard case .active = phase, NSApp.currentEvent?.type == .mouseMoved, !selected else { return }
            if model.select(item) { pointerSelection = item.id }
        }
    }
}

private struct CompletionRow: View {
    let item: CompletionItem
    let commandPrefix: String
    let selected: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        switch item {
        case let .file(path):
            row((path as NSString).lastPathComponent, (path as NSString).deletingLastPathComponent, truncation: .head) {
                Image(systemName: "doc")
            }
        case let .thread(_, title, driver):
            row(title, VeilLabels.driver(driver)) { Image(systemName: "bubble.left.and.bubble.right") }
        case let .browserPage(_, label, title, url):
            row(title.isEmpty ? label : "\(label) · \(title)", url, truncation: .middle) { Image(systemName: "globe") }
        case let .role(role):
            row(role.name.isEmpty ? role.id : role.name, role.selection.model) { Image(systemName: "person.2") }
        case let .member(member):
            row("@\(member.name)", member.duty) { MemberAvatarView(member.author, size: 18) }
        case let .model(model):
            let provider = VeilLabels.instance(model.provider)
            row(model.model.map(VeilLabels.modelWithProvider) ?? provider, model.model == nil ? "" : provider, model: model) {
                AgentLogo(model.provider.driver, size: 15)
            }
        case let .command(name, detail, inputHint, _, source):
            commandRow("\(commandPrefix)\(name)", detail.isEmpty ? inputHint : detail, name: name,
                       isSkill: source != .builtinCommand)
        }
    }

    private func commandRow(_ title: String, _ detail: String, name: String, isSkill: Bool) -> some View {
        HStack(spacing: 8) {
            if isSkill {
                HStack(spacing: 5) {
                    SkillArtwork.commandIcon(name, isSkill: true)
                        .resizable().interpolation(.high).scaledToFit()
                        .frame(width: 17, height: 17)
                        .accessibilityHidden(true)
                    Text(verbatim: title)
                        .font(.system(size: 13))
                        .fontWeight(.semibold)
                        .foregroundStyle(VeilTheme.userCommand)
                        .lineLimit(1)
                }
                .padding(.leading, 5)
                .padding(.trailing, 8)
                .padding(.vertical, 3)
                .background(VeilTheme.userCommand.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
            } else {
                Text(verbatim: title)
                    .fontWeight(.medium)
                    .lineLimit(1)
            }
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .foregroundStyle(VeilTheme.primaryText.opacity(contrast == .increased ? 0.8 : selected ? 0.68 : 0.55))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(VeilTheme.primaryText.opacity(selected || contrast == .increased ? 1 : 0.76))
        .padding(.horizontal, 8)
        .help(Text(verbatim: detail.isEmpty ? title : "\(title) — \(detail)"))
    }

    private func row(_ title: String, _ detail: String, truncation: Text.TruncationMode = .tail,
                     model: ModelPickerRow? = nil, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 8) {
            icon().frame(width: 16).accessibilityHidden(true)
            Text(verbatim: title)
                .fontWeight(.medium)
                .layoutPriority(1)
            if let model, let info = model.model { ModelBadges(model: info, instance: model.provider.id) }
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .foregroundStyle(VeilTheme.primaryText.opacity(contrast == .increased ? 0.8 : selected ? 0.68 : 0.55))
                    .truncationMode(truncation)
            }
            if let rate = model?.model.flatMap(VeilLabels.creditMultiplier) {
                Spacer(minLength: 0)
                ModelCreditRate(text: rate)
            }
        }
        .lineLimit(1)
        .foregroundStyle(VeilTheme.primaryText.opacity(selected || contrast == .increased ? 1 : 0.76))
        .padding(.horizontal, 8)
        .help(Text(verbatim: detail.isEmpty ? title : "\(title) — \(detail)"))
    }
}

/// Keep the message list and the completion menu in sync without loading skills for each bubble.
struct TimelineCommandCatalog: ViewModifier {
    @Environment(HostStore.self) private var host
    let thread: VPThreadSummary?
    let provider: VPProviderInstance?
    let messages: [VPItem]
    let isChat: Bool
    @State private var commands: [String: TimelineCommand] = [:]

    private struct Key: Equatable {
        let threadID: String
        let projectID: String
        let workspace: String
        let provider: VPProviderInstance?
        let revision: UInt64
        let loaded: Bool
        let connected: Bool
    }

    private var key: Key? {
        guard !isChat, let thread, messages.contains(where: {
            !$0.turnID.isEmpty && !TimelineCommand.tokens(in: $0.text).isEmpty
        }) else { return nil }
        return Key(threadID: thread.id, projectID: thread.projectID, workspace: thread.workspacePath,
                   provider: provider, revision: host.agentLibrary.catalog.revision,
                   loaded: host.agentLibrary.loaded, connected: host.connection == .connected)
    }

    func body(content: Content) -> some View {
        let key = key
        content.environment(\.timelineCommands, commands)
            .task(id: key) {
                guard let key else { commands = [:]; return }
                commands = lookup(key, workspace: [])
                guard key.connected else { return }
                let skills = await host.workspaceSkills(threadID: key.threadID, projectID: key.projectID)
                guard !Task.isCancelled, !skills.isEmpty else { return }
                commands = lookup(key, workspace: skills)
            }
    }

    private func lookup(_ key: Key, workspace: [VPWorkspaceSkill]) -> [String: TimelineCommand] {
        SlashCompletionResolver.catalog(
            inThread: true, projectID: key.projectID, provider: key.provider,
            library: host.agentLibrary.catalog, libraryLoaded: key.loaded, workspaceSkills: workspace
        )
    }
}
