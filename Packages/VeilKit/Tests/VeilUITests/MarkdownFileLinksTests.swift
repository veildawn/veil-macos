import Foundation
import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct MarkdownFileLinksTests {
    @Test func parsesWorkspaceAndLineReferencesAndRejectsSymbolsOrURLs() {
        #expect(MarkdownFileLinks.parseCandidate("Sources/App/Main.swift") == MarkdownFileReference(path: "Sources/App/Main.swift"))
        #expect(MarkdownFileLinks.parseCandidate("ConversationView.swift:42") == MarkdownFileReference(path: "ConversationView.swift", line: 42))
        #expect(MarkdownFileLinks.parseCandidate("README.md#L10-L20") == MarkdownFileReference(path: "README.md", line: 10, endLine: 20))
        #expect(MarkdownFileLinks.parseCandidate("Packages/VeilKit/Sources/VeilUI/Markdown.swift:120:4") == MarkdownFileReference(path: "Packages/VeilKit/Sources/VeilUI/Markdown.swift", line: 120))
        #expect(MarkdownFileLinks.parseCandidate("./Makefile") == MarkdownFileReference(path: "Makefile"))
        #expect(MarkdownFileLinks.parseCandidate("config.yaml") == MarkdownFileReference(path: "config.yaml"))
        #expect(MarkdownFileLinks.parseCandidate("screenshot.png") == MarkdownFileReference(path: "screenshot.png"))
        #expect(MarkdownFileLinks.parseCandidate("AppIcon.icns") == MarkdownFileReference(path: "AppIcon.icns"))

        #expect(MarkdownFileLinks.parseCandidate("https://example.com/a.swift") == nil)
        #expect(MarkdownFileLinks.parseCandidate("item.status") == nil)
        #expect(MarkdownFileLinks.parseCandidate("VeilTheme.accent") == nil)
        #expect(MarkdownFileLinks.parseCandidate("../Example.swift:7") == .init(path: "../Example.swift", line: 7))
        #expect(MarkdownFileLinks.parseCandidate("--flag=foo.json") == nil)
        #expect(MarkdownFileLinks.parseCandidate("foo bar.swift") == nil)
        #expect(MarkdownFileLinks.parseCandidate("/usr/bin/env -i") == nil)
        #expect(MarkdownFileLinks.parseCandidate("/bin/cat /tmp/config.json") == nil)
        #expect(MarkdownFileLinks.parseCandidate("v1.2.3") == nil)
    }

    @Test @MainActor func fileLinksRequireCompletePathsAndKeepSpacesAndLineRanges() throws {
        for path in [".../agents/auth.json", "/tmp/…/auth.json", "~/.../a.md", "src/.../file.swift"] {
            #expect(MarkdownFileLinks.parseCandidate(path) == nil)
            let value = InlineText.attributed("`\(path)` <ref_file file=\"\(path)\"/> [file](\(path))",
                                              size: 14, enableFileLinks: true)
            #expect(value.runs.allSatisfy { $0.link == nil })
        }
        let url = try #require(URL(string: "veil-file://open?path=%E2%80%A6%2Ffile.swift"))
        #expect(MarkdownFileLinks.parseURL(url) == nil)
        let path = "/Library/Application Support/Example/notes.json"
        let ref = try #require(MarkdownFileLinks.parseCandidate(path + ":95-112"))
        #expect(ref.path == path && ref.lines == 95...112)
        #expect(MarkdownFileLinks.parseCandidate("LoginInteraction.swift:95-112")?.lines == 95...112)
        #expect(MarkdownFileLinks.parseCandidate("~/My Files/notes.md")?.path == "~/My Files/notes.md")
        let encoded = try #require(MarkdownFileLinks.url(for: ref))
        #expect(MarkdownFileLinks.parseURL(encoded) == ref)
    }

    @Test func roundTripsInternalURLAndResolvesDiffBeforeDisk() throws {
        let withLine = MarkdownFileReference(path: "Apps/VeilMac/Sources/ConversationView.swift", line: 42)
        let url = try #require(MarkdownFileLinks.url(for: withLine))
        #expect(url.scheme == MarkdownFileLinks.scheme)
        #expect(MarkdownFileLinks.parseURL(url) == withLine)

        let noLine = MarkdownFileReference(path: "Makefile")
        let noLineURL = try #require(MarkdownFileLinks.url(for: noLine))
        #expect(MarkdownFileLinks.parseURL(noLineURL) == noLine)

        let diffHit = MarkdownFileLinks.resolve(
            MarkdownFileReference(path: "ConversationView.swift", line: 42),
            workspaceRoot: "/repo",
            changedPaths: ["Apps/VeilMac/Sources/ConversationView.swift"],
            fileExists: { _ in true }
        )
        #expect(diffHit == MarkdownFileLinks.Resolution(diffPath: "Apps/VeilMac/Sources/ConversationView.swift", filePath: nil))

        let diskHit = MarkdownFileLinks.resolve(
            MarkdownFileReference(path: "Sources/Other.swift"),
            workspaceRoot: "/repo",
            changedPaths: ["Apps/VeilMac/Sources/ConversationView.swift"],
            fileExists: { $0 == "/repo/Sources/Other.swift" }
        )
        #expect(diskHit == MarkdownFileLinks.Resolution(diffPath: nil, filePath: "/repo/Sources/Other.swift"))

        let missing = MarkdownFileLinks.resolve(
            MarkdownFileReference(path: "Missing.swift"),
            workspaceRoot: "/repo",
            changedPaths: [],
            fileExists: { _ in false }
        )
        #expect(missing == MarkdownFileLinks.Resolution(diffPath: nil, filePath: nil))
    }

    @Test @MainActor func inlineAttributedTextOnlyLinksPathsWhenEnabled() {
        let source = "Check `ConversationView.swift:42` and `item.status`"
        let enabled = InlineText.attributed(source, size: 14, enableFileLinks: true)
        var linkedTexts: [String] = []
        for run in enabled.runs where run.link != nil {
            linkedTexts.append(String(enabled[run.range].characters))
            #expect(run.link?.scheme == MarkdownFileLinks.scheme)
        }
        #expect(linkedTexts == ["ConversationView.swift:42"])

        let disabled = InlineText.attributed(source, size: 14, enableFileLinks: false)
        #expect(disabled.runs.allSatisfy { $0.link == nil })
    }

    @Test func tokenFormatDoesNotDoubleCountCachedOrReasoningTokens() {
        let usage = VPUsage.with {
            $0.inputTokens = 10_000
            $0.cachedInputTokens = 7_500
            $0.outputTokens = 2_400
            $0.reasoningTokens = 900
        }
        #expect(TokenFormat.totalTokens(usage) == 12_400)
        #expect(TokenFormat.cacheHitPercent(usage) == 75)
        #expect(!TokenFormat.compact(12_400).isEmpty)
    }

    @Test @MainActor func turnFoldIncludesChangeStatsOnlyWhenFilesEdited() {
        let user = VPItem.with {
            $0.id = "u1"
            $0.turnID = "t1"
            $0.kind = .userMessage
            $0.status = .completed
        }
        let cmd = VPItem.with {
            $0.id = "c1"
            $0.turnID = "t1"
            $0.kind = .command
            $0.status = .completed
        }
        let assistant = VPItem.with {
            $0.id = "a1"
            $0.turnID = "t1"
            $0.kind = .assistantMessage
            $0.status = .completed
            $0.text = "Done"
        }
        let turnWithEdits = VPTurn.with {
            $0.id = "t1"
            $0.ordinal = 1
            $0.status = .completed
            $0.changeStats = .with {
                $0.files = 3
                $0.additions = 42
                $0.deletions = 7
            }
        }
        let presentationWithEdits = TimelinePresentation([user, cmd, assistant], turns: ["t1": turnWithEdits])
        let foldWithEdits = presentationWithEdits.turnFoldsByAnchor["c1"]
        #expect(foldWithEdits?.changeStats?.files == 3)
        #expect(foldWithEdits?.changeStats?.additions == 42)
        #expect(foldWithEdits?.changeStats?.deletions == 7)

        let turnNoEdits = VPTurn.with {
            $0.id = "t1"
            $0.ordinal = 1
            $0.status = .completed
            $0.changeStats = .with { $0.files = 0 }
        }
        let presentationNoEdits = TimelinePresentation([user, cmd, assistant], turns: ["t1": turnNoEdits])
        #expect(presentationNoEdits.turnFoldsByAnchor["c1"]?.changeStats == nil)
    }
}

