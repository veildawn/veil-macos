import AppKit
import Testing
@testable import VeilUI

@MainActor @Suite struct GitHubLinkTests {
    @Test func releaseLink() throws {
        _ = NSApplication.shared
        let raw = "下载链接： https\\://github.com/example/app/releases/download/v0.2.4/Appv0.2.4-\\\narm64-v8a.apk"
        let target = "https://github.com/example/app/releases/download/v0.2.4/Appv0.2.4-arm64-v8a.apk"
        let value = InlineText.attributed(raw, size: 14, enableFileLinks: true)
        let url = try #require(value.runs.compactMap(\.link).first)
        #expect(url.absoluteString == target)
        #expect(GitHubLink.release(url)?.detail == "example/app · v0.2.4")
        let rich = SelectableMarkdown(value: value, size: 14, weight: .regular, muted: false).attributedText()
        #expect(rich.string.hasSuffix("Appv0.2.4-arm64-v8a.apk"))
        #expect(!rich.string.contains("https"))
        let view = MarkdownTextView()
        view.textStorage?.setAttributedString(rich)
        view.selectAll(nil)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(view.writeSelection(to: pasteboard, types: [.string]))
        #expect(pasteboard.string(forType: .string) == "下载链接： " + target)
        var opened: URL?
        view.openLink = { opened = $0 }
        let destination = try #require(rich.attribute(.link, at: rich.length - 1, effectiveRange: nil))
        view.clicked(onLink: destination, at: rich.length - 1)
        #expect(opened == url)
    }

    @Test func commitAndBoundaries() throws {
        let hash = "123456789abcdef0123456789abcdef012345678"
        let url = try #require(URL(string: "https://github.com/example/project/commit/" + hash))
        #expect(GitHubLink.label(for: url, original: hash) == "1234567")
        #expect(GitHubLink.label(for: url, original: "Fix") == "Fix")
        #expect(!GitHubLink.accepts(URL(string: "https://github.com.example.org/example/app")))
        #expect(!GitHubLink.accepts(URL(string: "https://github.com@example.org/")))
        let example = "\u{60}https\\://github.com/example/project\\\nname\u{60}"
        #expect(GitHubLink.normalize(example) == example)
        #expect(GitHubLink.normalize("https://github.com/example/app\nnext") == "https://github.com/example/app\nnext")
    }
}
