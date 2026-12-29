import AppKit
import SwiftUI
import Testing
@testable import VeilUI

@Suite struct MarkdownDocumentTests {
    private let readme = """
    <div align="center">
      <img src="./Apps/VeilMac/Resources/Team.xcassets/HomeThread.imageset/HomeThread@2x.png" width="180" alt="">
      <h1>Veil</h1>
      <p><strong>A native Mac workspace for coding agents.</strong><br>
      Run agents in parallel, step in when they need you, and review their work side by side.</p>
      <p><a href="https://github.com/veildawn/veil-macos/releases/latest"><strong>Download for macOS</strong></a> &nbsp; · &nbsp; <a href="#build-from-source">Build from source</a> &nbsp; · &nbsp; <a href="./README.zh-CN.md">简体中文</a></p>
      <sub>macOS 14+ &nbsp; / &nbsp; Apple Silicon &amp; Intel &nbsp; / &nbsp; <a href="./LICENSE">Apache 2.0</a></sub>
    </div>

    ## One repository, two threads

    | While they work | In Veil |
    | --- | --- |
    | Review changes | Check the diff. |

    <details>
    <summary><strong>Supported agents and CLI commands</strong></summary>

    This uses a Markdown **paragraph**.

    </details>

    ## Build from source

    \u{60}\u{60}\u{60}html
    <p>Keep this as source</p>
    \u{60}\u{60}\u{60}

    ## 从源码构建
    """

