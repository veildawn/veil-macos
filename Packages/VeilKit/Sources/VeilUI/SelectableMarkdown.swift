import AppKit
import SwiftUI

/// Native selection and link menus for plain and styled message text alike.
struct SelectableMarkdown: NSViewRepresentable {
    @Environment(\.openURL) private var openURL
    @Environment(\.timelineFindQuery) private var query
    let value: AttributedString
    let size: CGFloat
    let weight: Font.Weight
    let muted: Bool
    var bubble = false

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
        updateText(view, query: query)
    }

    fileprivate struct Style: Equatable {
        let size: CGFloat
        let weight: Font.Weight
        let muted: Bool
        let bubble: Bool
        let query: String
    }

    func updateText(_ view: MarkdownTextView, query: String) {
        let style = Style(size: size, weight: weight, muted: muted, bubble: bubble, query: query)
        if let previous = view.rendered, previous.style == style {
            if previous.value == value { return }
            if query.isEmpty, let storage = view.textStorage, let suffix = appendedText(after: previous.value) {
                storage.append(attributedText(suffix, query: ""))
                if !view.tracksGitHub { view.tracksGitHub = suffix.runs.contains { GitHubLink.accepts($0.link) } }
                view.rendered = (value, style)
                return
            }
        }
        view.tracksGitHub = value.runs.contains { GitHubLink.accepts($0.link) }
        view.applyRenderedText(attributedText(value, query: query))
        view.rendered = (value, style)
    }

    // Check the styled prefix before creating fonts, badges and paragraph styles.
    // A continuing link can change its label, and a second newline alters spacing.
    private func appendedText(after old: AttributedString) -> AttributedString? {
        guard !old.characters.isEmpty, old.runs.last?.link == nil, old.characters.last != "\n",
              let end = value.characters.index(value.startIndex, offsetBy: old.characters.count, limitedBy: value.endIndex),
              end < value.endIndex, value[..<end] == old else { return nil }
        return AttributedString(value[end...])
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownTextView, context: Context) -> CGSize? {
        guard let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        let width = proposal.width ?? .infinity
        let size = CGSize(width: width.isFinite ? max(1, width) : .greatestFiniteMagnitude,
                          height: .greatestFiniteMagnitude)
        if container.containerSize != size { container.containerSize = size }
        layout.ensureLayout(for: container)
        let height = ceil(layout.usedRect(for: container).height)
        guard bubble || !width.isFinite else { return CGSize(width: width, height: height) }
        // usedRect can span the entire container even for a two-character bubble.
        let glyphs = layout.glyphRange(for: container)
        let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
        return CGSize(width: min(width, ceil(bounds.width)), height: height)
    }

    func attributedText() -> NSAttributedString { attributedText(value, query: query) }

    private func attributedText(_ value: AttributedString, query: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = size >= 14 ? 5 : 3
        let foreground = NSColor(muted ? VeilTheme.secondaryText : (bubble ? VeilTheme.userBubbleText : VeilTheme.primaryText))
        let baseWeight: NSFont.Weight = weight == .semibold ? .semibold : weight == .medium ? .medium : .regular
        var previousLink: URL?
        for run in value.runs {
            defer { previousLink = run.link }
            let intent = run.inlinePresentationIntent ?? []
            let bold = intent.contains(.stronglyEmphasized)
            var font = NSFont.systemFont(ofSize: size, weight: bold ? .bold : baseWeight)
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
            var display = String(value[run.range].characters)
            if let link = run.link {
                attributes[.link] = link
                if link.isWebLink {
                    attributes[.toolTip] = link.absoluteString + "\n" + VeilLabels.string("markdown.copy_link_hint")
                }
                if GitHubLink.accepts(link) {
                    attributes[.underlineStyle] = NSUnderlineStyle.single.union(.patternDot).rawValue
                    let label = GitHubLink.label(for: link, original: display)
                    if label != display { attributes[.originalURL] = display }
                    display = label
                    if previousLink != link {
                        let icon = NSTextAttachment()
                        icon.image = GitHubLink.icon()
                        let side = ceil(size * 0.93)
                        icon.bounds = CGRect(x: 0, y: round((font.capHeight - side) / 2), width: side * 1.375, height: side)
                        let prefix = NSMutableAttributedString(attachment: icon)
                        prefix.addAttributes([.link: link, .paragraphStyle: paragraph],
                                             range: NSRange(location: 0, length: prefix.length))
                        result.append(prefix)
                    }
                } else if let ref = MarkdownFileLinks.parseURL(link) {
                    attributes[.toolTip] = ref.path
                    if previousLink != link {
                        let icon = NSTextAttachment()
                        // Reserve the gap inside the attachment so copied paths contain no extra spaces.
                        let badge = WorkspaceFileIcon.image(for: ref.path)
                        let side = ceil(size + 2)
                        let gap = ceil(size * 0.36)
                        let canvas = NSSize(width: side + gap, height: side)
                        let padded = NSImage(size: canvas)
                        padded.lockFocus()
                        badge.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
                        padded.unlockFocus()
                        icon.image = padded
                        icon.bounds = CGRect(origin: CGPoint(x: 0, y: round((font.capHeight - side) / 2) + 1), size: canvas)
                        let prefix = NSMutableAttributedString(attachment: icon)
                        prefix.addAttributes([.link: link, .toolTip: ref.path, .paragraphStyle: paragraph],
                                             range: NSRange(location: 0, length: prefix.length))
                        result.append(prefix)
                    }
                }
            }
            result.append(NSAttributedString(string: display, attributes: attributes))
        }
        // Preserve both newlines on copy, with the same 10 pt gap as the block stack.
        let text = result.string
        for gap in text.ranges(of: "\n\n") {
            let spacer = NSMutableParagraphStyle()
            spacer.maximumLineHeight = 10 - paragraph.lineSpacing
            let index = NSRange(gap, in: text).location + 1
            result.addAttribute(.paragraphStyle, value: spacer, range: NSRange(location: index, length: 1))
        }
        for range in TimelineHighlight.ranges(in: text, query: query) {
            result.addAttribute(.backgroundColor, value: NSColor.systemOrange.withAlphaComponent(0.55),
                                range: NSRange(range, in: text))
        }
        return result
    }
}

