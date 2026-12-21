import SwiftUI
import VeilProtocol
import VeilUI

struct GitHubSkillSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let installed: (String) -> Void
    @State private var address = ""
    @State private var info: VPSkillUpdateInfo?
    @State private var folder = ""
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("library.skills.github", systemImage: "link").font(.title2.bold())
            Text("library.skills.github.hint").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField(verbatimPlaceholder, text: $address)
                .textFieldStyle(.roundedBorder).disabled(busy)
                .onChange(of: address) { info = nil; failure = nil }
            if let info {
                Picker("library.skills", selection: $folder) {
                    ForEach(info.githubFolders, id: \.self) { path in
                        Text(verbatim: path.isEmpty ? "/SKILL.md" : path).tag(path)
                    }
                }.disabled(busy)
                Text(verbatim: [info.declaredVersion, String(info.latestVersion.prefix(10))].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.callout.monospacedDigit()).textSelection(.enabled)
                Text("library.skills.github.trust").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let failure { Text(verbatim: failure).foregroundStyle(VeilTheme.danger).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("action.cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button {
                    Task { await submit() }
                } label: {
                    Text(info == nil ? "library.skills.github.find" : "library.import")
                }
                .buttonStyle(PrimaryCapsuleStyle()).keyboardShortcut(.defaultAction)
                .disabled(busy || address.isEmpty || host.agentLibrary.saving || !host.isConnected)
            }
        }
        .padding(22).frame(width: 500).interactiveDismissDisabled(busy)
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
                guard let first = result.githubFolders.first else { failure = String(localized: "library.skills.github.failed"); return }
                folder = first
                info = result
            } catch { failure = String(localized: "library.skills.github.failed") }
        }
    }
}
