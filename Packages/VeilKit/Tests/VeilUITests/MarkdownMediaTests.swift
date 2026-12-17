import SwiftUI
import Testing
@testable import VeilUI

@Suite struct MarkdownMediaTests {
    private let context = MarkdownMediaContext(workspaceRoot: "/workspace")

    @Test func screenshotsAndMediaKeepTheirOrder() {
        let source = """
        截图如下
        ![首页](/tmp/home.png)
        ![demo](<media/My Demo (1).MP4> "Preview")
        [声音](file:///tmp/%E5%A3%B0%E9%9F%B3%20test.m4a)
        [Docs](guide.pdf)
        **done**
        """
        #expect(MarkdownMedia.parts(source, context: context) == [
            .text("截图如下"),
            .local(URL(fileURLWithPath: "/tmp/home.png"), .image, "首页"),
            .local(URL(fileURLWithPath: "/workspace/media/My Demo (1).MP4"), .video, "demo"),
            .local(URL(fileURLWithPath: "/tmp/声音 test.m4a"), .audio, "声音"),
            .local(URL(fileURLWithPath: "/workspace/guide.pdf"), .document, "Docs"),
            .text("**done**")
        ])
    }

    @Test func keepsInlineSentenceIntact() {
        let source = "**See [the clip](/tmp/movie.mov) for details.**"
        #expect(MarkdownMedia.parts(source, context: context) == [
            .text(source), .local(URL(fileURLWithPath: "/tmp/movie.mov"), .video, "the clip")
        ])
    }

    @Test @MainActor func rendersPreviewAfterReopening() async throws {
        _ = NSApplication.shared
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 320,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(image.representation(using: .png, properties: [:])).write(to: file)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        for _ in 0..<2 {
            let view = MarkdownView("![Home](\(file.path))").environment(\.veilMarkdownMedia, context)
                .frame(width: 400).fixedSize(horizontal: false, vertical: true)
            let host = NSHostingView(rootView: view)
            window.contentView = host
            window.orderBack(nil)
            for _ in 0..<60 where host.fittingSize.height < 180 {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(host.fittingSize.height >= 180)
        }
    }

    @Test func pathsAndRepeatedImages() {
        let source = #"![](/tmp/a b.png) ![again](/tmp/a%20b.png) ![logo](~/logo.svg)"#
        let image = URL(fileURLWithPath: "/tmp/a b.png")
        #expect(MarkdownMedia.parts(source, context: context) == [
            .local(image, .image, ""), .local(image, .image, "again"),
            .local(URL.homeDirectory.appendingPathComponent("logo.svg"), .document, "logo")
        ])
        #expect(MarkdownMedia.parts(source, context: nil) == [.text(source)])
    }

    @Test func ignoresNonMediaEscapesAndUnsafePaths() {
        for source in [
            #"`![a](/tmp/a.png)`"#, #"\![a](/tmp/a.png)"#, #"[code](main.swift)"#,
            #"![](//example.com/a.jpg)"#, #"![](file://example.com/a.png)"#,
            #"![](javascript:foo.png)"#, #"![](data:image/png;base64,AAAA)"#,
            #"![](../a.png)"#, #"![](%2e%2e/a.png)"#, #"![](/tmp/a.png"#,
            #"[web](https://example.com/example.mp4)"#, #"![](file:///tmp/a.sh)"#
        ] {
            #expect(MarkdownMedia.parts(source, context: context) == [.text(source)])
        }
        #expect(MarkdownRemoteImages.extract(from: "`![skip](https://example.com/a)`").isEmpty)
        let relative = "![](screenshot.png)"
        #expect(MarkdownMedia.parts(relative, context: .init(workspaceRoot: nil)) == [.text(relative)])
    }

    @Test func boundedThumbnailAndUnavailableFile() throws {
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(context.allowsThumbnail(file))
        #expect(!context.allowsThumbnail(URL(fileURLWithPath: "/workspace-other/file.png")))
        #expect(MediaThumbnail.read(file) == nil)
        try Data("invalid".utf8).write(to: file)
        #expect(MediaThumbnail.read(file) == nil)
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try png.write(to: file)
        #expect(MediaThumbnail.read(file)?.dimensions == "1 × 1")
    }

    @Test func symlinkToExternalFileNeedsClick() throws {
        let link = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        defer { try? FileManager.default.removeItem(at: link) }
        #expect(!context.allowsThumbnail(link))
    }
}
