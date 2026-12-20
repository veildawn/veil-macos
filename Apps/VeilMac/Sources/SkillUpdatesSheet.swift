import SwiftUI
import VeilProtocol
import VeilUI

struct SkillUpdatesSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String?
    @State private var retry = 0

    private var packages: [[VPSkill]] {
        let installed = host.agentLibrary.catalog.skills.filter { !$0.builtinVersion.isEmpty }
        let grouped = Dictionary(grouping: installed, by: \.source)
        return grouped.values.sorted { $0.first?.isMattPocock == false && $1.first?.isMattPocock == true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 9) {
                SkillArtwork(name: "updates", size: 27)
                Text("library.skills.updates").font(.title2.bold())
            }
            Text("library.skills.updates.hint").foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            let rows = packages
            VStack(spacing: 0) {
                ForEach(rows, id: \.first?.source) { skills in
                    if let skill = skills.first {
                        if skill.source != rows.first?.first?.source { Divider() }
                        SkillPackageRow(skill: skill, count: skills.count, retry: retry, selection: $selection)
                    }
                }
            }
            .padding(.horizontal, 16)
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 12))
            HStack {
                Button { retry += 1 } label: {
                    Label("library.skills.updates.check", systemImage: "arrow.clockwise")
                }
                Spacer()
                Button("action.done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .disabled(host.agentLibrary.saving)
        }
        .padding(22).frame(width: 530)
        .interactiveDismissDisabled(host.agentLibrary.saving)
    }
}

private struct SkillPackageRow: View {
    private enum Phase {
        case checking, current, available(String), installing, installed, checkFailed, installFailed(String)
    }

    @Environment(HostStore.self) private var host
    let skill: VPSkill
    let count: Int
    let retry: Int
    @Binding var selection: String?
    @State private var phase = Phase.checking
    @State private var attempts = 0

    private var releaseURL: URL? {
        let version: String
        if case let .available(candidate) = phase { version = candidate } else { version = skill.builtinVersion }
        let base = skill.isMattPocock ? "mattpocock/skills/releases/tag/v" : "pbakaus/impeccable/releases/tag/skill-v"
        return URL(string: "https://github.com/" + base + version)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                SkillArtwork(name: skill.isMattPocock ? "mattpocock" : skill.name, size: 44)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        if skill.isMattPocock {
                            Text("library.skills.matt").font(.headline)
                        } else {
                            Text(verbatim: skill.name.capitalized).font(.headline)
                        }
                        if skill.isMattPocock {
                            Text("library.skills.updates.count \(count)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 6) {
                        Text("library.skills.version \(skill.builtinVersion)").foregroundStyle(.secondary)
                        if case let .available(version) = phase {
                            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                            Text("library.skills.version \(version)").foregroundStyle(VeilTheme.accent).bold()
                        }
                        if let releaseURL {
                            Link("library.skills.updates.release", destination: releaseURL).font(.caption)
                        }
                    }.monospacedDigit()
                }
                Spacer(minLength: 4)
                action
            }
            if case let .installFailed(message) = phase {
                Text(verbatim: message)
                    .font(.callout).foregroundStyle(VeilTheme.danger).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 16)
        .task(id: [retry, attempts]) {
            phase = .checking
            do {
                let info: VPSkillUpdateInfo = try await host.request(.skillUpdateCheck, VPLibraryRequest.with { $0.id = skill.id })
                guard !Task.isCancelled else { return }
                phase = skill.builtinVersion.compare(info.latestVersion, options: .numeric) == .orderedAscending
                    ? .available(info.latestVersion) : .current
            } catch {
                if !Task.isCancelled { phase = .checkFailed }
            }
        }
    }

    @ViewBuilder private var action: some View {
        switch phase {
        case .checking, .installing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                if case .checking = phase { Text("library.skills.updates.checking") }
                else { Text("library.skills.updates.installing") }
            }.foregroundStyle(.secondary)
        case .current, .installed:
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                if case .current = phase { Text("library.skills.current") }
                else { Text("library.skills.updated") }
            }.foregroundStyle(.secondary)
        case .checkFailed, .installFailed:
            VStack(alignment: .trailing, spacing: 5) {
                if case .checkFailed = phase {
                    Text("library.skills.updates.check_failed").font(.caption).foregroundStyle(VeilTheme.danger)
                }
                Button("agents.retry") { attempts += 1 }.disabled(host.agentLibrary.saving)
            }
        case let .available(version):
            Button {
                Task { await install(version) }
            } label: {
                Text(skill.isMattPocock ? "library.skills.updates.collection" : "library.skills.updates.install")
            }.buttonStyle(PrimaryCapsuleStyle()).disabled(host.agentLibrary.saving || !host.isConnected)
        }
    }

    private func install(_ version: String) async {
        let library = host.agentLibrary
        guard !library.saving else { return }
        let selected = library.catalog.skills.first { $0.id == selection && $0.source == skill.source }
        phase = .installing
        guard await library.save(host, .skillPut, .with {
            $0.id = skill.id
            $0.refreshFromSource = true
            $0.expectedVersion = version
        }) else {
            phase = .installFailed(library.error ?? String(localized: "library.skills.failed"))
            library.error = nil
            return
        }
        if let selected {
            selection = library.catalog.skills.first { $0.name == selected.name && $0.source == selected.source }?.id
        }
        phase = .installed
    }
}
