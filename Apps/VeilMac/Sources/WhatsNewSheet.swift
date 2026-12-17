import SwiftUI
import VeilUI

struct WhatsNewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var updates = AppUpdates.shared

    static let version = HostLauncher.appVersion

    @Environment(\.locale) private var locale
    @State private var state = LoadState.loading
    @State private var attempt = 0

    private enum LoadState {
        case loading, loaded(String), empty, failed
    }

    private func load() async {
        guard let source = updates.source else { return }
        state = .loading
        do {
            let notes = try await source.releaseNotes(chinese: locale.language.languageCode == "zh")
            guard !Task.isCancelled else { return }
            state = notes.map(LoadState.loaded) ?? .empty
        } catch {
            if !Task.isCancelled { state = .failed }
        }
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .loading:
            ProgressView("whatsNew.loading").controlSize(.small)
        case .loaded(let notes):
            let markdown = MarkdownView(notes, fontSize: 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .environment(\.openURL, OpenURLAction { url in
                    url.scheme?.lowercased() == "https" ? .systemAction : .discarded
                })
            ViewThatFits(in: .vertical) {
                markdown.fixedSize(horizontal: false, vertical: true)
                ScrollView { markdown }
            }
        case .empty, .failed:
            VStack(spacing: 12) {
                if case .empty = state {
                    Text("whatsNew.empty")
                } else {
                    Text("whatsNew.failed")
                }
                Button("conversation.retry") { attempt += 1 }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 56, height: 56).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("guide.whatsNew").font(.title.bold()).accessibilityAddTraits(.isHeader)
                    Text(verbatim: Self.version).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                if let source = updates.source,
                   let url = URL(string: "https://github.com/\(source.repository)/releases") {
                    Link(destination: url) {
                        Label("whatsNew.history", systemImage: "arrow.up.right")
                    }
                }
            }
            .padding(.horizontal, 22).padding(.top, 22)

            if updates.source != nil {
                content
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 132, maxHeight: 320)
                    .padding(.horizontal, 28).padding(.vertical, 20)
                    .task(id: attempt) { await load() }
            } else {
                Text("release.unconfigured").foregroundStyle(.secondary).padding(28)
            }

            Divider()
            HStack {
                if updates.source != nil {
                    Button("release.check") { updates.check() }.disabled(!updates.canCheck)
                }
                Spacer()
                Button("palette.close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
        .frame(width: 520)
    }
}
