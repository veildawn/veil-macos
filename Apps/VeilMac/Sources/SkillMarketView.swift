import SwiftUI
import VeilProtocol
import VeilUI

private enum MarketFilter: CaseIterable {
    case all, available, installed

    var title: LocalizedStringKey {
        switch self {
        case .all: "library.skills.all"
        case .available: "library.skills.market.available"
        case .installed: "library.skills.market.installed"
        }
    }

    func includes(_ status: SkillMarketStatus) -> Bool {
        switch self {
        case .all: true
        case .available: status == .available
        case .installed: status == .installed
        }
    }
}

private struct MarketResult: Identifiable {
    let item: VPSkillMarketEntry
    let status: SkillMarketStatus
    let local: VPSkill?
    var id: String { item.source + "/" + item.name }
}

struct SkillMarketView: View {
    @Environment(HostStore.self) private var host
    @AppStorage("skills.market.compact") private var compact = false
    @State private var search = ""
    @State private var pages = SkillMarketPages()
    @State private var filter = MarketFilter.all
    @State private var selection: MarketResult?
    @State private var topID: String?
    @FocusState private var focused: Bool
    let openSkill: (String) -> Void

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { query.isEmpty || (query.count >= 2 && query.utf8.count <= 512) }

    private var results: [MarketResult] {
        let skills = host.agentLibrary.catalog.skills
        return pages.items.compactMap { item in
            let match = SkillMarketStatus.match(item, skills: skills)
            guard filter.includes(match.status) else { return nil }
            return MarketResult(item: item, status: match.status, local: match.local)
        }
    }