@MainActor extension MarkdownFileLinksTests {
    @Test func slashCommandsKeepLiteralTextAndFileLinks() throws {
        let source = #"/Impeccable 优化 <ref_file file="UI.swift"/> 的 / 菜单"#
        let skill = TimelineCommand(icon: Image(systemName: "paintpalette"), detail: "Design")
        let match = try #require(TimelineCommand.matches(source, in: ["/impeccable": skill]).first)
        #expect(match.command == skill)
        #expect(match.token == "/Impeccable")
        let value = MarkdownFileLinks.renderReferences(AttributedString(source))
        let rendered = TimelineHighlight.apply(to: value, query: "impeccable", foreground: .primary)
        let range = try #require(rendered.range(of: String(match.token)))
        #expect(rendered[range].runs.contains { $0.backgroundColor != nil && $0.foregroundColor == .primary })
        #expect(rendered.runs.compactMap { $0.link.flatMap(MarkdownFileLinks.parseURL)?.path } == ["UI.swift"])
    }

    @Test func onlyAdvertisedSkillsGetArtwork() {
        let skill = TimelineCommand(icon: Image(systemName: "sparkles"), detail: "")
        let command = TimelineCommand(icon: nil, detail: "Help")
        let entries = ["/skill:ui-review": skill, "/check_2": skill, "/help": command]
        for text in ["/skill:ui-review\n检查布局", "/check_2  test", "/check_2", "运行 /check_2"] {
            #expect(TimelineCommand.matches(text, in: entries).first?.command == skill)
        }
        #expect(TimelineCommand.matches("/help", in: entries).first?.command == command)
        for text in ["/", "/ 使用技能", "运行 /help", "/tmp", "/tmp/UI.swift", "/README.md", "// comment", "/check_2?",
                     "src/check_2", "./check_2", "https://example.com/check_2", "/check_2/path", "使用/unknown"] {
            #expect(TimelineCommand.matches(text, in: entries).isEmpty)
        }
    }

