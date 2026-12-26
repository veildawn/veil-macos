import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct MCPMasterList: View {
    @Environment(HostStore.self) private var host
    @Binding var search: String
    @Binding var filter: MCPFilter
    @Binding var selection: MCPListItem.ID
    let items: [MCPListItem]
    let counts: [MCPFilter: Int]
    let onAddServer: () -> Void

    @State private var showTrustDetail = false
    @State private var hoveredRow: MCPListItem.ID?

    private var library: AgentLibraryModel { host.agentLibrary }
    private var catalog: VPAgentLibrary { library.catalog }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 8) {
                LibrarySearchField(text: $search, placeholder: "mcp.search")
                filterBar
            }
            .padding(8)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if items.isEmpty {
                        emptyStateCard
                    } else {
                        ForEach(items) { item in
                            switch item {
                            case .builtin(let group, let policy): builtinRow(group, policy: policy)
                            case .pending(let entry): pendingRow(entry)
                            case .server(let server, let entry): serverRow(server, entry: entry)
                            }
                        }
                    }
                }
                .padding(8)
            }

            Divider()
            footer
        }
        .frame(width: 288)
        .frame(maxHeight: .infinity)
        .background(VeilTheme.sidebar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(VeilTheme.separator)
                .frame(width: 1)
                .allowsHitTesting(false)
        }
    }

    private var filterBar: some View {
        let types: [MCPFilter] = [.builtin, .stdio, .http]
        let selectedType = types.contains(filter) ? filter : nil

        return LibraryFilterBar {
            ForEach([MCPFilter.all, .enabled, .error]) { value in
                Button {
                    filter = value
                } label: {
                    let count = counts[value, default: 0]
                    LibraryFilterSegment(
                        label: String(localized: value.label), count: count, active: filter == value,
                        alert: value == .error && count > 0
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(filter == value ? .isSelected : [])
            }

            Menu {
                ForEach(types) { value in
                    Button {
                        filter = value
                    } label: {
                        let title = "\(String(localized: value.label)) \(counts[value, default: 0])"
                        if filter == value {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(verbatim: title)
                        }
                    }
                }
            } label: {
                LibraryFilterSegment(
                    label: selectedType.map { String(localized: $0.label) } ?? String(localized: "mcp.filter.type"),
                    count: selectedType.map { counts[$0, default: 0] }, active: selectedType != nil, showsMenu: true
                )
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityAddTraits(selectedType != nil ? .isSelected : [])
        }
    }

    private func builtinRow(_ group: VPBuiltinMcpGroup, policy: VPBuiltinMcpPolicy) -> some View {
        let builtin = catalog.builtinMcp
        let tools = VPBuiltinMcpGroup.tools(in: group, from: builtin.tools)
        let selected = selection == .builtin(group)
        let isTesting = library.testing.contains(builtin.name)
        let compatEnvs = catalog.environments.filter { $0.isolated && ($0.http || $0.stdio) }
        let enabledInstances = compatEnvs.filter { !policy.excludedInstances.contains($0.instanceID) }.count
        let enabledProjCount = policy.projectOverrides.values.filter { $0 }.count
        let available = builtin.available && !tools.isEmpty

        let dotTint: Color = {
            if !policy.isActiveAnywhere { return VeilTheme.tertiaryText }
            if !available { return VeilTheme.warning }
            if isFailure(builtin.name) { return VeilTheme.danger }
            return VeilTheme.added
        }()

        let scopeText: String = {
            if policy.enabled {
                return String(localized: "mcp.row.instances \(enabledInstances) \(compatEnvs.count)")
            } else if enabledProjCount > 0 {
                return String(localized: "mcp.row.projects_only \(enabledProjCount)")
            }
            return String(localized: "mcp.status.disabled")
        }()

        let scopeTint: Color = policy.enabled ? VeilTheme.secondaryText : (enabledProjCount > 0 ? VeilTheme.accent : VeilTheme.warning)

        return Button {
            selection = .builtin(group)
        } label: {
            masterRowBody(
                icon: group.artwork,
                highlighted: true,
                name: String(localized: group.title),
                tag: "mcp.transport.builtin_tag",
                isTesting: isTesting,
                dotTint: dotTint,
                scopeText: scopeText,
                scopeTint: scopeTint,
                hasSecrets: false,
                trailingText: available ? String(localized: "mcp.row.tools \(tools.count)") : String(localized: "mcp.status.unavailable"),
                trailingTint: available ? VeilTheme.secondaryText : VeilTheme.warning,
                selected: selected,
                hovered: hoveredRow == .builtin(group),
                dimmed: !policy.isActiveAnywhere
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            updateHover(.builtin(group), hovering: hovering)
        }
        .help(Text(group.summary))
        .accessibilityIdentifier("mcp.builtin.\(group.rawValue)")
    }

    private func pendingRow(_ entry: VPMcpCatalogEntry) -> some View {
        Button {
            selection = .pending(entry.compatID)
        } label: {
            masterRowBody(
                icon: VPMcpServer.integrationArtwork(entry.compatID),
                highlighted: true,
                name: String(localized: entry.title),
                tag: "mcp.transport.compat_tag",
                isTesting: false,
                dotTint: VeilTheme.tertiaryText,
                scopeText: String(localized: "mcp.status.pending"),
                scopeTint: VeilTheme.secondaryText,
                hasSecrets: false,
                trailingText: String(localized: "mcp.catalog.variables"),
                trailingTint: VeilTheme.link,
                selected: selection == .pending(entry.compatID),
                hovered: hoveredRow == .pending(entry.compatID),
                dimmed: false
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            updateHover(.pending(entry.compatID), hovering: hovering)
        }
        .help(Text(entry.summary))
        .accessibilityIdentifier("mcp.integration.\(entry.compatID)")
    }

    private func serverRow(_ server: VPMcpServer, entry: VPMcpCatalogEntry?) -> some View {
        let selected = selection == .server(server.id)
        let isTesting = library.testing.contains(server.id)
        let compatEnvs = catalog.environments.filter { server.supports($0) }
        let enabledInstances = compatEnvs.filter { !server.excludedInstances.contains($0.instanceID) }.count
        let enabledProjCount = server.projectOverrides.values.filter { $0 }.count
        let result = library.results[server.id]

        let dotTint: Color = {
            if !server.isActiveAnywhere { return VeilTheme.tertiaryText }
            switch result {
            case .success: return VeilTheme.added
            case .failure: return VeilTheme.danger
            case nil: return VeilTheme.tertiaryText
            }
        }()

        let scopeText: String = {
            if case .failure = result, server.isActiveAnywhere {
                return String(localized: "mcp.status.failed")
            } else if server.enabled {
                return String(localized: "mcp.row.instances \(enabledInstances) \(compatEnvs.count)")
            } else if enabledProjCount > 0 {
                return String(localized: "mcp.row.projects_only \(enabledProjCount)")
            }
            return String(localized: "mcp.status.disabled")
        }()

        let scopeTint: Color = {
            if case .failure = result, server.isActiveAnywhere { return VeilTheme.danger }
            if server.enabled { return VeilTheme.secondaryText }
            if enabledProjCount > 0 { return VeilTheme.accent }
            return VeilTheme.warning
        }()

        let trailingText: String = {
            switch result {
            case .success(let tools): return String(localized: "mcp.row.tools \(tools.count)")
            case .failure: return String(localized: "mcp.row.diagnose")
            case nil: return String(localized: "mcp.row.untested")
            }
        }()

        let trailingTint: Color = {
            switch result {
            case .success: return VeilTheme.secondaryText
            case .failure: return VeilTheme.danger
            case nil: return VeilTheme.tertiaryText
            }
        }()

        return Button {
            selection = .server(server.id)
        } label: {
            masterRowBody(
                icon: server.artwork,
                highlighted: server.isCompat,
                name: server.displayName(entry: entry),
                tag: server.isCompat ? "mcp.transport.compat_tag" : (server.isRemote ? "mcp.transport.http_tag" : "mcp.transport.stdio_tag"),
                isTesting: isTesting,
                dotTint: dotTint,
                scopeText: scopeText,
                scopeTint: scopeTint,
                hasSecrets: !server.secretKeys.isEmpty,
                trailingText: trailingText,
                trailingTint: trailingTint,
                selected: selected,
                hovered: hoveredRow == .server(server.id),
                dimmed: !server.isActiveAnywhere
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            updateHover(.server(server.id), hovering: hovering)
        }
        .accessibilityIdentifier("mcp.server.\(server.id)")
    }

    private func masterRowBody(
        icon: ImageResource,
        highlighted: Bool,
        name: String,
        tag: LocalizedStringKey,
        isTesting: Bool,
        dotTint: Color,
        scopeText: String,
        scopeTint: Color,
        hasSecrets: Bool,
        trailingText: String,
        trailingTint: Color,
        selected: Bool,
        hovered: Bool,
        dimmed: Bool
    ) -> some View {
        HStack(spacing: 10) {
            MCPIcon(artwork: icon, size: 32)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(verbatim: name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isTesting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(dotTint).frame(width: 6, height: 6)
                    }
                }

                let scope = HStack(spacing: 5) {
                    Text(tag)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(highlighted ? VeilTheme.link : VeilTheme.secondaryText)
                    Text(verbatim: "·")
                        .font(.system(size: 10.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                    Text(verbatim: scopeText)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(scopeTint)
                }
                let status = HStack(spacing: 5) {
                    if hasSecrets {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    Text(verbatim: trailingText)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(trailingTint)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        scope
                        Spacer(minLength: 2)
                        status
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        scope
                        status
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .opacity(dimmed ? 0.72 : 1)
        .background(
            selected ? VeilTheme.rowSelected : (hovered ? VeilTheme.rowHover : Color.clear),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(alignment: .leading) {
            if selected {
                Capsule()
                    .fill(VeilTheme.accent)
                    .frame(width: 3, height: 30)
                    .padding(.leading, 2)
            }
        }
        .contentShape(Rectangle())
    }

    private var emptyStateCard: some View {
        VStack(spacing: 8) {
            Text(counts[.all, default: 0] == 0 ? "library.mcp.empty" : "mcp.filter.empty")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            if filter != .all || !search.isEmpty {
                Button("mcp.filter.reset") {
                    filter = .all
                    search = ""
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.link)
            } else {
                Button("library.add", action: onAddServer)
                    .buttonStyle(PrimaryCapsuleStyle())
                    .controlSize(.small)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(VeilTheme.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .padding(.top, 4)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                showTrustDetail.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.added)
                    Text("mcp.footer.title")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .rotationEffect(.degrees(showTrustDetail ? 90 : 0))
                        .frame(width: 12, height: 12)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showTrustDetail {
                Text("mcp.footer.body")
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func updateHover(_ id: MCPListItem.ID, hovering: Bool) {
        if hovering {
            hoveredRow = id
        } else if hoveredRow == id {
            hoveredRow = nil
        }
    }

    private func isFailure(_ id: String) -> Bool {
        if case .failure = library.results[id] { return true }
        return false
    }
}
