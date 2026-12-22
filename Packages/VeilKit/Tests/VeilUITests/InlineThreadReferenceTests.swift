import AppKit
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilUI

@MainActor
struct InlineThreadReferenceTests {
    let first = DraftThreadRef(id: TypeID.make("thr"), title: "方案 A")
    let second = DraftThreadRef(id: TypeID.make("thr"), title: "方案 B")

    @Test func pastedIDsRequireAnExactMatch() {
        let text = "👋对照@\(first.id)和@\(second.id)的结论"
        let matches = InlineThreadReference.candidates(in: text)
        #expect(matches.map(\.id) == [first.id, second.id])
        #expect(matches.map { (text as NSString).substring(with: $0.range) } == ["@\(first.id)", "@\(second.id)"])
        #expect(InlineThreadReference.candidates(in: first.id).first?.id == first.id)
        #expect(InlineThreadReference.candidates(in: "@\(first.id)x @thr_foo @\(second.id)_").isEmpty)
        let plain = InlineThreadReference.editorText(text, refs: [], dark: false)
        #expect(InlineThreadReference.contents(plain).refs.isEmpty)
        #expect(plain.string == text)
    }

    @Test func roundTripRepeatedMentionsAndRemoveTheLastOccurrence() {
        let text = "对照@1「方案 A」和@2「方案 B」，按@1「方案 A」改。"
        let editor = NSMutableAttributedString(attributedString: InlineThreadReference.editorText(text, refs: [first, second], dark: true))
        #expect(editor.string == "对照\u{fffc}和\u{fffc}，按\u{fffc}改。")
        #expect(InlineThreadReference.contents(editor).text == text)
        let copied = InlineThreadReference.clipboardText(text, ids: [first.id, second.id])
        #expect(copied == "对照@\(first.id)和@\(second.id)，按@\(first.id)改。")
        editor.deleteCharacters(in: NSRange(location: 2, length: 1))
        let reordered = InlineThreadReference.contents(editor)
        #expect(reordered.refs == [second, first])
        #expect(reordered.text == "对照和@1「方案 B」，按@2「方案 A」改。")
        editor.deleteCharacters(in: NSRange(location: 6, length: 1))
        #expect(InlineThreadReference.contents(editor).refs == [second])
    }

    @Test func legacyReferencesAndInactiveTitles() {
        let editor = InlineThreadReference.editorText("继续", refs: [first], dark: false)
        #expect(InlineThreadReference.contents(editor).refs == [first])
        #expect(InlineThreadReference.title("新标题", fallback: "旧标题") == "新标题")
        #expect(InlineThreadReference.title(" ", fallback: "旧标题") == "旧标题")
        #expect(InlineThreadReference.matches("@2「missing」", refs: [first]).isEmpty)
    }
}
