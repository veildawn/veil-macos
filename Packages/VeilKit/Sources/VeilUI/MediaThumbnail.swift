import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct MediaThumbnail: Sendable {
    let image: CGImage
    let dimensions: String

    // Match the three conversation layouts at 2x. Only the full card can
    // scroll inside a tall image, so only it needs pixels beyond the frame.
    enum Layout: String, Sendable {
        case card, attachment, tool

        var size: CGSize {
            switch self {
            case .card: CGSize(width: 520, height: 360)
            case .attachment: CGSize(width: 340, height: 260)
            case .tool: CGSize(width: 180, height: 120)
            }
        }

        func pixelLimit(width: Int, height: Int) -> Int {
            let w = Int(size.width) * 2, h = Int(size.height) * 2
            if self == .card, height > width * 2 { return min(4096, w * height / width) }
            return width >= height ? min(w, h * width / height) : h
        }
    }

    // Serialize ImageIO work off the main actor. Queued requests check
    // cancellation before opening a file, and duplicates reuse the first decode.
    actor Decoder {
        static let shared = Decoder()

        private func file(_ url: URL, blobRoot: URL?) -> URL? {
            guard !Task.isCancelled, url.isFileURL else { return nil }
            guard let blobRoot else { return url }
            let resolved = url.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(blobRoot.resolvingSymlinksInPath().path + "/") else { return nil }
            return resolved
        }

        func load(_ url: URL, layout: Layout, blobRoot: URL? = nil) -> MediaThumbnail? {
            guard let file = file(url, blobRoot: blobRoot) else { return nil }
            return read(file, layout: layout, displayURL: url)
        }

        // Let distant placeholders settle before the reader reaches them.
        // Only inspect the header, under the same access limits as a preview.
        func aspectRatio(_ url: URL, context: MarkdownMediaContext?, blobRoot: URL?) -> CGFloat? {
            guard let file = file(url, blobRoot: blobRoot), context?.allowsThumbnail(file) != false,
                  fileInfo(file) != nil, let source = Source(file) else { return nil }
            return CGFloat(source.width) / CGFloat(source.height)
        }
    }

    // NSCache synchronizes access from thumbnail workers. Keep decoded pixels
    // bounded and revalidate the file after the caller checks the allowed root.
    private final class Cache: @unchecked Sendable {
        final class Entry {
            let thumbnail: MediaThumbnail
            let info: URLResourceValues

            init(_ thumbnail: MediaThumbnail, info: URLResourceValues) {
                self.thumbnail = thumbnail
                self.info = info
            }
        }
        let images = NSCache<NSString, Entry>()
        let ratios = NSCache<NSURL, NSNumber>()

        init() {
            images.totalCostLimit = 48 * 1024 * 1024
            images.countLimit = 64
            ratios.countLimit = 2048
        }
    }

    private static let cache = Cache()

    static func clearCache() {
        cache.images.removeAllObjects()
        cache.ratios.removeAllObjects()
    }

    // Reserve the previous extent while the worker rechecks access and file
    // identity. Never display previously decoded pixels before those checks.
    static func cachedAspectRatio(_ url: URL) -> CGFloat? {
        cache.ratios.object(forKey: url as NSURL).map { CGFloat($0.doubleValue) }
    }

    private var ratio: NSNumber {
        NSNumber(value: Double(image.width) / Double(image.height))
    }

    private static func fileInfo(_ file: URL) -> URLResourceValues? {
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey,
                                                            .contentModificationDateKey, .fileResourceIdentifierKey]),
              info.isRegularFile == true, let size = info.fileSize, size <= LocalImagePreview.byteLimit else { return nil }
        return info
    }

    private struct Source {
        let image: CGImageSource
        let width: Int
        let height: Int
        let dimensions: String

        init?(_ file: URL) {
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
                  let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = metadata[kCGImagePropertyPixelWidth] as? Int,
                  let h = metadata[kCGImagePropertyPixelHeight] as? Int,
                  w > 0, h > 0, w <= 100_000_000 / h else { return nil }
            let rotated = (5...8).contains(metadata[kCGImagePropertyOrientation] as? Int ?? 1)
            image = source
            width = rotated ? h : w
            height = rotated ? w : h
            dimensions = "\(w) × \(h)"
        }
    }

    static func read(_ url: URL, layout: Layout = .card, displayURL: URL? = nil) -> Self? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        // A URL can carry cached resource values from a previous appearance.
        let file = URL(fileURLWithPath: url.path)
        guard let info = fileInfo(file) else { return nil }
        let key = "\(layout.rawValue):\(file.path)" as NSString
        let ratioKey = (displayURL ?? url) as NSURL
        if let entry = cache.images.object(forKey: key),
           let identifier = info.fileResourceIdentifier, identifier.isEqual(entry.info.fileResourceIdentifier),
           info.contentModificationDate == entry.info.contentModificationDate, info.fileSize == entry.info.fileSize {
            cache.ratios.setObject(entry.thumbnail.ratio, forKey: ratioKey)
            return entry.thumbnail
        }
        guard let source = Source(file), !Task.isCancelled,
              let image = CGImageSourceCreateThumbnailAtIndex(source.image, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: layout.pixelLimit(width: source.width, height: source.height)
              ] as CFDictionary) else { return nil }
        let thumbnail = Self(image: image, dimensions: source.dimensions)
        cache.ratios.setObject(thumbnail.ratio, forKey: ratioKey)
        if info.fileResourceIdentifier != nil, info.contentModificationDate != nil {
            let entry = Cache.Entry(thumbnail, info: info)
            cache.images.setObject(entry, forKey: key, cost: image.bytesPerRow * image.height)
        }
        return thumbnail
    }
}

/// A single reply can contain many images even in a lazy timeline. Keep a
/// screen of previews ready on either side and leave the layout intact beyond it.
struct TimelineImageTask: ViewModifier {
    var request = 0
    let load: @MainActor () async -> Void
    let release: @MainActor () -> Void
    @Environment(\.isThreadPageActive) private var active
    @State private var near = false

    func body(content: Content) -> some View {
        let ready = active && near
        content
            .onGeometryChange(for: Bool.self) { geometry in
                guard let bounds = geometry.bounds(of: .scrollView) else { return true }
                return bounds.insetBy(dx: 0, dy: -bounds.height)
                    .intersects(CGRect(origin: .zero, size: geometry.size))
            } action: { near = $0 }
            .task(id: ready ? request : nil) {
                if ready { await load() }
                else if !near { release() }
            }
    }
}

struct TimelineImagePlaceholder: View {
    let url: URL
    let layout: MediaThumbnail.Layout
    var context: MarkdownMediaContext?
    var blobRoot: URL?
    @Environment(\.isThreadPageActive) private var active
    @State private var measuredRatio: CGFloat?

    var body: some View {
        let known = measuredRatio ?? MediaThumbnail.cachedAspectRatio(url)
        let ratio = known ?? layout.size.width / layout.size.height
        VeilTheme.surface
            .aspectRatio(ratio, contentMode: .fit)
            .frame(maxWidth: layout.size.width, maxHeight: layout.size.height,
                   alignment: layout == .attachment ? .trailing : .leading)
            .overlay { Image(systemName: "photo").foregroundStyle(.tertiary) }
            .task(id: active, priority: .utility) {
                guard active, known == nil else { return }
                // Visible thumbnails normally replace this view immediately.
                // Skip header work for those and for rows that fly past.
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                let value = await MediaThumbnail.Decoder.shared.aspectRatio(url, context: context, blobRoot: blobRoot)
                if !Task.isCancelled { measuredRatio = value }
            }
    }
}
