import AppKit
import SwiftUI

/// Keep inline code and surrounding prose in a single native selection.
struct SelectableMarkdown: NSViewRepresentable {
    @Environment(\.openURL) private var openURL
    let value: AttributedString
    let size: CGFloat
    let weight: Font.Weight
    let muted: Bool

    func makeNSView(context: Context) -> MarkdownTextView {
        let view = MarkdownTextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = false
        view.linkTextAttributes = [.foregroundColor: NSColor(VeilTheme.link)]
        return view
    }

    func updateNSView(_ view: MarkdownTextView, context: Context) {
        view.openLink = { [openURL] url in openURL(url) }
        let rendered = attributedText()
        guard view.attributedString() != rendered else { return }
        view.textStorage?.setAttributedString(rendered)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        container.containerSize = CGSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }

    func attributedText() -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let foreground = NSColor(muted ? VeilTheme.secondaryText : VeilTheme.primaryText)
        var previousLink: URL?
        for run in value.runs {
            defer { previousLink = run.link }
            let intent = run.inlinePresentationIntent ?? []
            let bold = intent.contains(.stronglyEmphasized)
            var font = NSFont.systemFont(ofSize: size, weight: bold ? .bold : weight == .semibold ? .semibold : .regular)
            var attributes: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraph, .foregroundColor: foreground]
            if intent.contains(.code) {
                font = .monospacedSystemFont(ofSize: size - 1, weight: bold ? .bold : .regular)
                attributes[.backgroundColor] = NSColor(VeilTheme.inlineCode)
                attributes[.inlineCode] = true
            }
            if intent.contains(.emphasized) {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            attributes[.font] = font
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link {
                attributes[.link] = link
                if let ref = MarkdownFileLinks.parseURL(link) {
                    attributes[.toolTip] = ref.path
                    if previousLink != link {
                        let icon = NSTextAttachment()
                        icon.image = WorkspaceFileIcon.image(for: ref.path)
                        let side = ceil(size + 3)
                        icon.bounds = CGRect(x: 0, y: round((font.capHeight - side) / 2), width: side, height: side)
                        let prefix = NSMutableAttributedString(attachment: icon)
                        prefix.addAttributes([.link: link, .toolTip: ref.path, .paragraphStyle: paragraph],
                                             range: NSRange(location: 0, length: prefix.length))
                        result.append(prefix)
                    }
                }
            }
            result.append(NSAttributedString(string: String(value[run.range].characters), attributes: attributes))
        }
        return result
    }
}

private extension NSAttributedString.Key {
    static let inlineCode = Self("VeilInlineCode")
}

final class MarkdownTextView: NSTextView {
    var openLink: ((URL) -> Void)?

    // A file badge is decoration. Never paste its attachment character into a path.
    override func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let storage = textStorage, selectedRanges.contains(where: { storage.containsAttachments(in: $0.rangeValue) }) else {
            return super.writeSelection(to: pasteboard, types: types)
        }
        let selection = NSMutableAttributedString()
        for range in selectedRanges {
            selection.append(storage.attributedSubstring(from: range.rangeValue))
        }
        selection.enumerateAttribute(.attachment, in: NSRange(location: 0, length: selection.length), options: .reverse) {
            attachment, range, _ in
            if attachment != nil { selection.deleteCharacters(in: range) }
        }
        pasteboard.declareTypes([.string], owner: nil)
        return pasteboard.setString(selection.string, forType: .string)
    }

    // Use the same file and web routing as SwiftUI Markdown links.
    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL { openLink?(url) }
    }

    override func selectionRange(forProposedRange range: NSRange, granularity: NSSelectionGranularity) -> NSRange {
        if granularity == .selectByWord, let storage = textStorage, range.location < storage.length {
            var code = NSRange()
            if storage.attribute(.inlineCode, at: range.location, longestEffectiveRange: &code,
                                 in: NSRange(location: 0, length: storage.length)) != nil,
               NSMaxRange(range) <= NSMaxRange(code) {
                return code
            }
        }
        return super.selectionRange(forProposedRange: range, granularity: granularity)
    }
}
