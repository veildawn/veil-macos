import AppKit
import AVFoundation
import ImageIO
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct MediaThumbnail: Sendable {
    let image: CGImage
    let dimensions: String

    static func read(_ url: URL) -> Self? {
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size <= 64 * 1024 * 1024,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
              let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = metadata[kCGImagePropertyPixelWidth] as? Int,
              let height = metadata[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 100_000_000 / height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: height > width * 2 ? min(4096, 1040 * height / width) : 1040
              ] as CFDictionary) else { return nil }
        return Self(image: image, dimensions: "\(width) × \(height)")
    }
}

extension MarkdownMediaContext {
    /// Resolve symlinks before deciding whether to load a thumbnail without a click.
    func allowsThumbnail(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        var roots = [URL.temporaryDirectory, URL(fileURLWithPath: "/tmp", isDirectory: true)]
        if let workspaceRoot, workspaceRoot.hasPrefix("/") {
            roots.append(URL(fileURLWithPath: workspaceRoot, isDirectory: true))
        }
        return roots.contains { path.hasPrefix($0.resolvingSymlinksInPath().path + "/") }
    }
}

/// Generated images and local Markdown references share the same preview controls.
public struct LocalMediaCard: View {
    @Environment(\.veilOpenFileLink) private var openFile
    let url: URL
    let kind: MarkdownMedia.Kind
    let alt: String
    let context: MarkdownMediaContext?

    public init(generatedImage url: URL) {
        self.init(url: url, kind: .image, alt: "", context: nil)
    }

    init(url: URL, kind: MarkdownMedia.Kind, alt: String, context: MarkdownMediaContext?) {
        self.url = url
        self.kind = kind
        self.alt = alt
        self.context = context
    }

    @State private var content: MediaInspection?
    @State private var bytes: Int?
    @State private var copied = false
    @State private var missing = false
    @State private var preview: URL?
    @State private var request = 0
    @State private var page = 1
    @State private var loading = false
    @State private var player: AVPlayer?
    @State private var fitLongImage = false

    private var title: String { alt.isEmpty ? url.lastPathComponent : alt }
    private var ext: String { url.pathExtension.uppercased() }

    private var symbol: String {
        switch kind {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .document:
            switch ext {
            case "SVG": "beziercurve"
            case "XLS", "XLSX", "NUMBERS": "tablecells"
            case "PPT", "PPTX", "KEY": "rectangle.on.rectangle"
            default: "doc.richtext"
            }
        }
    }

    private var tint: Color {
        switch kind {
        case .image: VeilTheme.link
        case .video: .purple
        case .audio: VeilTheme.link
        case .document:
            switch ext {
            case "PDF": .red
            case "XLS", "XLSX", "NUMBERS": .green
            case "PPT", "PPTX", "KEY": .orange
            default: .teal
            }
        }
    }