    @Test func inlineSkillsKeepLiteralRangesAndTriggerSpelling() {
        let skill = TimelineCommand(icon: Image(systemName: "sparkles"), detail: "")
        let entries = ["/papercraft": skill, "/impeccable": skill, "$design": skill]
        for (source, expected) in [
            ("使用/papercraft 创造一个动画片 白雪公主", ["/papercraft"]),
            ("知道了 /impeccable ", ["/impeccable"]),
            ("✨ 使用/PaperCraft 和 $design\n再用 /papercraft", ["/PaperCraft", "$design", "/papercraft"]),
            ("$papercraft /design ${design} abc$design", [])
        ] {
            let matches = TimelineCommand.matches(source, in: entries)
            #expect(matches.map { String($0.token) } == expected)
            #expect(matches.map { (source as NSString).substring(with: NSRange($0.range, in: source)) } == expected)
        }
    }

    @Test func inlineSkillBadgeRendersAlongsideThreadAndFileReferences() throws {
        _ = NSApplication.shared
        let skill = TimelineCommand(icon: Image(systemName: "sparkles"), detail: "Design")
        let source = #"参考 @1「会话」 <ref_file file="UI.swift"/> 使用/papercraft 继续"#
        let message = MessageFileText(source, highlightsSlashCommand: true, threadRefs: [.init(id: "t", title: "会话")])
            .environment(\.veilOpenFileLink, MarkdownFileLinkAction { _ in })
            .environment(\.timelineFindQuery, "paper")
            .font(.system(size: 14)).fixedSize()
        let plain = try #require(ImageRenderer(content: message).nsImage)
        let styled = try #require(ImageRenderer(content: message.environment(\.timelineCommands, ["/papercraft": skill])).nsImage)
        #expect(styled.size.width > plain.size.width)
    }

