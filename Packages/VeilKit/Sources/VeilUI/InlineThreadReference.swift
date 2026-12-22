import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol

/// The ordinal refers only to an entry in the separately supplied reference list.
/// Text alone can never authorize a thread. Repeated mentions share one brief.
public enum InlineThreadReference {
    public static func title(_ current: String?, fallback: String?) -> String {
        for candidate in [current, fallback] {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { return value }
        }
        return VeilLabels.string("timeline.thread_ref")
    }

    /// Only complete IDs qualify. Bare IDs are accepted as a standalone paste.
    public static func candidates(in text: String) -> [(id: String, range: NSRange)] {
        guard text.contains("thr_") else { return [] }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if TypeID.isValid(trimmed, prefix: "thr") {
            return [(trimmed, (text as NSString).range(of: trimmed))]
        }
        return text.matches(of: #/@(thr_[a-z0-9]{26})(?![A-Za-z0-9_])/#).compactMap { match in
            let id = String(match.1)
            guard TypeID.isValid(id, prefix: "thr") else { return nil }
            return (id, NSRange(match.range, in: text))
        }
    }

    struct Match {
        let range: Range<String.Index>
        let ref: DraftThreadRef
    }

    static func matches(_ text: String, refs: [DraftThreadRef]) -> [Match] {
        guard !refs.isEmpty else { return [] }
        return text.matches(of: #/@([1-9][0-9]*)「([^」\r\n]*)」/#).compactMap { match in
            guard let number = Int(match.1), number <= refs.count else { return nil }
            return Match(range: match.range, ref: refs[number - 1])
        }
    }

    /// Copy as pasteable references, including when just one of several was selected.
    public static func clipboardText(_ text: String, ids: [String]) -> String {
        let refs = ids.map { DraftThreadRef(id: $0, title: "") }
        var result = text
        for match in matches(text, refs: refs).reversed() {
            result.replaceSubrange(match.range, with: "@" + match.ref.id)
        }
        return result
    }

    static func unplaced(_ text: String, refs: [DraftThreadRef]) -> [DraftThreadRef] {
        let placed = Set(matches(text, refs: refs).map(\.ref.id))
        return refs.filter { !placed.contains($0.id) }
    }

    @MainActor static func badge(_ title: String, dark: Bool) -> NSImage {
        let ink = dark ? NSColor(srgbRed: 0.62, green: 0.80, blue: 1, alpha: 1)
                       : NSColor(srgbRed: 0.09, green: 0.32, blue: 0.62, alpha: 1)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: ink, .paragraphStyle: style
        ]
        let label = NSAttributedString(string: title, attributes: attrs)
        let width = min(178, ceil(label.size().width))
        let size = NSSize(width: width + 36, height: 22)
        let image = NSImage(size: size, flipped: false) { bounds in
            ink.withAlphaComponent(dark ? 0.14 : 0.10).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 0.5), xRadius: 6, yRadius: 6).fill()
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
                .applying(.init(paletteColors: [ink]))
            let icon = NSImage(systemSymbolName: "bubble.left.and.text.bubble.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            icon?.draw(in: NSRect(x: 8, y: 4, width: 15, height: 14))
            label.draw(with: NSRect(x: 26, y: floor((22 - label.size().height) / 2), width: width, height: label.size().height),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            return true
        }
        image.accessibilityDescription = title
        return image
    }

    @MainActor public static func attachment(_ ref: DraftThreadRef, dark: Bool) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.attachmentCell = MentionCell(ref: ref, image: badge(ref.title, dark: dark))
        let value = NSMutableAttributedString(attachment: attachment)
        value.addAttribute(.toolTip, value: ref.title, range: NSRange(location: 0, length: value.length))
        return value
    }

    @MainActor public static func editorText(_ text: String, refs: [DraftThreadRef], dark: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
        for match in matches(text, refs: refs).reversed() {
            result.replaceCharacters(in: NSRange(match.range, in: text), with: attachment(match.ref, dark: dark))
        }
        // Drafts created by older clients or "Return to parent" have no inline position.
        for ref in unplaced(text, refs: refs).reversed() {
            result.insert(attachment(ref, dark: dark), at: 0)
        }
        return result
    }

    @MainActor public static func contents(_ value: NSAttributedString) -> (text: String, refs: [DraftThreadRef]) {
        guard value.string.contains("\u{fffc}") else { return (value.string, []) }
        var refs: [DraftThreadRef] = []
        let text = NSMutableString(string: value.string)
        var replacements: [(NSRange, String)] = []
        value.enumerateAttribute(.attachment, in: NSRange(location: 0, length: value.length)) { attribute, range, _ in
            guard let ref = ((attribute as? NSTextAttachment)?.attachmentCell as? MentionCell)?.ref else { return }
            let index = refs.firstIndex { $0.id == ref.id } ?? refs.count
            if index == refs.count { refs.append(ref) }
            let title = ref.title.replacingOccurrences(of: "」", with: "』")
                .replacingOccurrences(of: "@", with: "＠").replacingOccurrences(of: "<", with: "＜")
                .components(separatedBy: .newlines).joined(separator: " ")
            replacements.append((range, "@\(index + 1)「\(title)」"))
        }
        for (range, marker) in replacements.reversed() { text.replaceCharacters(in: range, with: marker) }
        return (text as String, refs)
    }
}

private final class MentionCell: NSTextAttachmentCell {
    let ref: DraftThreadRef?

    init(ref: DraftThreadRef, image: NSImage) {
        self.ref = ref
        super.init(imageCell: image)
    }

    required init(coder: NSCoder) { ref = nil; super.init(coder: coder) }
    override func cellBaselineOffset() -> NSPoint { NSPoint(x: 0, y: -5) }
}
