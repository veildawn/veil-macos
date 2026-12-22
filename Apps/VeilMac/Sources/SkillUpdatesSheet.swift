import SwiftUI
import VeilProtocol
import VeilUI

struct SkillUpdatesSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String?
    @State private var retry = 0

    private var packages: [[VPSkill]] {
        let installed = host.agentLibrary.catalog.skills.filter(\.supportsUpdates)
        let grouped = Dictionary(grouping: installed) { $0.githubURL.isEmpty ? $0.source : $0.id }
        return grouped.values.sorted { ($0.first?.name ?? "") < ($1.first?.name ?? "") }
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
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(rows, id: \.first?.id) { skills in
                        if let skill = skills.first {
                            if skill.id != rows.first?.first?.id { Divider() }
                            SkillPackageRow(skill: skill, count: skills.count, retry: retry, selection: $selection)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }.frame(height: min(380, CGFloat(rows.count) * 105))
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
    @State private var candidateLabel = ""

    private var availableLabel: String {
        if case let .available(version) = phase {
            if skill.isCommitPinnedBuiltin { return String(version.prefix(10)) }
            if skill.githubURL.isEmpty { return "v" + version }
            return candidateLabel.isEmpty || candidateLabel == skill.versionLabel ? String(version.prefix(10)) : candidateLabel
        }
        return ""
    }

    private var releaseURL: URL? {
        if !skill.githubURL.isEmpty {
            let revision: String
            if case let .available(candidate) = phase { revision = candidate } else { revision = skill.githubRevision }
            return URL(string: "https://github.com/\(skill.source)/commit/\(revision)")
        }
        let version: String
        if case let .available(candidate) = phase { version = candidate } else { version = skill.builtinVersion }
        if skill.isCommitPinnedBuiltin {
            return URL(string: "https://github.com/\(skill.source)/commit/\(version)")
        }
        let base = skill.isMattPocock ? "mattpocock/skills/releases/tag/v" : "pbakaus/impeccable/releases/tag/skill-v"
        return URL(string: "https://github.com/" + base + version)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                SkillArtwork(name: skill.isMattPocock ? "mattpocock" : (skill.isAnthropicDocuments ? "anthropic-docs" : skill.name), size: 44)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        if skill.isMattPocock {
                            Text("library.skills.matt").font(.headline)
                        } else if skill.isAnthropicDocuments {
                            Text("library.skills.anthropic_docs").font(.headline)
                        } else {
                            Text(verbatim: skill.githubURL.isEmpty ? skill.name.capitalized : skill.name).font(.headline)
                        }
                        if skill.isBuiltinCollection {
                            Text("library.skills.updates.count \(count)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 6) {
                        Text(verbatim: skill.versionLabel).foregroundStyle(.secondary)
                        if case .available = phase {
                            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: availableLabel).foregroundStyle(VeilTheme.accent).bold()
                        }
                        if let releaseURL {
                            Link(destination: releaseURL) {
                                if skill.githubURL.isEmpty && !skill.isCommitPinnedBuiltin { Text("library.skills.updates.release") }
                                else { Text("library.skills.github.commit") }
                            }.font(.caption)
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
                candidateLabel = info.declaredVersion
                let changed: Bool
                if !skill.githubURL.isEmpty {
                    changed = skill.githubRevision != info.latestVersion
                } else if skill.isCommitPinnedBuiltin {
                    changed = skill.builtinVersion != info.latestVersion
                } else {
                    changed = skill.builtinVersion.compare(info.latestVersion, options: .numeric) == .orderedAscending
                }
                phase = changed ? .available(info.latestVersion) : .current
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
                Text(skill.isBuiltinCollection ? "library.skills.updates.collection" : "library.skills.updates.install")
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
            selection = library.catalog.skills.first {
                $0.source == selected.source && (selected.githubURL.isEmpty ? $0.name == selected.name : $0.githubFolder == selected.githubFolder)
            }?.id
        }
        phase = .installed
    }
}
