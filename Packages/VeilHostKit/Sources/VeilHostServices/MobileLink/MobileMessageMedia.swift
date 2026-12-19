import CryptoKit
import Foundation
import ImageIO
import Markdown
import VeilProtocol

private struct MediaReferenceWalker: MarkupWalker {
    var references: [String] = []

    mutating func visitImage(_ image: Image) {
        if let source = image.source { references.append(source) }
        descendInto(image)
    }

    mutating func visitLink(_ link: Link) {
        if let destination = link.destination { references.append(destination) }
        descendInto(link)
    }

    mutating func visitInlineHTML(_ html: InlineHTML) {
        references.append(contentsOf: htmlMediaSources(html.rawHTML))
    }

    mutating func visitHTMLBlock(_ html: HTMLBlock) {
        references.append(contentsOf: htmlMediaSources(html.rawHTML))
    }

    private func htmlMediaSources(_ html: String) -> [String] {
        html.matches(of: /(?i)<(?:img|video|audio|source)\b[^>]*?\ssrc\s*=\s*["']([^"'<>]+)["']/).map { String($0.1) }
    }
}

extension MobileRemoteGateway {
    // Resolve only links in the stored reply. The phone never supplies a path
    // or workspace. Recheck the grant and file eligibility on every chunk.
    static func messageMedia(_ text: String, request: VPItemBodyRequest, workspace: String?, sentAt: Date) -> VPItemBodyResponse? {
        let limit = 128 << 20
        guard request.mobileMediaDigest.count == 32, request.mobileMediaOffset < limit,
              text.utf8.count <= 400_000 else { return nil }

        var walker = MediaReferenceWalker()
        walker.visit(Document(parsing: text))
        for reference in walker.references {
            guard let path = mediaPath(reference),
                  Data(SHA256.hash(data: Data(path.utf8))) == request.mobileMediaDigest else { continue }
            return mediaChunk(path, workspace: workspace, sentAt: sentAt, limit: limit, offset: Int(request.mobileMediaOffset))
        }
        return nil
    }

    // Hash the same local path the phone derives from the markdown href. Keep
    // the source text rather than Foundation's URL normalization: it encodes
    // non-ASCII input while double-encoding existing percent escapes.
    private static func mediaPath(_ source: String) -> String? {
        var raw = source
        if raw.range(of: "^file:///", options: [.caseInsensitive, .regularExpression]) != nil {
            raw = "/" + String(raw.dropFirst("file:///".count))
        } else if raw.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil {
            return nil
        }
        if let end = raw.unicodeScalars.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            raw = String(raw[..<end])
        }
        guard let path = raw.removingPercentEncoding else { return nil }
        guard !path.hasPrefix("//"), !path.contains("\\"), !path.contains(":") else { return nil }
        return path
    }

    static func verifiedImage(_ data: Data) -> CGImageSource? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp", "com.microsoft.bmp",
               "public.heic", "public.heif", "public.avif", "public.tiff"].contains(type),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(w), (1...16384).contains(h), w * h <= 48_000_000 else { return nil }
        return source
    }

    private static func mediaChunk(_ path: String, workspace: String?, sentAt: Date, limit: Int, offset: Int) -> VPItemBodyResponse? {
        guard let (handle, size) = openMedia(path, workspace: workspace, before: sentAt, limit: limit) else { return nil }
        defer { try? handle.close() }
        guard offset < size, let header = try? handle.read(upToCount: 32) else { return nil }
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "avif", "tiff", "tif":
            guard size <= 24 << 20, (try? handle.seek(toOffset: 0)) != nil,
                  let data = try? handle.read(upToCount: size), data.count == size,
                  verifiedImage(data) != nil else { return nil }
            return .with {
                $0.mediaSize = UInt64(size)
                $0.mediaChunk = Data(data.dropFirst(offset).prefix(4 << 20))
            }
        case "mp4", "mov", "m4v", "m4a":
            guard ["ftyp", "moov", "mdat", "wide"].contains(String(decoding: header.dropFirst(4).prefix(4), as: UTF8.self)) else { return nil }
        case "mp3", "aac":
            guard header.starts(with: "ID3".utf8) || (header.count >= 2 && header[0] == 0xff && header[1] & 0xe0 == 0xe0) else { return nil }
        case "wav":
            guard header.starts(with: "RIFF".utf8), header.dropFirst(8).starts(with: "WAVE".utf8) else { return nil }
        case "flac": guard header.starts(with: "fLaC".utf8) else { return nil }
        case "ogg", "opus": guard header.starts(with: "OggS".utf8) else { return nil }
        case "webm", "mkv": guard header.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) else { return nil }
        default: return nil
        }
        let count = min(4 << 20, size - offset)
        guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
              let chunk = try? handle.read(upToCount: count), chunk.count == count else { return nil }
        return .with { $0.mediaChunk = chunk; $0.mediaSize = UInt64(size) }
    }
}