    private var details: String {
        var values = [ext]
        switch content {
        case .image(let thumbnail): values.append(thumbnail.dimensions)
        case .video(_, _, let dimensions): if !dimensions.isEmpty { values.append(dimensions) }
        case .audio(_, _, let rate):
            if let rate { values.append(String(format: "%g kHz", rate / 1000)) }
        default: break
        }
        if let bytes { values.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) }
        return values.joined(separator: "  ·  ")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch content {
            case .image(let thumbnail):
                let image = thumbnail.image
                let alpha = [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
                if image.height > image.width * 2, !fitLongImage {
                    ScrollView(.vertical) {
                        picture(image, transparent: alpha, scrollable: true)
                    }
                    .frame(height: 360)
                    .scrollIndicators(.visible)
                } else {
                    picture(image, transparent: alpha)
                }
            case let .video(poster, duration, _):
                MediaMovie(url: url, poster: poster, duration: duration, player: $player)
            case let .page(image, number, count):
                document(image, number: number, count: count)
            case .cover(let image):
                picture(image, transparent: ext == "SVG")
            default: EmptyView()
            }
            controls
            if case let .audio(peaks, duration, _) = content {
                MediaAudio(url: url, peaks: peaks, duration: duration, player: $player)
            }
        }
        .frame(maxWidth: 520)
        .background(VeilTheme.background)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(VeilTheme.border))
        .contextMenu {
            Button { open() } label: { Text("media.preview", bundle: .module) }
            if case .image = content {
                Button { copyImage() } label: { Text("media.copy", bundle: .module) }
            }
            Button { save() } label: { Text("media.save", bundle: .module) }
            Button { reveal() } label: { Text("media.reveal", bundle: .module) }
        }
        .quickLookPreview($preview)
        .onDisappear { player?.pause() }
        .task(id: [request, page]) { await load() }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint).frame(width: 32, height: 32)
                .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            Button { open() } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.system(size: 13, weight: .medium)).truncationMode(.middle)
                    if missing || isUnavailable {
                        Text("media.unavailable", bundle: .module).font(.caption).foregroundStyle(VeilTheme.warning)
                    } else {
                        Text(verbatim: details).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(url.path)
            HStack(spacing: 2) {
                if loading {
                    ProgressView().controlSize(.small)
                } else if missing {
                    action("arrow.clockwise", "conversation.retry") { retry() }
                } else {
                    if case .image(let thumbnail) = content {
                        if thumbnail.image.height > thumbnail.image.width * 2 {
                            action(fitLongImage ? "arrow.left.and.right" : "arrow.up.and.down",
                                   fitLongImage ? "media.width" : "media.fit") { fitLongImage.toggle() }
                        }
                        action(copied ? "checkmark" : "square.on.square", "media.copy") { copyImage() }
                            .task(id: copied) {
                                guard copied else { return }
                                try? await Task.sleep(for: .seconds(1.5))
                                copied = false
                            }
                    }
                    if isUnavailable { action("arrow.clockwise", "conversation.retry") { retry() } }
                    action("arrow.down.to.line", "media.save") { save() }
                    action("arrow.up.left.and.arrow.down.right", "media.preview") { open() }
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
    }

    private var isUnavailable: Bool {
        if case .unavailable = content { return true }
        return false
    }

    private func action(_ symbol: String, _ label: LocalizedStringKey, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).foregroundStyle(.secondary)
        .help(Text(label, bundle: .module)).accessibilityLabel(Text(label, bundle: .module))
    }

    private func picture(_ image: CGImage, transparent: Bool, scrollable: Bool = false) -> some View {
        Button { open() } label: {
            Image(decorative: image, scale: 2).resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: scrollable ? nil : 360)
                .background {
                    if transparent {
                        Canvas { context, size in
                            for y in stride(from: 0, to: Int(size.height), by: 12) {
                                for x in stride(from: y % 24 == 0 ? 0 : 12, to: Int(size.width), by: 24) {
                                    context.fill(Path(CGRect(x: x, y: y, width: 12, height: 12)),
                                                 with: .color(.primary.opacity(0.045)))
                                }
                            }
                        }
                    }
                }
                .background(VeilTheme.surface).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(Text(verbatim: title))
        .help(Text("media.preview", bundle: .module))
    }

    private func document(_ image: CGImage, number: Int, count: Int) -> some View {
        VStack(spacing: 8) {
            Button { open() } label: {
                Image(decorative: image, scale: 2).resizable().scaledToFit()
                    .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
                    .frame(maxWidth: .infinity, maxHeight: 300)
            }
            .buttonStyle(.plain).accessibilityLabel(Text(verbatim: title))
            if count > 1 {
                HStack(spacing: 8) {
                    action("chevron.left", "media.previous") { page -= 1 }.disabled(number <= 1 || loading)
                    Text(verbatim: "\(number) / \(count)").font(.system(size: 12).monospacedDigit())
                    action("chevron.right", "media.next") { page += 1 }.disabled(number >= count || loading)
                }
                .padding(.horizontal, 5).background(VeilTheme.background, in: Capsule())
            }
        }
        .padding(12).background(VeilTheme.surface)
    }

    private func load() async {
        if let content {
            guard case .page(_, let current, _) = content, current != page else { return }
        }
        loading = true
        defer { loading = false }
        let force = request > 0
        let task = Task.detached(priority: .userInitiated) { [url, context, kind, page] () -> (Int?, MediaInspection?) in
            guard force || context?.allowsThumbnail(url) != false else { return (nil, nil) }
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize else { return (nil, .unavailable) }
            guard !Task.isCancelled else { return (nil, nil) }
            return (size, await MediaInspection.read(url, kind: kind, page: page))
        }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled else { return }
        bytes = result.0
        content = result.1
        missing = bytes == nil && content != nil
    }

    private func retry() {
        player?.pause()
        player = nil
        content = nil
        missing = false
        page = 1
        request += 1
    }

    private func open() {
        guard !loading else { return }
        if content == nil || missing { retry(); return }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            missing = true
            return
        }
        player?.pause()
        if let openFile, let root = context?.workspaceRoot,
           url.standardizedFileURL.path.hasPrefix(URL(fileURLWithPath: root).standardizedFileURL.path + "/") {
            openFile(MarkdownFileReference(path: url.path))
        } else {
            preview = url
        }
    }

    private func reveal() { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    private func copyImage() {
        guard let original = NSImage(contentsOf: url) else { missing = true; return }
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.writeObjects([original])
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.allowedContentTypes = [UTType(filenameExtension: url.pathExtension) ?? .data]
        guard panel.runModal() == .OK, let destination = panel.url, destination != url else { return }
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { [url] in
                    guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw CocoaError(.fileReadUnsupportedScheme)
                    }
                    let manager = FileManager.default
                    let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: destination, create: true)
                    defer { try? manager.removeItem(at: directory) }
                    let copy = directory.appendingPathComponent(destination.lastPathComponent)
                    try manager.copyItem(at: url.resolvingSymlinksInPath(), to: copy)
                    _ = try manager.replaceItemAt(destination, withItemAt: copy)
                }.value
            } catch {
                NSApp.presentError(error)
            }
        }
    }
}