    @Test func parsesReadmeBannerDisclosureAndHeadings() throws {
        let document = MarkdownDocument(readme)
        #expect(document.headings.map(\.anchor) == ["veil", "one-repository-two-threads", "build-from-source", "从源码构建"])
        #expect(document.anchorIndex("build-from-source") == document.headings[2].index)
        #expect(document.blocks[0] == .image(.init(source: "./Apps/VeilMac/Resources/Team.xcassets/HomeThread.imageset/HomeThread@2x.png",
                                                      alt: "", width: 180), centered: true))
        #expect(document.blocks[1] == .text([.init(text: "Veil")], level: 1, centered: true))
        guard case let .text(tagline, _, centered) = document.blocks[2],
              case let .text(links, _, _) = document.blocks[3],
              case let .text(platform, _, _) = document.blocks[4] else { Issue.record("README missing banner"); return }
        #expect(centered)
        #expect(tagline[0].style == .bold)
        #expect(tagline[1].text == "\n")
        #expect(links.compactMap(\.href) == ["https://github.com/veildawn/veil-macos/releases/latest", "#build-from-source", "./README.zh-CN.md"])
        #expect(platform[0].text.contains("Apple Silicon & Intel"))
        #expect(platform[0].style.contains(.sub))
        #expect(document.blocks.contains(.markdown(.code(language: "html", code: "<p>Keep this as source</p>"))))
        #expect(document.blocks.contains(.markdown(.table(header: ["While they work", "In Veil"], rows: [["Review changes", "Check the diff."]]))))
        #expect(document.blocks.contains { block in
            if case let .disclosure(label, body, expanded) = block {
                return label.first?.text == "Supported agents and CLI commands" &&
                    body == [.markdown(.paragraph("This uses a Markdown **paragraph**."))] && !expanded
            }
            return false
        })
        if case let .paragraph(raw)? = MarkdownParser.blocks(readme).first {
            #expect(raw.hasPrefix("<div align="))
            #expect(raw.contains("<strong>"))
        } else { Issue.record("Shared Markdown parser unexpectedly changed") }
    }

    @Test func codeAndUnsupportedMarkupStayInert() {
        let inline = "\u{60}<img src='code.png'>\u{60}"
        let markdown = MarkdownDocument(inline)
        #expect(markdown.blocks == [.markdown(.paragraph(inline))])
        let document = MarkdownDocument("""
        <!-- <img src="comment.png"> -->
        <iframe title="Example">
        <img src="ignored.png">

        ![also ignored](second.png)

        </iframe>
        <p><em>kept</em></p>

        <img src="safe.png" alt="A &amp; B" width="99999" title="value with >">
        """)
        #expect(document.blocks == [
            .text([.init(text: "kept", style: .italic)]),
            .image(.init(source: "safe.png", alt: "A & B", width: 1024))
        ])
        #expect(MarkdownDocument("<div align=\"center\">\n\n<p>Center across blank lines</p>\n\n</div>").blocks ==
                [.text([.init(text: "Center across blank lines")], centered: true)])
        let anchors = MarkdownDocument("## Test\n## Test\n## Test-1\n## Test\n## 你好").headings.map(\.anchor)
        #expect(anchors == ["test", "test-1", "test-1-1", "test-2", "你好"])
    }

    @Test func routesHeadingsSiblingFilesAndWebWithoutReadingTheFilesystem() throws {
        func link(_ raw: String) throws -> MarkdownDocument.Destination? {
            MarkdownDocument.destination(try #require(URL(string: raw)), from: "docs/README.md")
        }
        #expect(try link("#%E4%BB%8E%E6%BA%90%E7%A0%81%E6%9E%84%E5%BB%BA") == .anchor("从源码构建"))
        #expect(try link("README.md#build-from-source") == .anchor("build-from-source"))
        #expect(try link("./README.zh-CN.md") == .file(.init(path: "docs/README.zh-CN.md")))
        #expect(try link("../LICENSE") == .file(.init(path: "LICENSE")))
        #expect(try link("../Makefile#L4-L6") == .file(.init(path: "Makefile", line: 4, endLine: 6)))
        #expect(try link("https://example.org/notes.md") == .web(URL(string: "https://example.org/notes.md")!))
        #expect(try link("data:text/plain,example") == nil)
        #expect(try link("file://example.org/file.md") == nil)
        #expect(try link("//example.org/file.md") == nil)
        #expect(try link("../../elsewhere.md") == .file(.init(path: "../elsewhere.md")))
        #expect(MarkdownDocument.destination(URL(string: "sibling.md")!, from: "/notes/README.md") ==
                .file(.init(path: "/notes/sibling.md")))
        #expect(MarkdownDocument.imagePath("image.png", from: "/notes/README.md") == "/notes/image.png")
    }

    @Test func imageReferencesStayWithinWorkspace() {
        #expect(MarkdownDocument.imagePath("../assets/Picture%20One.png", from: "docs/README.md") == "assets/Picture One.png")
        for source in ["https://example.org/pic.png", "//example.org/pic.png", "file:///tmp/pic.png", "/tmp/pic.png",
                       "~/.config/pic.png", "../../pic.png", "%2e%2e/%2e%2e/pic.png", "../.git/pic.png", "foo%00.png"] {
            #expect(MarkdownDocument.imagePath(source, from: "docs/README.md") == nil)
        }
        let parts = MarkdownMedia.documentParts("![logo](logo.png) then ![external](https://example.org/seal.png)")
        #expect(parts.count == 3)
        #expect(MarkdownMedia.documentParts("\u{60}![logo](logo.png)\u{60}").count == 1)
    }

    @MainActor @Test func nativePreviewOnlyRequestsAuthorizedImageCandidates() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 590, height: 660),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        var requests: [String] = []
        let raw = """
        <div align="center"><img src="./local.png" alt="" width="180"><h1>Veil</h1></div>

        ![Remote](https://example.org/seal.png)

        ![Outside](../elsewhere.png)

        ![Local Markdown](./other.png)
        """
        let view = MarkdownDocumentView(document: MarkdownDocument(raw), path: "README.md", outlineLabel: "Outline",
                                        openFile: { _ in Issue.record("File opened without a click") },
                                        openWeb: { _ in Issue.record("Web URL opened without a click") },
                                        loadImage: { path in requests.append(path); return NSImage(size: NSSize(width: 10, height: 10)) })
        let host = NSHostingView(rootView: view.frame(width: 590, height: 660))
        window.contentView = host
        for _ in 0..<25 {
            host.layoutSubtreeIfNeeded()
            if requests.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(Set(requests) == ["local.png", "other.png"])
    }
}