    @Test func fileTagsInPlainAndMarkdownMessages() {
        let source = #"看 <ref_file file="/tmp/My File.swift" /> 和 <ref_file file="docs/文件.md"/>"#
        for value in [MarkdownFileLinks.renderReferences(AttributedString(source)),
                      InlineText.attributed(source, size: 14, enableFileLinks: true)] {
            #expect(String(value.characters) == "看  /tmp/My File.swift  和  docs/文件.md ")
            #expect(value.runs.compactMap { $0.link.flatMap(MarkdownFileLinks.parseURL)?.path } == ["/tmp/My File.swift", "docs/文件.md"])
        }
    }

    @Test func quotesInFilenamesAndMismatchedDelimiters() {
        let source = #"<ref_file file="Sam's notes.md" /> <ref_file file='b.md' /> <ref_file file="unfinished' />"#
        let value = MarkdownFileLinks.renderReferences(AttributedString(source))
        #expect(value.runs.compactMap { $0.link.flatMap(MarkdownFileLinks.parseURL)?.path } == ["Sam's notes.md", "b.md"])
        #expect(String(value.characters).hasSuffix(#"<ref_file file="unfinished' />"#))
    }

    @Test func literalFileExamplesAndIncompleteTagsStayVisible() {
        let source = #"`<ref_file file="a.swift" />` <ref_file file="../b" /> <ref_file file="c""#
        let value = InlineText.attributed(source, size: 14, enableFileLinks: true)
        #expect(!value.runs.contains { $0.link != nil })
        #expect(String(value.characters).contains("<ref_file"))
    }
}

extension MarkdownFileLinksTests {
    @Test @MainActor func fileTypesAndExplicitLinks() {
        let names = """
        AuthActivity.kt build.gradle.kts ic_check.XML Main.java main.py types.pyi window.pyw sample.ipynb
        app.tsx index.mjs util.rs mod.go main.cpp script.psm1 project.bzl config.toml local.properties
        clip.mp4 song.flac archive.tar.gz notes.pdf app.vue table.xlsx slides.pptx font.woff2 model.glb
        data.parquet logo.svg package.json test.sql settings.gradle app.apk example.jar Package.resolved
        """
        for name in names.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
            #expect(MarkdownFileLinks.parseCandidate(name)?.path == name)
        }
        #expect(MarkdownFileLinks.parseCandidate("./sample.customformat")?.path == "sample.customformat")
        #expect(MarkdownFileLinks.parseCandidate("./tool")?.path == "tool")
        #expect(FileBadge.known("kt") != FileBadge.known("xml"))
        let source = "[Kotlin](src/AuthActivity.kt#L12) [data](assets/My%20File.customformat) [web](https://example.com/a.xml)"
        let value = InlineText.attributed(source, size: 14, enableFileLinks: true)
        #expect(value.runs.compactMap { $0.link.flatMap(MarkdownFileLinks.parseURL) } == [
            MarkdownFileReference(path: "src/AuthActivity.kt", line: 12),
            MarkdownFileReference(path: "assets/My File.customformat")
        ])
        #expect(value.runs.last?.link?.scheme == "https")
    }

    @Test func exactAndAmbiguousFilenames() {
        let paths = ["a/Test.kt", "b/Test.kt", "b/Test.kt"]
        #expect(MarkdownFileLinks.uniqueMatch(for: "Test.kt", in: paths) == nil)
        #expect(MarkdownFileLinks.uniqueMatch(for: "Test.kt", in: ["a/Test.kt", "OtherTest.kt", "Test.kt.old"]) == "a/Test.kt")
        let hit = MarkdownFileLinks.resolve(.init(path: "Test.kt"), workspaceRoot: "/repo",
                                            changedPaths: paths + ["Test.kt"], fileExists: { _ in false })
        #expect(hit.diffPath == "Test.kt")
        let miss = MarkdownFileLinks.resolve(.init(path: "/repo/src/Test.kt"), workspaceRoot: "/repo",
                                             changedPaths: ["Test.kt"], fileExists: { _ in true })
        #expect(miss.filePath == "/repo/src/Test.kt")
    }
}

