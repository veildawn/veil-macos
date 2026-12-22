import AVFoundation
import AppKit
import QuickLookThumbnailing

enum MediaInspection: Sendable {
    case image(MediaThumbnail)
    case video(CGImage?, duration: Double, dimensions: String)
    case audio([Float], duration: Double, sampleRate: Double?)
    case page(CGImage, number: Int, count: Int)
    case cover(CGImage)
    case unavailable

    static func read(_ url: URL, kind: MarkdownMedia.Kind, page: Int, layout: MediaThumbnail.Layout = .card) async -> Self {
        guard !Task.isCancelled else { return .unavailable }
        switch kind {
        case .image:
            return await MediaThumbnail.Decoder.shared.load(url, layout: layout).map(Self.image) ?? .unavailable
        case .document:
            if url.pathExtension.lowercased() == "pdf" {
                return pdf(url, page: page)
            }
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 520, height: 300),
                                                       scale: 2, representationTypes: .thumbnail)
            guard let result = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            else { return .unavailable }
            return .cover(result.cgImage)
        case .video, .audio:
            let asset = AVURLAsset(url: url)
            guard let duration = try? await asset.load(.duration).seconds,
                  duration.isFinite, duration > 0, duration < 1e9,
                  (try? await asset.load(.isPlayable)) == true, !Task.isCancelled else { return .unavailable }
            if kind == .audio {
                let file = try? AVAudioFile(forReading: url)
                return .audio(file.map(waveform) ?? [], duration: duration, sampleRate: file?.processingFormat.sampleRate)
            }
            guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return .unavailable }
            var dimensions = ""
            if let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let display = size.applying(transform)
                dimensions = String(format: "%.0f × %.0f", abs(display.width), abs(display.height))
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.maximumSize = CGSize(width: 1040, height: 720)
            generator.appliesPreferredTrackTransform = true
            let time = CMTime(seconds: min(2, duration * 0.15), preferredTimescale: 600)
            let poster = try? await generator.image(at: time).image
            return .video(poster, duration: duration, dimensions: dimensions)
        }
    }

    /// Sample a bounded window per column, even for hour-long recordings.
    static func waveform(_ file: AVAudioFile) -> [Float] {
        let length = file.length
        let format = file.processingFormat
        guard length > 0, length < Int64.max / 128, format.channelCount <= 16,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { return [] }
        let count = min(128, Int(length))
        var peaks = [Float]()
        for i in 0..<count {
            guard !Task.isCancelled else { return [] }
            let first = length * Int64(i) / Int64(count)
            let last = length * Int64(i + 1) / Int64(count)
            if file.framePosition != first { file.framePosition = first }
            do { try file.read(into: buffer, frameCount: AVAudioFrameCount(min(4096, last - first))) }
            catch { return [] }
            guard let samples = buffer.floatChannelData else { return [] }
            var peak: Float = 0
            for channel in 0..<Int(format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    let value = abs(samples[channel][frame])
                    if value.isFinite { peak = max(peak, value) }
                }
            }
            peaks.append(peak)
        }
        let scale = max(0.001, peaks.max() ?? 0)
        return peaks.map { sqrt($0 / scale) }
    }

    // Only rasterize the requested page. Never execute PDF actions or follow links.
    static func pdf(_ url: URL, page: Int) -> Self {
        guard let document = CGPDFDocument(url as CFURL), document.isUnlocked,
              page > 0, page <= document.numberOfPages, let sheet = document.page(at: page) else { return .unavailable }
        let box = sheet.getBoxRect(.cropBox)
        let rotated = sheet.rotationAngle % 180 != 0
        let width = rotated ? box.height : box.width
        let height = rotated ? box.width : box.height
        guard width > 0, height > 0, width.isFinite, height.isFinite else { return .unavailable }
        let scale = min(1040 / width, 800 / height)
        guard scale.isFinite else { return .unavailable }
        let rect = CGRect(x: 0, y: 0, width: (width * scale).rounded(), height: (height * scale).rounded())
        guard let canvas = CGContext(data: nil, width: Int(rect.width), height: Int(rect.height), bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return .unavailable }
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(rect)
        canvas.concatenate(sheet.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        canvas.drawPDFPage(sheet)
        guard let image = canvas.makeImage() else { return .unavailable }
        return .page(image, number: page, count: document.numberOfPages)
    }
}
