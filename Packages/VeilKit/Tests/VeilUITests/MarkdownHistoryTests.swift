import SwiftUI
import VeilProtocol
import Testing
@testable import VeilUI

@Suite struct MarkdownHistoryTests {
    @Test func embedsPreserveSurroundingTextAndExcludeCodeAndUntrustedPaths() throws {
        let url = URL.homeDirectory.appendingPathComponent(".gemini/antigravity/brain/\(UUID().uuidString)/demo.html")
        let embed = "[demo](\(url.absoluteString))"
        let plugin = "[demo](veil-plugin:demo)"
        #expect(HistoryEmbed.parts("Intro\n\(embed)\n\(plugin)\nEnd") == [.text("Intro"), .html(url), .plugin("demo"), .text("End")])
        #expect(HistoryEmbed.parts("[demo](\(url.absoluteString))") == [.html(url)])
        for text in ["`\(embed)`", "`\(plugin)`", "[demo](file:///tmp/demo.html)"] {
            #expect(HistoryEmbed.parts(text) == [.text(text)])
        }
    }

    @Test func rejectsSymlinkedHTML() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let dir = home.appendingPathComponent(".gemini/antigravity-cli/brain/\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let html = dir.appendingPathComponent("test.html")
        try Data("demo".utf8).write(to: html)
        #expect(HistoryEmbed.read(html, home: home) == "demo")
        let alias = dir.appendingPathComponent("alias.html")
        try fm.createSymbolicLink(at: alias, withDestinationURL: html)
        #expect(HistoryEmbed.read(alias, home: home) == nil)
    }

    @Test func standaloneSVGKeepsMarkupAndCodeExamples() {
        let image = "<svg width=\"280\">\n<text>A: 2</text>\n</svg>"
        #expect(MarkdownParser.blocks("Start\n" + image + "\nEnd") == [
            .paragraph("Start"), .code(language: "svg", code: image), .paragraph("End")
        ])
        #expect(MarkdownParser.blocks("```text\n" + image + "\n```") == [.code(language: "text", code: image)])
        #expect(MarkdownParser.blocks("<svg>") == [.paragraph("<svg>")])
    }

    @Test func alertsAndTableBreaks() throws {
        for tag in ["NOTE", "WARNING", "CAUTION", "STEPS", "PLAN", "QUESTION", "ARTIFACT", "ERROR"] {
            guard case let .quote(quoted) = MarkdownParser.blocks("> [!\(tag)]\n> Test\n> - [x] done").first else {
                Issue.record("Missing quote")
                return
            }
            let callout = try #require(MarkdownCallout(quoted))
            #expect(callout.kind.rawValue == tag)
            #expect(callout.blocks.first == .paragraph("Test"))
        }
        #expect(MarkdownCallout([.paragraph("ordinary")]) == nil)
        #expect(MarkdownParser.cells("|a<br>b<BR />c|`<br>`|") == ["a\nb\nc", "`<br>`"])
    }

    @MainActor @Test func emphasisAndRangeLinks() throws {
        let parsed = InlineText.attributed("支持**「预览」**操作与`**字面值**`", size: 14)
        #expect(String(parsed.characters) == "支持「预览」操作与**字面值**")
        #expect(parsed.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        let link = InlineText.attributed("[demo](file:///work/Demo.swift#L10-L20)", size: 14, enableFileLinks: true)
        let url = try #require(link.runs.first?.link)
        #expect(MarkdownFileLinks.parseURL(url)?.lines == 10...20)
        #expect(MarkdownFileLinks.parseCandidate("Demo.swift#L12-17")?.lines == 12...17)
        #expect(MarkdownFileLinks.parseCandidate("Demo.swift#L12-L2")?.lines == 12...12)
    }
}

