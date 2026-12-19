import AVFoundation
import CryptoKit
import Darwin
import Foundation
import ImageIO
import VeilProtocol

extension MobileRemoteGateway {
    // Resolve only links in the stored reply. The phone never supplies a path
    // or workspace. Recheck the grant and file eligibility on every chunk.
    static func messageMedia(_ text: String, request: VPItemBodyRequest, workspace: String?, sentAt: Date) -> VPItemBodyResponse? {
        guard let path = mediaPath(text, request: request), !request.mobileMediaPreview else { return nil }
        return mediaChunk(path, workspace: workspace, sentAt: sentAt, offset: Int(request.mobileMediaOffset))
    }

    private static func mediaPath(_ text: String, request: VPItemBodyRequest) -> String? {
        let limit = 128 << 20
        guard request.mobileMediaDigest.count == 32, request.mobileMediaOffset < limit,
              text.utf8.count <= 400_000, let document = try? AttributedString(markdown: text) else { return nil }

        func matches(_ url: URL) -> String? {
            guard url.scheme == nil || url.isFileURL, url.host?.isEmpty != false,
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            let path = parts.path
            guard !path.hasPrefix("//"), !path.contains("\\"), !path.contains(":"),
                  Data(SHA256.hash(data: Data(path.utf8))) == request.mobileMediaDigest else { return nil }
            return path
        }

        for run in document.runs {
            var urls = [run.imageURL, run.link].compactMap { $0 }
            if run.inlinePresentationIntent?.contains(.inlineHTML) == true {
                let html = String(document.characters[run.range])
                for match in html.matches(of: /(?i)<(?:img|video|audio|source)\b[^>]*?\ssrc\s*=\s*["']([^"'<>]+)["']/) {
                    if let url = URL(string: String(match.1)) { urls.append(url) }
                }
            }
            for url in urls {
                guard let path = matches(url) else { continue }
                return path
            }
        }
        return nil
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

    static func messagePreview(_ text: String, request: VPItemBodyRequest, workspace: String?, sentAt: Date) async -> VPItemBodyResponse? {
        guard request.mobileMediaPreview, request.mobileMediaOffset == 0,
              let path = mediaPath(text, request: request) else { return nil }
        return await mediaPreview(path, workspace: workspace, sentAt: sentAt)
    }

    private static func mediaChunk(_ path: String, workspace: String?, sentAt: Date, offset: Int) -> VPItemBodyResponse? {
        let limit = 128 << 20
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
        default: guard playable(header, ext: ext) else { return nil }
        }
        let count = min(4 << 20, size - offset)
        guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
              let chunk = try? handle.read(upToCount: count), chunk.count == count else { return nil }
        return .with { $0.mediaChunk = chunk; $0.mediaSize = UInt64(size) }
    }

    private static func playable(_ header: Data, ext: String) -> Bool {
        switch ext {
        case "mp4", "mov", "m4v", "m4a":
            guard ["ftyp", "moov", "mdat", "wide"].contains(String(decoding: header.dropFirst(4).prefix(4), as: UTF8.self)) else { return false }
        case "mp3", "aac":
            guard header.starts(with: "ID3".utf8) || (header.count >= 2 && header[0] == 0xff && header[1] & 0xe0 == 0xe0) else { return false }
        case "wav":
            guard header.starts(with: "RIFF".utf8), header.dropFirst(8).starts(with: "WAVE".utf8) else { return false }
        case "flac": guard header.starts(with: "fLaC".utf8) else { return false }
        case "ogg", "opus": guard header.starts(with: "OggS".utf8) else { return false }
        case "webm", "mkv": guard header.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) else { return false }
        case "caf": guard header.starts(with: "caff".utf8) else { return false }
        case "aif", "aiff":
            guard header.starts(with: "FORM".utf8), ["AIFF", "AIFC"].contains(String(decoding: header.dropFirst(8).prefix(4), as: UTF8.self))
            else { return false }
        default: return false
        }
        return true
    }

    // AVFoundation reopens URLs. Give it an isolated copy of the validated
    // descriptor, never a mutable project path or any external references.
    private static func mediaPreview(_ path: String, workspace: String?, sentAt: Date) async -> VPItemBodyResponse? {
        guard let (handle, size) = openMedia(path, workspace: workspace, before: sentAt, limit: 128 << 20) else { return nil }
        defer { try? handle.close() }
        let ext = (path as NSString).pathExtension.lowercased()
        guard let header = try? handle.read(upToCount: 32), playable(header, ext: ext) else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        do {
            // Clone directly from the open descriptor on APFS. On other
            // volumes copy only the bytes counted by openMedia.
            let cloned = fclonefileat(handle.fileDescriptor, AT_FDCWD, file.path, 0) == 0
            if !cloned { try Data().write(to: file, options: .withoutOverwriting) }
            defer { try? FileManager.default.removeItem(at: file) }
            if !cloned {
                try handle.seek(toOffset: 0)
                let output = try FileHandle(forWritingTo: file)
                defer { try? output.close() }
                var remaining = size
                while remaining > 0 {
                    try Task.checkCancellation()
                    guard let part = try handle.read(upToCount: min(remaining, 1 << 20)), !part.isEmpty else { return nil }
                    try output.write(contentsOf: part)
                    remaining -= part.count
                }
            }
            guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else { return nil }
            let asset = AVURLAsset(url: file, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0, duration < 1e9 else { return nil }
            var reply = VPItemBodyResponse()
            reply.mediaSize = UInt64(size)
            reply.mobileMediaDurationMs = UInt64((duration * 1000).rounded())
            if ["mp4", "mov", "m4v", "webm", "mkv"].contains(ext) {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = CGSize(width: 720, height: 720)
                generator.appliesPreferredTrackTransform = true
                let time = CMTime(seconds: min(1, duration * 0.1), preferredTimescale: 600)
                if let frame = try? await generator.image(at: time), let data = jpeg(frame.image) {
                    reply.imageJpeg = data
                }
            }
            return reply
        } catch { return nil }
    }
}
