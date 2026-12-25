import AppKit
import AVFoundation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

public struct ImageQuoteAction: Sendable {
    let threadID: String
    private let attach: @MainActor @Sendable (URL) -> Void

    public init(threadID: String, attach: @escaping @MainActor @Sendable (URL) -> Void) {
        self.threadID = threadID
        self.attach = attach
    }

    @MainActor public func button(for url: URL) -> some View {
        Button { attach(url) } label: {
            Label { Text("media.quote", bundle: .module) } icon: { Image(systemName: "quote.bubble") }
        }
    }
}

extension EnvironmentValues {
    @Entry public var veilImageQuote: ImageQuoteAction?
}

/// The preview window owns the original independently of the conversation row.
public struct LocalImagePreview: Codable, Hashable, Sendable {
    public let url: URL
    public let title: String
    public let threadID: String?

    init(url: URL, title: String, quote: ImageQuoteAction? = nil) {
        self.url = url
        self.title = title
        self.threadID = quote?.threadID
    }

    static let byteLimit = 64 * 1024 * 1024

    public func read() throws -> Data {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true else { throw CocoaError(.fileReadUnsupportedScheme) }
        guard let size = info.fileSize, size <= Self.byteLimit else { throw CocoaError(.fileReadTooLarge) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: Self.byteLimit + 1), data.count <= Self.byteLimit else {
            throw CocoaError(.fileReadTooLarge)
        }
        return data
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
    @Environment(\.openWindow) private var openWindow
    @Environment(\.veilImageQuote) private var quote
    /// When true a group of cards keeps one compact row: click a thumbnail to
    /// open the original in the preview window, click elsewhere to dismiss.
    var compactRow = false
    let url: URL
    let kind: MarkdownMedia.Kind
    let alt: String
    let context: MarkdownMediaContext?
    private var thumbnailOnly = false

    public init(generatedImage url: URL) {
        self.init(url: url, kind: .image, alt: "", context: nil)
    }

    init(viewedImage url: URL, context: MarkdownMediaContext) {
        self.init(url: url, kind: .image, alt: "", context: context)
        thumbnailOnly = true
    }

    /// A compact image entry for horizontal thumbnail strips: the whole tile
    /// opens the original, and hover surfaces the save control.
    init(compactRowImage url: URL, context: MarkdownMediaContext?) {
        self.init(url: url, kind: .image, alt: "", context: context)
        compactRow = true
        thumbnailOnly = true
    }

    init(url: URL, kind: MarkdownMedia.Kind, alt: String, context: MarkdownMediaContext?, compactRow: Bool = false) {
        self.url = url
        self.kind = kind
        self.alt = alt
        self.context = context
        self.compactRow = compactRow
        thumbnailOnly = compactRow
    }

    @State private var content: MediaInspection?
    @State private var bytes: Int?
    @State private var missing = false
    @State private var preview: URL?
    @State private var request = 0
    @State private var page = 1
    @State private var loading = true
    @State private var player: AVPlayer?
    @State private var fitLongImage = false
    @State private var hovered = false

    private var imageLayout: MediaThumbnail.Layout { compactRow ? .attachment : (thumbnailOnly ? .tool : .card) }
    private var title: String { alt.isEmpty ? url.lastPathComponent : alt }
    private var ext: String { url.pathExtension.uppercased() }
    private var isImage: Bool { kind == .image || ext == "SVG" }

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
        case .video(_, _, let dimensions): if !dimensions.isEmpty { values.append(dimensions) }
        case .audio(_, _, let rate):
            if let rate { values.append(String(format: "%g kHz", rate / 1000)) }
        default: break
        }
        if let bytes { values.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) }
        return values.joined(separator: "  ·  ")
    }

    public var body: some View {
        if kind == .image {
            media.modifier(TimelineImageTask(request: request, load: load) {
                // A click can authorize a single preview outside the workspace.
                // Keep that result instead of replaying the click on every pass.
                if request == 0, case .image = content {
                    content = nil
                    loading = true
                }
            })
        } else {
            media.task(id: [request, page]) { await load() }
        }
    }

    private var media: some View {
        VStack(alignment: .leading, spacing: 0) {
            if thumbnailOnly {
                imageThumbnail
            } else {
                card
            }
        }
        .contextMenu {
            if isImage, content != nil, !missing, !isUnavailable, let quote {
                quote.button(for: url)
                Divider()
            }
            Button { open() } label: { Text("media.preview", bundle: .module) }
            if case .image(let thumbnail) = content {
                if !thumbnailOnly, thumbnail.image.height > thumbnail.image.width * 2 {
                    Button { fitLongImage.toggle() } label: {
                        Text(fitLongImage ? "media.width" : "media.fit", bundle: .module)
                    }
                }
                Button { copyImage() } label: { Text("media.copy", bundle: .module) }
            }
            Button { save() } label: { Text("media.save", bundle: .module) }
            if context == nil {
                Button { reveal() } label: { Text("media.reveal", bundle: .module) }
            }
        }
        .quickLookPreview($preview)
        .onHover { hovered = $0 }
        .onDisappear { player?.pause() }
    }

    @ViewBuilder private var imageThumbnail: some View {
        if case .image(let thumbnail) = content, !missing {
            Button { open() } label: {
                imageTile(thumbnail.image)
                    .overlay(alignment: .topTrailing) { if compactRow { saveOverlay } }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: title))
            .help(Text("media.preview", bundle: .module))
        } else if loading {
            TimelineImagePlaceholder(url: url, layout: imageLayout, context: context)
        } else {
            Button { retry() } label: {
                Label {
                    Text(missing || isUnavailable ? "media.unavailable" : "media.preview", bundle: .module)
                } icon: {
                    Image(systemName: missing || isUnavailable ? "arrow.clockwise" : "photo")
                }
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// A compact tile keeps one row height for thumbnail strips; larger
    /// layouts scale the image as before.
    @ViewBuilder private func imageTile(_ image: CGImage) -> some View {
        let resize = imageLayout == .attachment
        if resize {
            Image(decorative: image, scale: 2)
                .resizable()
                .scaledToFill()
                .frame(width: imageLayout.size.width, height: imageLayout.size.height)
                .background(VeilTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
        } else {
            Image(decorative: image, scale: 2)
                .resizable().scaledToFit()
                .background(VeilTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VeilTheme.border))
                .frame(maxWidth: imageLayout.size.width, maxHeight: imageLayout.size.height, alignment: .leading)
        }
    }

    /// The only visible control on a compact tile: hover reveals saving the
    /// original next to the click-to-preview affordance.
    @ViewBuilder private var saveOverlay: some View {
        Image(systemName: "arrow.down.to.line")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(.black.opacity(0.55), in: Circle())
            .contentShape(Circle())
            .onTapGesture { save() }
            .help(Text("media.save", bundle: .module))
            .accessibilityLabel(Text("media.save", bundle: .module))
            .opacity(hovered ? 1 : 0)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch content {
            case .image(let thumbnail):
                let image = thumbnail.image
                let alpha = [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
                if image.height > image.width * 2, !fitLongImage {
                    ScrollView(.vertical) {
                        picture(image, transparent: alpha, scrollable: true)
                    }
                    .frame(height: imageLayout.size.height)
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
            if kind == .image && loading {
                TimelineImagePlaceholder(url: url, layout: .card, context: context)
            } else if isImage && loading {
                ProgressView().controlSize(.small).padding(12)
            } else if !isImage || content == nil || missing || isUnavailable {
                controls
            }
            if case let .audio(peaks, duration, _) = content {
                MediaAudio(url: url, peaks: peaks, duration: duration, player: $player)
            }
        }
        .frame(maxWidth: imageLayout.size.width)
        .background(VeilTheme.background)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(VeilTheme.border))
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint).frame(width: 32, height: 32)
                .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            Button { open(fileLink: true) } label: {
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
                .frame(maxWidth: .infinity, maxHeight: scrollable ? nil : imageLayout.size.height)
                .background {
                    if transparent {
                        Canvas { context, size in
                            var squares = Path()
                            for y in stride(from: 0, to: Int(size.height), by: 12) {
                                for x in stride(from: y % 24 == 0 ? 0 : 12, to: Int(size.width), by: 24) {
                                    squares.addRect(CGRect(x: x, y: y, width: 12, height: 12))
                                }
                            }
                            context.fill(squares, with: .color(.primary.opacity(0.045)))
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
        let layout = imageLayout
        let force = request > 0
        let task = Task.detached(priority: .userInitiated) { [url, context, kind, page] () -> (Int?, MediaInspection?) in
            guard force || context?.allowsThumbnail(url) != false else { return (nil, nil) }
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize else { return (nil, .unavailable) }
            guard !Task.isCancelled else { return (nil, nil) }
            return (size, await MediaInspection.read(url, kind: kind, page: page, layout: layout))
        }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled else { return }
        loading = false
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

    private func open(fileLink: Bool = false) {
        let previewImage = !fileLink && isImage
        if !previewImage, let openFile, context != nil {
            player?.pause()
            openFile(MarkdownFileReference(path: url.path))
            return
        }
        guard !loading else { return }
        if missing || (content == nil && !previewImage) { retry(); return }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            missing = true
            return
        }
        player?.pause()
        if previewImage {
            openWindow(value: LocalImagePreview(url: url, title: title, quote: quote))
        } else {
            preview = url
        }
    }

    private func reveal() { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    private func copyImage() {
        guard let original = NSImage(contentsOf: url) else { missing = true; return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([original])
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