private extension URL {
    var isWebLink: Bool { scheme?.lowercased() == "https" || scheme?.lowercased() == "http" }
}

private extension NSAttributedString.Key {
    static let originalURL = Self("VeilOriginalURL")
    static let inlineCode = Self("VeilInlineCode")
}

final class MarkdownTextView: NSTextView {
    fileprivate var rendered: (value: AttributedString, style: SelectableMarkdown.Style)?
    var openLink: ((URL) -> Void)?
    private let hover = GitHubHover()
    private var tracking: NSTrackingArea?
    var tracksGitHub = false {
        didSet { if tracksGitHub != oldValue { updateTrackingAreas() } }
    }

    /// Most tokens extend the final paragraph. Keep layout and selection in
    /// the unchanged prefix. A closing delimiter can restyle earlier text,
    /// so only append when the attributes also match.
    func applyRenderedText(_ rendered: NSAttributedString) {
        guard let storage = textStorage, !storage.isEqual(to: rendered) else { return }
        let end = storage.length
        if end > 0, end < rendered.length,
           storage.isEqual(to: rendered.attributedSubstring(from: NSRange(location: 0, length: end))) {
            storage.append(rendered.attributedSubstring(from: NSRange(location: end, length: rendered.length - end)))
        } else {
            storage.setAttributedString(rendered)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking); self.tracking = nil }
        guard tracksGitHub else { return }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInActiveApp, .mouseMoved, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard tracksGitHub, let manager = layoutManager, let container = textContainer,
              let storage = textStorage, storage.length > 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        let origin = textContainerOrigin
        let index = manager.characterIndex(for: CGPoint(x: point.x - origin.x, y: point.y - origin.y),
                                           in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        var range = NSRange()
        guard index < storage.length,
              let url = storage.attribute(.link, at: index, longestEffectiveRange: &range,
                                          in: NSRange(location: 0, length: storage.length)) as? URL,
              GitHubLink.accepts(url) else { hover.scheduleDismissal(); return }
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
        if rect.contains(point) { hover.show(url, bounds: rect, in: self) }
        else { hover.scheduleDismissal() }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if tracking === event.trackingArea { hover.scheduleDismissal() }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        hover.dismiss()
        super.viewWillMove(toWindow: newWindow)
    }

    // A file badge is decoration. Never paste its attachment character into a path.
    override func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let storage = textStorage, selectedRanges.contains(where: {
            let range = $0.rangeValue
            return storage.containsAttachments(in: range) || (range.length > 0 && storage.attribute(.originalURL, at: range.location, effectiveRange: nil) != nil)
        }) else {
            return super.writeSelection(to: pasteboard, types: types)
        }
        let selection = NSMutableAttributedString()
        for range in selectedRanges {
            let piece = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range.rangeValue))
            storage.enumerateAttribute(.originalURL, in: range.rangeValue, options: .reverse) { value, segment, _ in
                guard let original = value as? String else { return }
                var full = NSRange()
                _ = storage.attribute(.originalURL, at: segment.location, longestEffectiveRange: &full, in: NSRange(location: 0, length: storage.length))
                guard full == segment else { return }
                piece.replaceCharacters(in: NSRange(location: segment.location - range.rangeValue.location, length: segment.length),
                                        with: NSAttributedString(string: original))
            }
            selection.append(piece)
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
        guard let url = link as? URL else { return }
        activateLink(url, modifiers: NSApp.currentEvent?.modifierFlags ?? [])
    }

    func activateLink(_ url: URL, modifiers: NSEvent.ModifierFlags, pasteboard: NSPasteboard = .general) {
        if url.isWebLink, modifiers.contains(.option) {
            pasteboard.clearContents()
            pasteboard.setString(url.absoluteString, forType: .string)
        } else {
            openLink?(url)
        }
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