extension MarkdownFileLinksTests {
    @Test @MainActor func clicksUseTheFileInspectorWhileWebLinksStayOnTheWeb() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        var files: [MarkdownFileReference] = []
        var links: [URL] = []
        let source = "[File](file:///repo/notes.bin#L3-L5) [Website](https://example.org/a.md)"
        let view = MarkdownView(source)
            .environment(\.veilOpenFileLink, MarkdownFileLinkAction { files.append($0) })
            .environment(\.veilOpenWebURL, MarkdownWebLinkAction { links.append($0); return true })
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func findText(_ view: NSView) -> MarkdownTextView? {
            if let text = view as? MarkdownTextView { return text }
            for child in view.subviews { if let text = findText(child) { return text } }
            return nil
        }
        let text = try #require(findText(host))
        let storage = try #require(text.textStorage)
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { link, range, _ in
            if let link { text.clicked(onLink: link, at: range.location) }
        }
        #expect(files == [.init(path: "/repo/notes.bin", line: 3, endLine: 5)])
        #expect(links.map(\.absoluteString) == ["https://example.org/a.md"])
        let disabled = InlineText.attributed(source, size: 14, enableFileLinks: false)
        #expect(disabled.runs.compactMap(\.link).map(\.scheme) == ["https"])
    }

    @Test func inspectorRoutingPreservesHostBoundaryAndLineRange() throws {
        let url = try #require(URL(string: "file:///private/tmp/repo/Guide%20Notes.md#L12-L18"))
        let ref = try #require(MarkdownFileLinks.localReference(url))
        #expect(ref.lines == 12...18)
        #expect(MarkdownFileLinks.inspectorPath(ref.path, workspaceRoot: "/tmp/repo/") == "Guide Notes.md")
        #expect(MarkdownFileLinks.inspectorPath("file.command", workspaceRoot: "/repo") == "file.command")
        #expect(MarkdownFileLinks.inspectorPath("/repo-alt/file.bin", workspaceRoot: "/repo") == "/repo-alt/file.bin")
        #expect(MarkdownFileLinks.inspectorPath("/repo/file.bin", workspaceRoot: nil) == "/repo/file.bin")
        #expect(MarkdownFileLinks.inspectorPath("~/docs/file.bin", workspaceRoot: NSHomeDirectory()) == "docs/file.bin")
        #expect(MarkdownFileLinks.localReference(URL(string: "https://example.org/file.md")!) == nil)
        #expect(MarkdownFileLinks.localReference(URL(string: "file://remote/file.md")!) == nil)
    }

    @Test func finderRequiresARealWorkspaceFileAndRechecksSymlinks() throws {
        let manager = FileManager.default
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = dir.appendingPathComponent("project", isDirectory: true)
        let git = workspace.appendingPathComponent(".git", isDirectory: true)
        try manager.createDirectory(at: git, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: dir) }
        let document = workspace.appendingPathComponent("unknown.bin")
        let secret = git.appendingPathComponent("test")
        let outside = dir.appendingPathComponent("elsewhere")
        for file in [document, secret, outside] { try Data([0, 1, 2]).write(to: file) }
        let link = workspace.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: document)
        #expect(MarkdownFileLinks.localFile(path: "link", workspace: workspace.path) == document.resolvingSymlinksInPath())
        let canonical = try #require(realpath(outside.path, nil))
        defer { free(canonical) }
        let hostPath = String(cString: canonical)
        #expect(MarkdownFileLinks.localFile(path: outside.path, workspace: workspace.path, hostPath: hostPath)?.path == hostPath)
        #expect(MarkdownFileLinks.localFile(path: "../elsewhere", workspace: workspace.path, hostPath: hostPath)?.path == hostPath)
        for target in [outside, secret] {
            try manager.removeItem(at: link)
            try manager.createSymbolicLink(at: link, withDestinationURL: target)
            #expect(MarkdownFileLinks.localFile(path: "link", workspace: workspace.path) == nil)
            let approved = MarkdownFileLinks.localFile(path: "link", workspace: workspace.path, hostPath: hostPath)
            #expect((approved != nil) == (target == outside))
        }
        for path in ["", "missing", "../elsewhere", ".git/test", outside.path, "~/test", "bad\0text"] {
            #expect(MarkdownFileLinks.localFile(path: path, workspace: workspace.path) == nil)
        }
        #expect(MarkdownFileLinks.localFile(path: "unknown.bin", workspace: "") == nil)
    }
}
