import SwiftUI
import AppKit

public struct RemoteMarkdownImage: Equatable, Hashable, Sendable {
    public let alt: String
    public let url: URL

    public init(alt: String, url: URL) {
        self.alt = alt
        self.url = url
    }
}

/// Extracts `![alt](https://...)` / `![alt](http://...)` image references so remote
/// images are never fetched automatically when rendering Markdown (SEC-06).
public enum MarkdownRemoteImages {
    public static func extract(from text: String) -> [RemoteMarkdownImage] {
        var seen: Set<URL> = []
        return MarkdownMedia.parts(text, context: nil).compactMap { part in
            guard case let .remote(image) = part, seen.insert(image.url).inserted else { return nil }
            return image
        }
    }
}

/// Click-to-load container for remote HTTP(S) Markdown images (SEC-06).
/// Never issues a network request until the user explicitly activates the load button.
struct MarkdownRemoteImageCard: View {
    let image: RemoteMarkdownImage
    @State private var loading = false
    @State private var failed = false
    @State private var loadedImage: NSImage?
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let loadedImage {
                let shape = RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius)
                Button { expanded = true } label: {
                    Image(nsImage: loadedImage).resizable().scaledToFit()
                        .clipShape(shape)
                        .overlay(shape.strokeBorder(VeilTheme.border.opacity(0.55)))
                        .frame(maxWidth: 520, maxHeight: 360, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: image.alt.isEmpty ? image.url.lastPathComponent : image.alt))
                .mediaHoverOverlay { MediaFileActions(save: nil, preview: { expanded = true }) }
                .sheet(isPresented: $expanded) {
                    Image(nsImage: loadedImage).resizable().scaledToFit()
                        .frame(minWidth: 320, idealWidth: 820, minHeight: 240, idealHeight: 580)
                        .overlay(alignment: .topTrailing) {
                            Button { expanded = false } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(MediaButtonStyle())
                            .background(.black.opacity(0.58), in: Circle())
                            .padding(10)
                            .keyboardShortcut(.cancelAction)
                        }
                }
            } else {
                placeholderCard
            }
        }
    }

    private var placeholderCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo")
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.secondaryText)

            VStack(alignment: .leading, spacing: 2) {
                if !image.alt.isEmpty {
                    Text(verbatim: image.alt)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                }
                Text(verbatim: image.url.host ?? image.url.absoluteString)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if failed {
                Text("markdown.remote_image.failed", bundle: .module)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.warning)
            }

            if loading {
                ProgressView().controlSize(.mini)
            } else {
                Button {
                    Task { await fetchImage() }
                } label: {
                    Text(failed ? "conversation.retry" : "markdown.remote_image.load", bundle: .module)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
    }

    @MainActor
    private func fetchImage() async {
        guard !loading else { return }
        loading = true
        failed = false
        defer { loading = false }
        do {
            let (data, response) = try await URLSession.shared.data(from: image.url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                failed = true
                return
            }
            guard data.count <= 10 * 1024 * 1024, let img = NSImage(data: data) else {
                failed = true
                return
            }
            loadedImage = img
        } catch {
            failed = true
        }
    }
}
