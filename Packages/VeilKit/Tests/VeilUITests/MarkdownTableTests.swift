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
}
