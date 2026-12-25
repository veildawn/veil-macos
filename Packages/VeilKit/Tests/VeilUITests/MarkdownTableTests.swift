import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct MarkdownTableTests {
    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }

    @Test func labelAndProseShareTracksBeforeScrolling() {
        let widths = MarkdownTableLayout.widths(ideal: [114, 344, 344], viewport: 757, fontSize: 14)
        #expect(widths[0] == 114)
        #expect(abs(widths[1] - widths[2]) <= 1)
        #expect(widths.reduce(0, +) == 757)
        let narrow = MarkdownTableLayout.widths(ideal: [114, 344, 344], viewport: 320, fontSize: 14)
        #expect(narrow.reduce(0, +) > 320)
        #expect(narrow[1] == narrow[2])
        #expect(MarkdownTableLayout.widths(ideal: [344], viewport: 150, fontSize: 16) == [150])
    }

    @Test(arguments: [759, 540, 320])
    func comparisonFitsOrScrollsToLastColumn(width: Int) async throws {
        _ = NSApplication.shared
        let size = CGSize(width: width, height: 480)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let long = String(repeating: "自适应换行，保留完整内容。", count: 3)
        let source = """
        | 维度 | 方案一 | 方案二 |
        | --- | --- | --- |
        | 无外网的局域网 | \(long) | \(long) |
        | 其他 | 短 | |
        """
        let host = NSHostingView(rootView: MarkdownView(source)
            .frame(width: size.width).fixedSize(horizontal: false, vertical: true)
            .frame(width: size.width, height: size.height, alignment: .topLeading))
        window.contentView = host
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); await Task.yield() }
        let scroll = try #require(scrollView(in: host))
        let document = try #require(scroll.documentView)
        #expect((document.frame.width > scroll.contentSize.width + 1) == (width == 320))
        #expect(document.frame.height > 3 * 32)
        document.scroll(NSPoint(x: document.frame.width, y: 0))
        #expect(abs(scroll.documentVisibleRect.maxX - document.frame.width) <= 1)
    }

    @Test func longTableReflowsWhenTheViewportNarrowsAndWidens() async throws {
        VeilScrollbars.install()
        _ = NSApplication.shared
        let rows = (0..<120).map { ["Row \($0)", "A long cell with several words", "Another long cell with several words"] }
        func table(width: CGFloat) -> some View {
            ScrollView {
                TableBlockView(header: ["Name", "Expected", "Actual"], rows: rows, fontSize: 14, muted: false)
                    .frame(width: width)
            }.frame(width: 720, height: 540)
        }
        let window = NSWindow(contentRect: CGRect(x: -5000, y: 0, width: 720, height: 540),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: table(width: 680))
        window.contentView = host
        window.orderBack(nil)
        for width: CGFloat in [680, 320, 680] {
            host.rootView = table(width: width)
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); await Task.yield() }
            let outer = try #require(scrollView(in: host))
            let document = try #require(outer.documentView)
            #expect(document.frame.height > 3500)
            let inner = scrollView(in: document)
            if width == 320 {
                let horizontal = try #require(inner)
                #expect((horizontal.documentView?.frame.width ?? 0) > horizontal.contentSize.width)
            } else {
                #expect(inner == nil)
            }
        }
    }

    @Test(arguments: [CGSize(width: 896, height: 583), CGSize(width: 1024, height: 664)], [false, true])
    func wrappedRowsSurviveStreamingScrollingAndReopening(size: CGSize, inChat: Bool) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let start = """
        | 场景 | 操作步骤 | 预期 | 判定边界 |
        | --- | --- | --- | --- |
        | 创建 | 连续两次创建成员并检查每一次提交后的结果是否稳定且没有出现错误 | 两次均创建成功，从提交到结果稳定期间均没有出现重名红字。 |
        """
        let detail = String(repeating: "每次切换会话后，草稿内容应完整保留。", count: 7)
        let streaming = start + detail
        let complete = streaming + "|\n| 切换 | 重新打开对话 | 正常 | \(detail) |"

        func message(_ source: String) -> some View {
            Group {
                if inChat {
                    VStack(alignment: .leading, spacing: 6) {
                        MessageAuthorView(MessageAuthor(name: "苏"))
                        TimelineRowView(.assistant(VPItem.with {
                            $0.kind = .assistantMessage
                            $0.text = source
                            $0.status = .inProgress
                        }), turnActive: true)
                    }
                } else {
                    MarkdownView(source)
                }
            }
                // Keep this fixture narrower than the four columns' minimum
                // readable width so every streaming phase exercises scrolling.
                .frame(width: inChat ? 325 : size.width - 584)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
        }

        func measure(_ host: NSView) async throws -> CGFloat {
            host.layoutSubtreeIfNeeded()
            let scroll = try #require(scrollView(in: host))
            let document = try #require(scroll.documentView)
            let height = document.frame.height
            #expect(document.frame.width > scroll.contentSize.width)
            document.scroll(NSPoint(x: document.frame.width, y: 0))
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            #expect(scroll.documentVisibleRect.minX > 0)
            #expect(abs(scroll.documentVisibleRect.maxX - document.frame.width) <= 1)
            #expect(document.frame.height == height)
            return height
        }

        let host = NSHostingView(rootView: message(start))
        window.contentView = host
        let initial = try await measure(host)
        host.rootView = message(streaming)
        let partial = try await measure(host)
        #expect(partial > initial + 40)
        host.rootView = message(complete)
        let finished = try await measure(host)
        #expect(finished > partial + 60)

        let reopened = NSHostingView(rootView: message(complete))
        window.contentView = reopened
        let restored = try await measure(reopened)
        #expect(restored == finished)
    }

    @Test func tableSettlesOnFirstLayoutPassAndSupportsSearchAndFileLinks() async throws {
        _ = NSApplication.shared
        let source = """
        | 模块 | 关键实现 | 验证状态 |
        | --- | --- | --- |
        | 表格排版 | 见 `Sources/TableRenderer.swift:42` 同步宽度提案 | 已通过 120Hz 测试 |
        | 文本合并 | 相邻标题与列表共享可选中容器 | 零跳变 |
        """
        var opened: [MarkdownFileReference] = []
        func makeView(query: String) -> some View {
            MarkdownView(source)
                .environment(\.timelineFindQuery, query)
                .environment(\.veilOpenFileLink, MarkdownFileLinkAction { opened.append($0) })
                .frame(width: 720)
                .fixedSize(horizontal: false, vertical: true)
        }
        let window = NSWindow(contentRect: CGRect(x: -5000, y: 0, width: 720, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: makeView(query: ""))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let firstPassHeight = host.fittingSize.height
        #expect(firstPassHeight > 70)
        for _ in 0..<3 {
            await Task.yield()
            host.layoutSubtreeIfNeeded()
        }
        #expect(host.fittingSize.height == firstPassHeight)

        func findTextView(_ view: NSView) -> MarkdownTextView? {
            if let text = view as? MarkdownTextView { return text }
            return view.subviews.lazy.compactMap(findTextView).first
        }
        let textView = try #require(findTextView(host))
        let storage = try #require(textView.textStorage)
        let codePos = (textView.string as NSString).range(of: "Sources/TableRenderer.swift:42").location
        try #require(codePos != NSNotFound)
        let link = try #require(storage.attribute(.link, at: codePos, effectiveRange: nil) as? URL)
        textView.clicked(onLink: link, at: codePos)
        #expect(opened == [MarkdownFileReference(path: "Sources/TableRenderer.swift", line: 42)])

        host.rootView = makeView(query: "120Hz")
        host.layoutSubtreeIfNeeded()
        let matchPos = (textView.string as NSString).range(of: "120Hz").location
        try #require(matchPos != NSNotFound)
        #expect(storage.attribute(.backgroundColor, at: matchPos, effectiveRange: nil) != nil)
    }
}