extension MarkdownHistoryTests {
    @Test func sentImagesRequireLocalBlobsAndSafeNames() {
        let root = URL(fileURLWithPath: "/tmp/blobs")
        let context = MarkdownMediaContext(workspaceRoot: nil, blobRoot: root)
        var attachment = VPAttachment.with {
            $0.blobID = String(repeating: "a", count: 64)
            $0.fileName = "粘贴的图片.png"
            $0.mediaType = "image/png"
        }
        let expected = root.appendingPathComponent(attachment.blobID).appendingPathComponent(attachment.fileName)
        #expect(context.attachmentImage(attachment) == expected)
        #expect(MarkdownMediaContext(workspaceRoot: "/workspace").attachmentImage(attachment) == nil)
        attachment.mediaType = "application/octet-stream"
        #expect(context.attachmentImage(attachment) == expected)
        attachment.fileName = "notes.pdf"
        #expect(context.attachmentImage(attachment) == nil)
        attachment.mediaType = "image/png"
        for name in ["", ".", "..", "../photo.png", "/photo.png", "dir/\u{301}photo.png", "dir\\photo.png", "photo\0.png"] {
            attachment.fileName = name
            #expect(context.attachmentImage(attachment) == nil)
        }
        attachment.fileName = "photo.png"
        for id in ["", "../images", String(repeating: "z", count: 64)] {
            attachment.blobID = id
            #expect(context.attachmentImage(attachment) == nil)
        }
    }

    @MainActor @Test(arguments: [320, 1920])
    func pastedImageRendersInSentMessage(height: Int) async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = VPItem.with {
            $0.kind = .userMessage
            $0.turnID = "turn-1"
            $0.attachments = [.with {
                $0.blobID = String(repeating: "a", count: 64)
                $0.fileName = "粘贴的图片.png"
                $0.mediaType = "image/png"
            }]
        }
        let directory = root.appendingPathComponent(item.attachments[0].blobID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: height,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let file = directory.appendingPathComponent(item.attachments[0].fileName)
        try #require(image.representation(using: .png, properties: [:])).write(to: file)
        let view = UserMessageBubble(item)
            .environment(\.veilMarkdownMedia, MarkdownMediaContext(workspaceRoot: nil, blobRoot: root))
            .frame(width: 480).fixedSize(horizontal: false, vertical: true)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = host
        window.orderBack(nil)
        for _ in 0..<60 where MediaThumbnail.cachedAspectRatio(file) == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(MediaThumbnail.cachedAspectRatio(file) != nil)
        #expect((150...260).contains(host.fittingSize.height))
    }

    @Test func importedPreviewsStayInTrustedDirectories() {
        let file = URL.homeDirectory.appendingPathComponent(".codex/visualizations/2026/01/01/\(UUID().uuidString)/example.html")
        #expect(HistoryEmbed.parts("[example](\(file.absoluteString))") == [.html(file)])
        #expect(!HistoryEmbed.allowed(.homeDirectory.appendingPathComponent(".codex/private.html")))
        let context = MarkdownMediaContext(workspaceRoot: nil, blobRoot: URL(fileURLWithPath: "/tmp/blobs"))
        var attachment = VPAttachment.with {
            $0.fileName = "image-1.png"
            $0.mediaType = "image/png"
            $0.blobID = String(repeating: "a", count: 64)
        }
        #expect(context.importedImage(attachment)?.lastPathComponent == "image-1.png")
        attachment.fileName = "../image-1.png"
        #expect(context.importedImage(attachment) == nil)
    }
}

extension MarkdownHistoryTests {
    @Test func standaloneCalloutsKeepSurroundingMessagesSeparate() throws {
        let card = "> [!PLAN]\n> Review the changes"
        #expect(MarkdownCallout.standalone(MarkdownParser.blocks(card))?.kind == .plan)
        for text in [card + "\n\nMore text", "Start\n\n" + card, "> Normal quote", ""] {
            #expect(MarkdownCallout.standalone(MarkdownParser.blocks(text)) == nil)
        }
    }

    @Test func checklistProgressUsesTopLevelTasksAndSkipsOrdinaryLists() throws {
        let steps = "> [!STEPS]\n> - [x] Read\n> - ◉ Check\n> - ↷ Skip\n> - [ ] Deploy"
        let parsed = try #require(MarkdownCallout.standalone(MarkdownParser.blocks(steps)))
        let progress = try #require(parsed.progress)
        #expect(progress.done == 1)
        #expect(progress.total == 4)
        guard case let .list(items) = parsed.blocks.first else {
            Issue.record("Expected a checklist")
            return
        }
        #expect(items.compactMap { MarkdownStep($0) } == [.done, .active, .skipped, .pending])
        #expect(items.map { MarkdownStep($0)?.title($0.text) } == ["Read", "Check", "Skip", "Deploy"])
        for text in ["> [!STEPS]\n> - A\n> - B", "> [!PLAN]\n> - [x] Read", "> [!STEPS]\n> Pending"] {
            let card = try #require(MarkdownCallout.standalone(MarkdownParser.blocks(text)))
            #expect(card.progress == nil)
        }
    }
}
