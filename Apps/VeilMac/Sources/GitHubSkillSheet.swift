import SwiftUI
import VeilProtocol
import VeilUI

struct GitHubSkillSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    var marketEntry: VPSkillMarketEntry? = nil
    let installed: (String) -> Void
    @State private var address = ""
    @State private var info: VPSkillUpdateInfo?
    @State private var folder = ""
    @State private var busy = false
    @State private var failure: String?

    private var locksDismissal: Bool { busy && (marketEntry == nil || info != nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let marketEntry {
                MarketSkillSummary(item: marketEntry)
                Divider()
            } else {
                Label("library.skills.github", systemImage: "link").font(.title2.bold())
                Text("library.skills.github.hint").foregroundStyle(VeilTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
                TextField(verbatimPlaceholder, text: $address)
                    .textFieldStyle(.roundedBorder).disabled(busy)
                    .onChange(of: address) { info = nil; failure = nil }
            }
            if let info {
                if let marketEntry {
                    if let root = URL(string: "https://github.com/\(marketEntry.source)/tree/\(info.latestVersion)") {
                        Link("library.skills.github.commit", destination: root.appendingPathComponent(folder))
                    }
                } else {
                    Picker("library.skills", selection: $folder) {
                        ForEach(info.githubFolders, id: \.self) { path in
                            Text(verbatim: path.isEmpty ? "/SKILL.md" : path).tag(path)
                        }
                    }.disabled(busy)
                }
                Text(verbatim: [info.declaredVersion, String(info.latestVersion.prefix(10))].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.callout.monospacedDigit()).textSelection(.enabled)
                Text("library.skills.github.trust").font(.callout).foregroundStyle(VeilTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
            if let failure { Text(verbatim: failure).foregroundStyle(VeilTheme.danger).textSelection(.enabled) }
            HStack {
                if failure != nil { SkillTokenButton(labeled: true) }
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("action.cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(locksDismissal)
                Button {
                    Task { await submit() }
                } label: {
                    if marketEntry != nil {
                        Text(info != nil ? "library.skills.market.install" : failure == nil ? "library.skills.market.checking" : "agents.retry")
                    } else {
                        Text(info == nil ? "library.skills.github.find" : "library.import")
                    }
                }
                .buttonStyle(PrimaryCapsuleStyle()).keyboardShortcut(.defaultAction)
                .disabled(busy || address.isEmpty || host.agentLibrary.saving || !host.isConnected)
            }
        }
        .padding(22).frame(width: 500).interactiveDismissDisabled(locksDismissal)
        .onChange(of: host.agentLibrary.skillTokenRevision) {
            if failure != nil && info == nil && !busy { Task { await submit() } }
        }
        .task {
            guard let marketEntry, address.isEmpty,
                  let url = marketEntry.marketURL else { return }
            address = url.absoluteString
            await submit()
        }
    }

    private var verbatimPlaceholder: String { "https://github.com/owner/repo" }

    private func submit() async {
        guard !busy else { return }
        busy = true
        failure = nil
        defer { busy = false }
        var request = VPLibraryRequest()
        request.githubURL = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.githubURL.isEmpty else { return }
        if let info {
            request.githubFolder = folder
            request.expectedVersion = info.latestVersion
            let library = host.agentLibrary
            let previous = Set(library.catalog.skills.map(\.id))
            if await library.save(host, .skillPut, request) {
                if let skill = library.catalog.skills.first(where: { !previous.contains($0.id) }) {
                    installed(skill.id)
                }
                dismiss()
            } else {
                failure = library.error
                library.error = nil
                self.info = nil
            }
        } else {
            do {
                let result: VPSkillUpdateInfo = try await host.request(.skillUpdateCheck, request)
                guard !Task.isCancelled else { return }
                guard let first = result.githubFolders.first, marketEntry == nil || first == marketEntry?.folder else {
                    failure = String(localized: "library.skills.github.failed")
                    return
                }
                folder = first
                info = result
            } catch {
                guard !Task.isCancelled else { return }
                failure = AgentLibraryModel.githubMessage(error) ?? String(localized: "library.skills.github.failed")
            }
        }
    }
}
