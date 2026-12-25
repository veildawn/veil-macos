import Foundation
import Testing
@testable import VeilClientRuntime

@Suite struct ReleaseCheckTests {
    @Test func onlyExplicitPublicRepositories() {
        for name in ["", "$(VEIL_RELEASE_REPOSITORY)", "https://invalid.example", "/repo", "user/", "org/..",
                     "org/other/repo", "org/repo?x", "name@host/repo", "org/%2F"] {
            #expect(ReleaseCheck(repository: name, installed: "1.0.0", architecture: "arm64") == nil)
        }
        #expect(ReleaseCheck(repository: "example/test-app", installed: "nightly", architecture: "arm64") == nil)
    }

    @Test func feedsFollowInstalledArchitecture() throws {
        for arch in ["arm64", "x86_64"] {
            let source = try #require(ReleaseCheck(repository: "example/test-app", installed: "0.1.0", architecture: arch))
            #expect(source.feed.absoluteString == "https://github.com/example/test-app/releases/latest/download/appcast-\(arch).xml")
        }
        #expect(ReleaseCheck(repository: "example/test-app", installed: "0.1.0", architecture: "../bad") == nil)
    }
}

extension ReleaseCheckTests {
    @Test func notesUseInstalledTagAndLocalizedHighlights() throws {
        let source = try #require(ReleaseCheck(repository: "example/test-app", installed: "1.2.3", architecture: "arm64"))
        #expect(source.notesURL.absoluteString == "https://api.github.com/repos/example/test-app/releases/tags/v1.2.3")
        let body = "## 文件预览\r\n\r\n- 打开预览。\r\n- **复制**内容。\r\n\r\n下载说明\r\n\r\n## Preview\r\n\r\n- Preview files.\r\n\r\nInstall"
        let data = try JSONEncoder().encode(["tag_name": "v1.2.3", "body": body])
        #expect(try source.parseNotes(data, status: 200, chinese: true) == "## 文件预览\n\n- 打开预览。\n- **复制**内容。")
        #expect(try source.parseNotes(data, status: 200, chinese: false) == "## Preview\n\n- Preview files.")
    }

    @Test func notesPreserveMarkdownWithinHighlights() throws {
        let source = try #require(ReleaseCheck(repository: "example/test-app", installed: "1.2.3", architecture: "arm64"))
        let highlights = """
        ## 更新预览

        - **查看**[说明](https://example.com/notes)
          - 使用 `Preview`
          - *更多选项*
        - 继续工作
        """
        let body = highlights + "\n\n下载说明\n\n## Preview\n\n- Preview files."
        let data = try JSONEncoder().encode(["tag_name": "v1.2.3", "body": body])
        #expect(try source.parseNotes(data, status: 200, chinese: true) == highlights)
        #expect(try source.parseNotes(data, status: 200, chinese: false) == "## Preview\n\n- Preview files.")
    }

    @Test func notesHandleMissingAndUnexpectedReleases() throws {
        let source = try #require(ReleaseCheck(repository: "example/test-app", installed: "1.2.3", architecture: "arm64"))
        #expect(try source.parseNotes(Data(), status: 404, chinese: true) == nil)
        #expect(try source.parseNotes(Data(#"{"tag_name":"v1.2.3","body":null}"#.utf8), status: 200, chinese: true) == nil)
        let data = Data(#"{"tag_name":"v1.2.3","body":"Single language"}"#.utf8)
        #expect(try source.parseNotes(data, status: 200, chinese: true) == "Single language")
        #expect(throws: URLError.self) { try source.parseNotes(data, status: 403, chinese: true) }
        let other = Data(#"{"tag_name":"v2.0.0","body":"Newer"}"#.utf8)
        #expect(throws: URLError.self) { try source.parseNotes(other, status: 200, chinese: false) }
    }
}
