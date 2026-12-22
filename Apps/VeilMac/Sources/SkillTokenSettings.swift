import SwiftUI
import VeilProtocol
import VeilUI

struct SkillTokenButton: View {
    var labeled = false
    @State private var showing = false

    var body: some View {
        Group {
            if labeled {
                Button("settings.github.title") { showing = true }.buttonStyle(.link)
            } else {
                ChromeButton("key", help: "settings.github.title") { showing = true }
            }
        }
        .sheet(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 12) {
                Label("settings.github.title", systemImage: "key").font(.title2.bold())
                Text("settings.github.hint").foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                SkillTokenSettings(inSheet: true)
            }
            .padding(22).frame(width: 470)
        }
    }
}

struct SkillTokenSettings: View {
    var inSheet = false
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var draft = ""
    @State private var busy = false
    @State private var failure: String?
    @State private var confirming = false
    @State private var ready = false

    private var configured: Bool { host.agentLibrary.skillTokenConfigured }
    private var canSave: Bool {
        host.isConnected && ready && !busy && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if ready {
                    Label(configured ? "settings.github.saved" : "settings.github.anonymous",
                          systemImage: configured ? "checkmark.circle.fill" : "person")
                        .foregroundStyle(configured ? VeilTheme.added : VeilTheme.secondaryText)
                } else if failure != nil {
                    Button("agents.retry") { Task { await load() } }
                }
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Link("settings.github.create", destination: URL(string: "https://github.com/settings/personal-access-tokens/new")!)
            }
            HStack(spacing: 10) {
                SecureField(configured ? "settings.github.replace" : "settings.github.placeholder", text: $draft)
                    .textFieldStyle(.roundedBorder).focused($focused).disabled(!ready || busy)
                    .onSubmit { if canSave { Task { await save() } } }
                    .onChange(of: draft) { if ready { failure = nil } }
                Button("settings.github.save") { Task { await save() } }
                    .buttonStyle(PrimaryCapsuleStyle()).disabled(!canSave)
            }
            if let failure {
                Text(verbatim: failure).foregroundStyle(VeilTheme.danger).fixedSize(horizontal: false, vertical: true)
            }
            if inSheet || (ready && configured) {
                HStack {
                    if ready && configured {
                        Button("settings.github.remove", role: .destructive) { confirming = true }
                            .disabled(busy)
                            .confirmationDialog("settings.github.confirm", isPresented: $confirming, titleVisibility: .visible) {
                                Button("action.remove", role: .destructive) { Task { await save(remove: true) } }
                                Button("action.cancel", role: .cancel) {}
                            }
                    }
                    Spacer()
                    if inSheet {
                        Button("action.done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                    }
                }
            }
        }
        .interactiveDismissDisabled(inSheet && busy)
        .task(id: host.isConnected) { await load() }
        .onDisappear { draft = "" }
    }

    private func load() async {
        ready = false
        failure = nil
        guard host.isConnected else { draft = ""; failure = String(localized: "settings.parallel.unavailable"); return }
        do {
            let status = try await host.request(.skillTokenStatusGet, VPEmpty())
            guard !Task.isCancelled else { return }
            host.agentLibrary.skillTokenConfigured = status.configured
            ready = true
            if inSheet { focused = true }
        } catch {
            if !Task.isCancelled { failure = AgentLibraryModel.message(error) }
        }
    }

    private func save(remove: Bool = false) async {
        guard !busy, remove || canSave else { return }
        busy = true
        failure = nil
        defer { busy = false }
        do {
            let status = try await host.request(.skillTokenSet, .with {
                $0.token = remove ? "" : draft
                $0.remove = remove
            })
            draft = ""
            host.agentLibrary.skillTokenConfigured = status.configured
            if inSheet { dismiss() }
            host.agentLibrary.skillTokenRevision += 1
        } catch {
            if (error as? VPRemoteError)?.code == VPErrorCode.secretUnavailable {
                failure = AgentLibraryModel.message(error)
            } else {
                failure = AgentLibraryModel.githubMessage(error) ?? String(localized: "settings.github.failed")
            }
        }
    }
}
