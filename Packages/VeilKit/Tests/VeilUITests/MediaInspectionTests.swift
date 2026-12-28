import AVFoundation
import CoreGraphics
import SwiftUI
import Testing
@testable import VeilUI

@Suite struct MediaInspectionTests {
    @Test func thumbnailReuseRevalidatesReplacementAndDeletion() throws {
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try png.write(to: file)
        let first = try #require(MediaThumbnail.read(file))
        #expect(MediaThumbnail.read(file)?.image === first.image)
        let date = try #require(file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try Data(repeating: 0, count: png.count).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        #expect(MediaThumbnail.read(file) == nil)
        try png.write(to: file)
        #expect(MediaThumbnail.read(file) != nil)
        try FileManager.default.removeItem(at: file)
        #expect(MediaThumbnail.read(file) == nil)
    }

    @Test @MainActor func thumbnailPixelsMatchDisplaySizeAndCacheSeparately() async throws {
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 3600,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(image.representation(using: .png, properties: [:])).write(to: file)
        let decoder = MediaThumbnail.Decoder.shared
        let tool = try #require(await decoder.load(file, layout: .tool))
        let attachment = try #require(await decoder.load(file, layout: .attachment))
        let card = try #require(await decoder.load(file, layout: .card))
        #expect(tool.image.height == 240)
        #expect(attachment.image.height == 520)
        #expect(card.image.height == 3120)
        #expect(await decoder.load(file, layout: .tool)?.image === tool.image)
        let otherRoot = file.deletingLastPathComponent().appendingPathComponent("other")
        #expect(await decoder.load(file, layout: .attachment, blobRoot: otherRoot) == nil)
        #expect(await decoder.aspectRatio(file, context: nil, blobRoot: otherRoot) == nil)
    }

    @Test @MainActor func remountedCardReservesImageHeightBeforeLoading() throws {
        VeilScrollbars.install()
        _ = NSApplication.shared
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1453, pixelsHigh: 753,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(image.representation(using: .png, properties: [:])).write(to: file)
        // The decoder rounds thumbnail pixels. Layout must use the original
        // aspect ratio before and after loading, including on a second pass.
        _ = try #require(MediaThumbnail.read(file))
        let ratio = CGFloat(1453) / 753
        #expect(MediaThumbnail.cachedAspectRatio(file) == ratio)
        let host = NSHostingView(rootView: LocalMediaCard(generatedImage: file)
            .frame(width: 400).fixedSize(horizontal: false, vertical: true))
        #expect(abs(host.fittingSize.height - 400 / ratio) < 2)
    }

    @Test @MainActor func longImagesShowTheWholePictureAtAspectRatioByDefault() async throws {
        VeilScrollbars.install()
        _ = NSApplication.shared
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 2000,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(image.representation(using: .png, properties: [:])).write(to: file)
        let ratio = CGFloat(900) / 2000
        var cardSize = CGSize.zero
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: LocalMediaCard(generatedImage: file)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { cardSize = $0 })
        window.contentView = host
        window.orderBack(nil)
        let deadline = ContinuousClock.now + .seconds(4)
        while !(cardSize.height > 0 && abs(cardSize.width - 360 * ratio) < 3 && abs(cardSize.height - 360) < 3),
               ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        // Loaded long screenshots fit the card box instead of cropping to a
        // full-width scroll window.
        #expect(abs(cardSize.width - 360 * ratio) < 3)
        #expect(abs(cardSize.height - 360) < 3)
    }

    @Test func displaysTimeWithoutWrappingHours() {
        #expect(mediaTime(0) == "0:00")
        #expect(mediaTime(59.9) == "0:59")
        #expect(mediaTime(3661) == "1:01:01")
        #expect(mediaTime(.nan) == "–:––")
    }

    @Test @MainActor func playbackSwitchesOwnersAndIgnoresStaleSpeedChanges() {
        let first = AVPlayer()
        let second = AVPlayer()
        defer { MediaPlayback.pauseCurrent() }

        MediaPlayback.play(first, at: 1.5)
        #expect(first.rate == 1.5)
        MediaPlayback.play(second, at: 1)
        #expect(first.rate == 0)
        #expect(second.rate == 1)

        MediaPlayback.updateSpeed(2, for: first)
        #expect(first.rate == 0)
        MediaPlayback.updateSpeed(1.25, for: second)
        #expect(second.rate == 1.25)
        second.pause()
        MediaPlayback.updateSpeed(2, for: second)
        #expect(second.rate == 0)

        MediaPlayback.play(first, at: 1)
        MediaPlayback.pauseCurrent()
        #expect(first.rate == 0)
        #expect(second.rate == 0)
    }

    @Test @MainActor func movieControlsDoNotReserveSpaceBelowThePicture() {
        _ = NSApplication.shared
        let url = URL(fileURLWithPath: "/example.mp4")
        for width in [CGFloat(280), 520] {
            let movie = MediaMovie(url: url, poster: nil, duration: 48, player: .constant(nil), save: {}, preview: {})
            let host = NSHostingView(rootView: movie.frame(width: width))
            #expect(abs(host.fittingSize.height - width * 9 / 16) < 1)
        }
    }

    @Test func officeAndMediaLinksAreClassified() {
        for ext in ["docx", "pptx", "key", "numbers", "XLSX", "pdf", "svg"] {
            #expect(MarkdownMedia.Kind(URL(fileURLWithPath: "/workspace/file." + ext)) == .document)
        }
        #expect(MarkdownMedia.Kind(URL(fileURLWithPath: "/workspace/file.mp4")) == .video)
        #expect(MarkdownMedia.Kind(URL(fileURLWithPath: "/workspace/file.aiff")) == .audio)
        #expect(MarkdownMedia.Kind(URL(fileURLWithPath: "/workspace/file.app")) == nil)
    }

    @Test func onlyRendersRequestedPDFPage() throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var rect = CGRect(x: 0, y: 0, width: 300, height: 600)
        let pdf = try #require(CGContext(url as CFURL, mediaBox: &rect, nil))
        for shade in [CGFloat(0), 1] {
            pdf.beginPDFPage(nil)
            pdf.setFillColor(gray: shade, alpha: 1)
            pdf.fill(rect)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        guard case let .page(image, number, count) = MediaInspection.pdf(url, page: 2) else {
            Issue.record("Second page missing")
            return
        }
        #expect(number == 2)
        #expect(count == 2)
        #expect(image.width == 400)
        #expect(image.height == 800)
        if case .unavailable = MediaInspection.pdf(url, page: 3) {} else { Issue.record("Invalid page accepted") }
    }

    @Test func realWaveformKeepsSilentAndLoudRegions() async throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
            buffer.frameLength = buffer.frameCapacity
            let channel = try #require(buffer.floatChannelData?[0])
            for i in 0..<44100 { channel[i] = i < 22050 ? 0 : 0.5 }
            try file.write(from: buffer)
        }
        guard case let .audio(peaks, duration, rate) = await MediaInspection.read(url, kind: .audio, page: 1) else {
            Issue.record("Missing audio")
            return
        }
        #expect(peaks.count == 128)
        #expect(peaks.first == 0)
        #expect(peaks.last == 1)
        #expect(abs(duration - 1) < 0.01)
        #expect(rate == 44100)
    }
}