    var body: some View {
        let request = pages.request
        let rows = results
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 20) {
                    HStack(spacing: 10) {
                        Text(request.query.isEmpty ? "library.skills.market.popular" : "library.skills.market.results")
                            .font(.system(size: 21, weight: .semibold)).fixedSize()
                        if !request.query.isEmpty {
                            Text(verbatim: request.query).foregroundStyle(VeilTheme.secondaryText).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    searchField
                }
                if !valid {
                    Text("library.skills.market.length").font(.callout).foregroundStyle(VeilTheme.secondaryText)
                }
                controls
            }
            .padding(.top, 20).padding(.horizontal, 26)
            Divider()
            ScrollView {
                LazyVGrid(columns: columns, spacing: 0) {
                    ForEach(rows) { result in
                        Button { selection = result } label: {
                            MarketRow(result: result, compact: compact)
                        }
                        .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
                        .contextMenu {
                            Button("task.action.details") { selection = result }
                            if let url = result.item.marketURL {
                                Link("library.skills.market.github", destination: url)
                            }
                            if let local = result.local {
                                Button("library.skills.market.local") { openSkill(local.id) }
                            }
                        }
                        .overlay(alignment: .bottom) {
                            Divider().padding(.horizontal, 10)
                        }
                    }
                }
                .scrollTargetLayout()
                footer(request: request, empty: rows.isEmpty)
            }
            .scrollPosition(id: $topID, anchor: .top)
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .contentMargins(.vertical, 10, for: .scrollContent)
            .id(filter)
        }
        .frame(maxWidth: 1500)
        .frame(maxWidth: .infinity)
        .onAppear { focused = true }
        .onChange(of: search) {
            if search.isEmpty && !pages.request.query.isEmpty { submit("") }
        }
        .onChange(of: host.agentLibrary.skillTokenRevision) {
            if selection == nil { submit(pages.request.query) }
        }
        .task(id: request) { await load(request) }
        .sheet(item: $selection) { result in
            if let local = result.local {
                MarketLocalDetail(result: result, local: local) {
                    selection = nil
                    openSkill(local.id)
                }
            } else {
                GitHubSkillSheet(marketEntry: result.item) { _ in }
            }
        }
    }

    private var columns: [GridItem] {
        compact ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 390), spacing: 24)]
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(VeilTheme.secondaryText)
            TextField("library.skills.market.search", text: $search)
                .textFieldStyle(.plain).focused($focused)
                .onSubmit { if valid { submit(query) } }
                .onExitCommand {
                    if search.isEmpty { focused = false } else { search = "" }
                }
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(VeilTheme.secondaryText).accessibilityLabel(Text("library.clear"))
            }
            Button { submit(query) } label: {
                Image(systemName: "return").font(.callout.weight(.semibold))
                    .frame(width: 24, height: 21).contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle()).disabled(!valid)
            .accessibilityLabel(Text("library.search"))
        }
        .padding(.horizontal, 10).frame(maxWidth: 390, minHeight: 35)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(focused ? VeilTheme.link : VeilTheme.border)
        }
        .background {
            Button("library.search") { focused = true }.keyboardShortcut("f", modifiers: .command).hidden()
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            HStack(spacing: 22) {
                ForEach(MarketFilter.allCases, id: \.self) { option in
                    let active = option == filter
                    Button {
                        topID = nil
                        filter = option
                    } label: {
                        Text(option.title)
                            .font(.system(size: 13, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? VeilTheme.link : VeilTheme.secondaryText)
                            .padding(.vertical, 12).contentShape(Rectangle())
                            .overlay(alignment: .bottom) {
                                if active { Rectangle().fill(VeilTheme.link).frame(height: 2) }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            Spacer(minLength: 0)
            SkillTokenButton()
            ChromeButton("arrow.clockwise", help: "library.refresh") { submit(pages.request.query) }
                .disabled(pages.phase == .loading)
            Picker("library.skills.market.layout", selection: $compact) {
                Image(systemName: "square.grid.2x2").accessibilityLabel(Text("library.skills.market.grid")).tag(false)
                Image(systemName: "list.bullet").accessibilityLabel(Text("usage.view.list")).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    @ViewBuilder private func footer(request: SkillMarketPages.Request, empty: Bool) -> some View {
        switch pages.phase {
        case .failed:
            ContentUnavailableView {
                Label("library.skills.market.failed", systemImage: "wifi.exclamationmark")
            } actions: {
                Button("agents.retry") { pages.retry() }
            }
        case .loading:
            ProgressView().controlSize(.small).padding(.vertical, empty ? 64 : 20)
        case .more:
            // The footer may already be in view after a short page or a local filter.
            Color.clear.frame(height: 1)
                .onGeometryChange(for: Bool.self) { geometry in
                    guard let visible = geometry.bounds(of: .scrollView) else { return false }
                    return visible.height > 0 && visible.maxY >= -200
                } action: { nearEnd in
                    if nearEnd { pages.advance(after: request) }
                }
                .id(request.page)
        case .complete:
            if empty {
                ContentUnavailableView {
                    Label("library.skills.no_matches", systemImage: "magnifyingglass")
                } actions: {
                    if filter != .all {
                        Button("library.skills.reset") { filter = .all }
                    } else if !request.query.isEmpty {
                        Button("library.skills.market.popular") { search = ""; submit("") }
                    } else {
                        Button("library.refresh") { submit("") }
                    }
                }
            } else if request.page > 0 {
                Text("library.skills.market.end").font(.callout).foregroundStyle(VeilTheme.secondaryText)
                    .padding(.vertical, 18)
            }
        }
    }

    private func submit(_ submitted: String) {
        focused = false
        topID = nil
        pages.search(submitted)
    }

    private func load(_ request: SkillMarketPages.Request) async {
        guard pages.phase == .loading, request == pages.request else { return }
        let response: VPSkillMarketResponse? = try? await host.request(.skillMarketList, .with {
            $0.query = request.query
            $0.page = request.page
        })
        guard !Task.isCancelled else { return }
        pages.receive(response, for: request)
    }
}

private struct MarketRow: View {
    @Environment(HostStore.self) private var host
    let result: MarketResult
    let compact: Bool
    private var item: VPSkillMarketEntry { result.item }

    var body: some View {
        let summary = item.localizedSummary(in: host.agentLibrary.catalog.skills)
        HStack(alignment: compact ? .center : .top, spacing: 14) {
            SkillArtwork(name: item.name, size: compact ? 34 : 48)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.name).font(.system(size: compact ? 13 : 14, weight: .semibold))
                    .lineLimit(1).help(item.name)
                Text(verbatim: item.source).font(.callout).foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1).truncationMode(.middle)
                if !compact {
                    Text(verbatim: summary).lineSpacing(2)
                        .foregroundStyle(VeilTheme.primaryText.opacity(0.78))
                        .lineLimit(2, reservesSpace: true)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: compact ? 240 : .infinity, alignment: .leading)
            if compact {
                Text(verbatim: summary).lineLimit(2).foregroundStyle(VeilTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .trailing, spacing: 8) {
                switch result.status {
                case .available:
                    Text("library.skills.market.install")
                        .font(.callout.weight(.semibold)).foregroundStyle(VeilTheme.link)
                        .padding(.horizontal, 13).padding(.vertical, 4)
                        .background(VeilTheme.accent.opacity(0.10), in: Capsule())
                case .installed:
                    Label("library.skills.market.installed", systemImage: "checkmark")
                        .font(.callout.weight(.medium)).foregroundStyle(VeilTheme.secondaryText)
                case .nameConflict:
                    Text("library.skills.market.conflict").font(.callout).foregroundStyle(VeilTheme.secondaryText)
                }
                Label(item.installs.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
                    .font(.caption.monospacedDigit()).foregroundStyle(VeilTheme.secondaryText)
                    .help("library.skills.market.installs")
            }
            .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, compact ? 10 : 18)
        .contentShape(Rectangle())
        .help(summary)
    }
}

extension VPSkillMarketEntry {
    func localizedSummary(in skills: [VPSkill]) -> String {
        // Scope translations to the publisher as different repositories can share a skill name.
        let repo = source.lowercased()
        let slug = name.lowercased()
        let key = "library.skills.market.summary.\(repo)/\(slug)"
        let fallback: String
        if repo == "mattpocock/skills" {
            // A manual import with the same name can displace a bundled skill.
            fallback = Bundle.main.localizedString(forKey: "library.skills.summary.\(slug)", value: summary, table: nil)
        } else {
            let builtin = skills.first {
                !$0.builtinVersion.isEmpty && $0.source.lowercased() == repo && $0.name.lowercased() == slug
            }
            fallback = builtin?.localizedSummary ?? summary
        }
        return Bundle.main.localizedString(forKey: key, value: fallback, table: nil)
    }
}

extension VPSkillMarketEntry {
    var marketURL: URL? {
        URL(string: "https://github.com/\(source)/tree/HEAD")?.appendingPathComponent(folder)
    }
}

struct MarketSkillSummary: View {
    @Environment(HostStore.self) private var host
    let item: VPSkillMarketEntry

    var body: some View {
        let summary = item.localizedSummary(in: host.agentLibrary.catalog.skills)
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                SkillArtwork(name: item.name, size: 54)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: item.name).font(.title2.bold()).textSelection(.enabled)
                    Text(verbatim: item.source).foregroundStyle(VeilTheme.secondaryText).textSelection(.enabled)
                }
                Spacer()
                Label(item.installs.formatted(), systemImage: "arrow.down.circle")
                    .font(.callout.monospacedDigit()).foregroundStyle(VeilTheme.secondaryText)
                    .help("library.skills.market.installs")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: summary).lineSpacing(3).textSelection(.enabled)
                    if summary != item.summary && !item.summary.isEmpty {
                        DisclosureGroup("library.skills.market.original") {
                            Text(verbatim: item.summary).textSelection(.enabled).padding(.top, 6)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 180)
            .fixedSize(horizontal: false, vertical: true)
            if let url = item.marketURL {
                Link(destination: url) {
                    Label(item.folder.isEmpty ? "GitHub" : "GitHub · " + item.folder, systemImage: "arrow.up.right.square")
                        .lineLimit(1).truncationMode(.middle)
                }
                .help(url.absoluteString)
            }
        }
    }
}

private struct MarketLocalDetail: View {
    @Environment(\.dismiss) private var dismiss
    let result: MarketResult
    let local: VPSkill
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            MarketSkillSummary(item: result.item)
            Divider()
            HStack {
                Label(result.status == .installed ? "library.skills.market.installed" : "library.skills.market.conflict",
                      systemImage: result.status == .installed ? "checkmark.circle" : "exclamationmark.triangle")
                Text(verbatim: local.source).lineLimit(1).truncationMode(.middle).foregroundStyle(VeilTheme.secondaryText)
            }
            HStack {
                Spacer()
                Button("action.done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("library.skills.market.local", action: open)
                    .buttonStyle(PrimaryCapsuleStyle()).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 510)
    }
}
