import AppKit
import SwiftUI
import VeilClientRuntime

struct MarkdownTableText: Equatable {
    let header: [String]?
    let rows: [[String]]
    let widths: [CGFloat]
    let fontSize: CGFloat
    let muted: Bool
    let fileLinks: Bool
    var startsWithSeparator = false

    var totalWidth: CGFloat { widths.reduce(0, +) }
}

/// Native selection and link menus for plain and styled message text alike.
struct SelectableMarkdown: NSViewRepresentable {
    @Environment(\.openURL) private var openURL
    @Environment(\.timelineFindQuery) private var query
    @Environment(\.timelineFindRowID) private var findRowID

    fileprivate enum Source: Equatable {
        case formatted(AttributedString)
        case plainCode(String)
        case list(MarkdownListText)
        case table(MarkdownTableText)

        var attributed: AttributedString {
            switch self {
            case .formatted(let value): value
            case .plainCode(let text): AttributedString(text)
            case .list, .table: AttributedString()
            }
        }

        var tracksGitHub: Bool {
            switch self {
            case let .formatted(value): value.runs.contains { GitHubLink.accepts($0.link) }
            case .plainCode: false
            case let .list(list): list.items.contains { $0.text.runs.contains { GitHubLink.accepts($0.link) } }
            case let .table(table):
                (table.header ?? []).contains { $0.localizedCaseInsensitiveContains("github.com/") }
                    || table.rows.contains { $0.contains { $0.localizedCaseInsensitiveContains("github.com/") } }
            }
        }
    }

    private let source: Source
    let size: CGFloat
    let weight: Font.Weight
    let muted: Bool
    let bubble: Bool
    private enum Format { case prose, wrappedCode, unwrappedCode }
    private let format: Format
    private var codeBlock: Bool { format != .prose }

    init(value: AttributedString, size: CGFloat, weight: Font.Weight, muted: Bool, bubble: Bool = false) {
        self.source = .formatted(value)
        self.size = size
        self.weight = weight
        self.muted = muted
        self.bubble = bubble
        format = .prose
    }

    init(code: String, highlighted: AttributedString?, wrap: Bool) {
        source = highlighted.map(Source.formatted) ?? .plainCode(code)
        size = 12.5
        weight = .regular
        muted = false
        bubble = false
        format = wrap ? .wrappedCode : .unwrappedCode
    }

    init(list: MarkdownListText, bubble: Bool = false) {
        source = .list(list)
        // Each item owns its font. Appending a larger heading must not
        // change the style of the already rendered prefix.
        size = list.items.first?.size ?? 0
        weight = .regular
        muted = false
        self.bubble = bubble
        format = .prose
    }

    init(table: MarkdownTableText) {
        source = .table(table)
        size = table.fontSize - 1
        weight = .regular
        muted = table.muted
        bubble = false
        format = .prose
    }

    func makeNSView(context: Context) -> TextHost {
        let tracksWidth = format != .unwrappedCode
        func host(_ view: MarkdownTextView) -> TextHost {
            codeBlock ? CodeTextHost(view) : TextHost(view)
        }
        if let view = MarkdownTextPool.acquire(tracksWidth: tracksWidth) { return host(view) }
        let view = MarkdownTextView(tracksWidth: tracksWidth)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.allowsUndo = false
        view.usesFontPanel = false
        view.usesRuler = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.linkTextAttributes = [.foregroundColor: NSColor(VeilTheme.link)]
        return host(view)
    }

    // SwiftUI owns the representable's NSView. Only the detached TextKit
    // child is eligible for reuse when a lazy row is dismantled.
    class TextHost: NSView {
        let text: MarkdownTextView

        init(_ text: MarkdownTextView) {
            self.text = text
            super.init(frame: .zero)
            text.autoresizingMask = [.width, .height]
            text.frame = bounds
            addSubview(text)
        }

        required init?(coder: NSCoder) { nil }
    }

    /// Most snippets fit in the column. Introduce a horizontal viewport
    /// only on overflow, keeping the same text view and selection as the
    /// stream grows or the user resizes the window.
    private final class CodeTextHost: TextHost {
        private var scroll: NSScrollView?

        func setWrap(_ wrap: Bool) {
            if let container = text.textContainer, container.widthTracksTextView != wrap {
                container.widthTracksTextView = wrap
                text.measurements.removeAll(keepingCapacity: true)
                text.codeWidth = .init()
            }
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard bounds.width > 0 else { return }
            let wraps = text.textContainer?.widthTracksTextView == true
            guard let width = wraps ? bounds.width : text.measurements[.greatestFiniteMagnitude]?.width else { return }
            if scroll == nil, width > bounds.width + 0.5 {
                let focused = window?.firstResponder === text
                let selection = text.selectedRanges
                let scroll = CodeScrollView(frame: bounds)
                scroll.autoresizingMask = [.width, .height]
                scroll.drawsBackground = false
                scroll.verticalScrollElasticity = .none
                addSubview(scroll)
                text.autoresizingMask = []
                scroll.documentView = text
                self.scroll = scroll
                if focused { window?.makeFirstResponder(text) }
                if text.selectedRanges != selection { text.selectedRanges = selection }
            }
            guard let scroll else { return }
            let size = CGSize(width: max(bounds.width, width), height: bounds.height)
            if text.frame.size != size { text.setFrameSize(size) }
            let clip = scroll.contentView
            let origin = clip.constrainBoundsRect(clip.bounds).origin
            if clip.bounds.origin != origin { clip.scroll(to: origin) }
        }
    }

    /// A long line must not trap a vertical scroll over the code. Keep a
    /// trackpad gesture on its initial axis through finger lift and momentum.
    private final class CodeScrollView: NSScrollView {
        private var horizontalGesture: Bool?

        override func scrollWheel(with event: NSEvent) {
            let clip = contentView
            let discrete = event.phase.isEmpty && event.momentumPhase.isEmpty
            if discrete || event.phase.contains(.began) || event.phase.contains(.mayBegin) { horizontalGesture = nil }
            let shiftWheel = discrete && event.modifierFlags.contains(.shift) && event.scrollingDeltaX == 0
            let x = shiftWheel ? event.scrollingDeltaY : event.scrollingDeltaX
            let y = shiftWheel ? 0 : event.scrollingDeltaY
            if horizontalGesture == nil, x != 0 || y != 0 { horizontalGesture = abs(x) > abs(y) }
            guard horizontalGesture == true, clip.documentRect.width > clip.bounds.width + 0.5 else {
                if let parent = superview?.enclosingScrollView { parent.scrollWheel(with: event) }
                else { super.scrollWheel(with: event) }
                return
            }
            let delta = event.hasPreciseScrollingDeltas ? x : x * horizontalLineScroll
            let next = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: -delta, dy: 0))
            if next.origin != clip.bounds.origin { clip.scroll(to: next.origin) }
        }
    }

    static func dismantleNSView(_ host: TextHost, coordinator: ()) {
        guard host.text.isDescendant(of: host) else { return }
        MarkdownTextPool.release(host.text)
    }

    func updateNSView(_ host: TextHost, context: Context) {
        let view = host.text
        view.openLink = { [openURL] url in openURL(url) }
        view.findRowID = query.isEmpty ? nil : findRowID
        view.streamingReply = context.environment.streamingReply
        updateText(view, query: query)
        (host as? CodeTextHost)?.setWrap(format == .wrappedCode)
    }

    fileprivate struct Style: Equatable {
        let size: CGFloat
        let weight: Font.Weight
        let muted: Bool
        let bubble: Bool
        let codeBlock: Bool
    }

    func updateText(_ view: MarkdownTextView, query: String) {
        let style = Style(size: size, weight: weight, muted: muted, bubble: bubble, codeBlock: codeBlock)
        if let previous = view.rendered, previous.style == style, previous.source == source {
            view.highlight(query)
            return
        }
        if let previous = view.rendered, previous.style == style {
            switch (previous.source, source) {
            case let (.plainCode(old), .plainCode(text)):
                // Streaming code has no inline syntax. Compare the bytes before
                // constructing a potentially very large attributed string.
                if MarkdownRenderingCache.utf8StartsWith(text, sourceCount: text.utf8.count,
                                                        prefix: old, prefixCount: old.utf8.count) {
                    let suffix = String(decoding: text.utf8.dropFirst(old.utf8.count), as: UTF8.self)
                    view.appendRenderedText(attributedText(AttributedString(suffix)), query: query)
                    view.rendered = (source, style)
                    return
                }
            case let (.formatted(old), .formatted(value)):
                if let suffix = appendedText(value, after: old) {
                    view.appendRenderedText(attributedText(suffix), query: query)
                    if !view.tracksGitHub { view.tracksGitHub = suffix.runs.contains { GitHubLink.accepts($0.link) } }
                    view.rendered = (source, style)
                    return
                }
            case let (.list(old), .list(list)):
                if let suffix = appendedItems(list, after: old) {
                    view.appendRenderedText(suffix, query: query)
                    if !view.tracksGitHub {
                        view.tracksGitHub = list.items.dropFirst(old.items.count - 1).contains { item in
                            item.text.runs.contains { GitHubLink.accepts($0.link) }
                        }
                    }
                    view.rendered = (source, style)
                    return
                }
            default: break
            }
        }
        // A replacement may restyle the prefix. Compare the original runs.
        view.highlight("")
        view.codeWidth = .init()
        view.tracksGitHub = source.tracksGitHub
        view.applyRenderedText(attributedText())
        view.rendered = (source, style)
        view.highlight(query)
    }

    private func appendedItems(_ list: MarkdownListText, after old: MarkdownListText) -> NSAttributedString? {
        let count = old.items.count
        guard let last = old.items.last, count <= list.items.count, list.spacing == old.spacing,
              list.items.starts(with: old.items.dropLast()) else { return nil }
        let next = list.items[count - 1]
        if next == last { return attributedList(list, startingAt: count) }
        // The same token can extend a paragraph and start a new one.
        // A changed checkbox, indentation or emphasis needs a fresh render.
        guard last.marker == next.marker, last.depth == next.depth, last.size == next.size,
              last.weight == next.weight, last.muted == next.muted, last.topPadding == next.topPadding,
              let tail = appendedText(next.text, after: last.text) else { return nil }
        return attributedList(list, startingAt: count, continuation: tail)
    }

    /// One paragraph per item. When the list grows, the storage keeps the
    /// items it already shows and only the tail is laid out again.
    private func attributedList(_ list: MarkdownListText, startingAt start: Int = 0,
                                continuation: AttributedString? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString()
        // Include the previous paragraph's last run and terminating newline
        // with its original indent and line height. Keep its marker in place.
        for index in max(0, start - 1)..<list.items.count {
            let item = list.items[index]
            let continuesList = index > 0 && item.marker != nil && list.items[index - 1].marker != nil
            if index >= start, index > 0, !continuesList {
                let previousLineSpacing = MarkdownListText.lineSpacing(list.items[index - 1].size)
                let spacer = NSMutableParagraphStyle()
                spacer.maximumLineHeight = max(1, 10 + item.topPadding - previousLineSpacing)
                result.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: spacer]))
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = MarkdownListText.lineSpacing(item.size)
            if continuesList {
                paragraph.paragraphSpacingBefore = MarkdownListText.spaceBefore(spacing: list.spacing, size: item.size)
            }
            let indent = CGFloat(item.depth) * 18
            paragraph.firstLineHeadIndent = indent
            let foreground = NSColor(item.muted ? VeilTheme.secondaryText : (bubble ? VeilTheme.userBubbleText : VeilTheme.primaryText))
            let font = NSFont.systemFont(ofSize: item.size)
            let marker = item.marker.map { MarkdownListMarker.textAttachment($0, size: item.size, font: font) }
            if let marker { paragraph.headIndent = indent + marker.bounds.width }
            if index >= start, let marker {
                let prefix = NSMutableAttributedString(attachment: marker)
                prefix.addAttributes([.paragraphStyle: paragraph, .font: font, .foregroundColor: foreground],
                                     range: NSRange(location: 0, length: prefix.length))
                result.append(prefix)
            }
            if let text = index < start ? continuation : item.text {
                appendRuns(of: text, to: result, paragraph: paragraph, size: item.size, weight: item.weight, foreground: foreground)
            }
            if index + 1 < list.items.count {
                // A trailing link or code span must end before the separator.
                // Copy also uses the exact run length to restore shortened URLs.
                result.append(NSAttributedString(string: "\n", attributes: [
                    .paragraphStyle: paragraph, .font: font, .foregroundColor: foreground,
                ]))
            }
        }
        return result
    }

    private func attributedTable(_ table: MarkdownTableText) -> NSAttributedString {
        let columns = table.widths.count
        guard columns > 0 else { return NSAttributedString() }
        let textTable = NSTextTable()
        textTable.numberOfColumns = columns
        textTable.collapsesBorders = true
        let result = NSMutableAttributedString()
        let cellSize = table.fontSize - 1
        let foreground = NSColor(table.muted ? VeilTheme.secondaryText : VeilTheme.primaryText)
        let border = NSColor(VeilTheme.separator)
        var tableRow = 0

        func emitRow(_ cells: [String], headerRow: Bool, topBorder: Bool) {
            let weight: Font.Weight = headerRow ? .semibold : .regular
            let fallbackFont: NSFont = headerRow
                ? .systemFont(ofSize: cellSize, weight: .semibold)
                : .monospacedDigitSystemFont(ofSize: cellSize, weight: .regular)
            for col in 0..<columns {
                let block = NSTextTableBlock(table: textTable, startingRow: tableRow, rowSpan: 1, startingColumn: col, columnSpan: 1)
                block.setValue(max(1, table.widths[col] - 14), type: .absoluteValueType, for: .width)
                block.setWidth(7, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(7, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxY)
                if topBorder {
                    block.setWidth(1, type: .absoluteValueType, for: .border, edge: .minY)
                    block.setBorderColor(border, for: .minY)
                }
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = MarkdownListText.lineSpacing(cellSize)
                paragraph.textBlocks = [block]
                let raw = cells.indices.contains(col) ? cells[col] : ""
                if !raw.isEmpty {
                    let parsed = InlineText.attributed(raw, size: cellSize, enableFileLinks: table.fileLinks)
                    appendRuns(of: parsed, to: result, paragraph: paragraph, size: cellSize,
                               weight: weight, foreground: foreground, monospacedDigits: !headerRow)
                }
                result.append(NSAttributedString(string: "\n", attributes: [
                    .paragraphStyle: paragraph,
                    .font: fallbackFont,
                    .foregroundColor: foreground,
                ]))
            }
            tableRow += 1
        }

        if let header = table.header {
            emitRow(header, headerRow: true, topBorder: table.startsWithSeparator)
        }
        for row in table.rows {
            emitRow(row, headerRow: false, topBorder: tableRow > 0 || table.startsWithSeparator)
        }
        return result
    }

    // Check the styled prefix before creating fonts, badges and paragraph styles.
    // A continuing link can change its label, and a second newline alters spacing.
    private func appendedText(_ value: AttributedString, after old: AttributedString) -> AttributedString? {
        guard !old.characters.isEmpty, old.runs.last?.link == nil, codeBlock || old.characters.last != "\n",
              let end = value.characters.index(value.startIndex, offsetBy: old.characters.count, limitedBy: value.endIndex),
              end < value.endIndex, value[..<end] == old else { return nil }
        return AttributedString(value[end...])
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView host: TextHost, context: Context) -> CGSize? {
        let nsView = host.text
        guard let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        if case let .table(table) = source {
            let tableWidth = max(1, table.totalWidth)
            if let cached = nsView.measurements[tableWidth] { return cached }
            let size = CGSize(width: tableWidth, height: .greatestFiniteMagnitude)
            if container.containerSize != size { container.containerSize = size }
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container).height
            let extra = layout.extraLineFragmentRect.height
            let measured = CGSize(width: tableWidth, height: ceil(max(0, used - extra)))
            if nsView.measurements.count >= 4 { nsView.measurements.removeAll(keepingCapacity: true) }
            nsView.measurements[tableWidth] = measured
            return measured
        }
        // A horizontal scroll view probes both ideal and maximum width. Keep
        // one text container width so those probes do not reflow every line.
        let width = format == .unwrappedCode ? .infinity : proposal.width ?? .infinity
        // During scrolling NSHostingView asks for the minimum size between
        // real layouts. Laying out at one point wraps almost every glyph onto
        // its own line and invalidates the visible text container.
        guard width > 0 else { return .zero }
        let resolved = width.isFinite ? width : .greatestFiniteMagnitude
        // A single placement can alternate between ideal and constrained
        // widths. Remember both until the text or its styling changes.
        func fitting(_ measured: CGSize) -> CGSize {
            guard format == .unwrappedCode, let width = proposal.width else { return measured }
            return CGSize(width: min(measured.width, max(0, width)), height: measured.height)
        }
        if let cached = nsView.measurements[resolved] { return fitting(cached) }
        let size = CGSize(width: resolved, height: .greatestFiniteMagnitude)
        // A speculative width must not leave the on-screen text rewrapped.
        // TextKit tracks the actual view when SwiftUI commits a resize.
        let displayedWidth = nsView.bounds.width
        defer {
            if container.widthTracksTextView, displayedWidth > 0, displayedWidth != resolved {
                container.containerSize = CGSize(width: displayedWidth, height: .greatestFiniteMagnitude)
            }
        }
        if container.containerSize != size { container.containerSize = size }
        layout.ensureLayout(for: container)
        let height = ceil(layout.usedRect(for: container).height)
        let measured: CGSize
        if format == .unwrappedCode {
            measured = CGSize(width: nsView.codeWidth.measure(layout, in: container), height: height)
        } else if bubble || !width.isFinite {
            // usedRect can span the entire container even for a two-character bubble.
            let glyphs = layout.glyphRange(for: container)
            let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
            measured = CGSize(width: min(width, ceil(bounds.width)), height: height)
        } else {
            measured = CGSize(width: width, height: height)
        }
        if nsView.measurements.count >= 4 { nsView.measurements.removeAll(keepingCapacity: true) }
        nsView.measurements[resolved] = measured
        return fitting(measured)
    }

    func attributedText() -> NSAttributedString {
        switch source {
        case let .list(list): return attributedList(list)
        case let .table(table): return attributedTable(table)
        case .formatted, .plainCode: return attributedText(source.attributed)
        }
    }

    private func attributedText(_ value: AttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = codeBlock ? 2 : size >= 14 ? 5 : 3
        if codeBlock { paragraph.alignment = .left }
        appendRuns(of: value, to: result, paragraph: paragraph, size: size, weight: weight,
                   foreground: NSColor(muted ? VeilTheme.secondaryText : (bubble ? VeilTheme.userBubbleText : VeilTheme.primaryText)))
        // Preserve both newlines on copy, with the same 10 pt gap as the block stack.
        let text = result.string
        for gap in codeBlock ? [] : text.ranges(of: "\n\n") {
            let spacer = NSMutableParagraphStyle()
            spacer.maximumLineHeight = 10 - paragraph.lineSpacing
            let index = NSRange(gap, in: text).location + 1
            result.addAttribute(.paragraphStyle, value: spacer, range: NSRange(location: index, length: 1))
        }
        return result
    }

    /// The styled runs of one paragraph: fonts, code chips, emphasis and link badges.
    private func appendRuns(of value: AttributedString, to result: NSMutableAttributedString, paragraph: NSParagraphStyle,
                            size: CGFloat, weight: Font.Weight, foreground: NSColor, monospacedDigits: Bool = false) {
        let baseWeight: NSFont.Weight = weight == .semibold ? .semibold : weight == .medium ? .medium : .regular
        var previousLink: URL?
        for run in value.runs {
            defer { previousLink = run.link }
            let intent = run.inlinePresentationIntent ?? []
            let bold = intent.contains(.stronglyEmphasized)
            let resolvedWeight: NSFont.Weight = bold ? .bold : baseWeight
            var font = monospacedDigits
                ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: resolvedWeight)
                : NSFont.systemFont(ofSize: size, weight: resolvedWeight)
            var attributes: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraph, .foregroundColor: foreground]
            if codeBlock {
                font = .monospacedSystemFont(ofSize: size, weight: .regular)
                if let color = run.foregroundColor { attributes[.foregroundColor] = NSColor(color) }
            } else if intent.contains(.code) {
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
                    let tip = ref.path + "\n" + VeilLabels.string("markdown.copy_path_hint")
                    attributes[.toolTip] = tip
                    if previousLink != link {
                        let icon = NSTextAttachment()
                        // Reserve the gap inside the attachment so copied paths contain no extra spaces.
                        let side = ceil(size + 2)
                        let gap = ceil(size * 0.36)
                        let canvas = NSSize(width: side + gap, height: side)
                        icon.image = FileBadgeCache.image(for: ref.path, side: side, canvas: canvas)
                        let capHeight = (attributes[.font] as? NSFont ?? font).capHeight
                        icon.bounds = CGRect(origin: CGPoint(x: 0, y: round((capHeight - side) / 2) + 1), size: canvas)
                        let prefix = NSMutableAttributedString(attachment: icon)
                        prefix.addAttributes([.link: link, .toolTip: tip, .paragraphStyle: paragraph],
                                             range: NSRange(location: 0, length: prefix.length))
                        result.append(prefix)
                    }
                }
            }
            result.append(NSAttributedString(string: display, attributes: attributes))
        }
    }
}

@MainActor private enum FileBadgeCache {
    private struct Key: Hashable {
        let token: String
        let side: CGFloat
        let width: CGFloat
    }

    private static var images: [Key: NSImage] = [:]

    static func image(for path: String, side: CGFloat, canvas: NSSize) -> NSImage {
        let name = (path as NSString).lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        let token = ext.isEmpty ? name : ".\(ext)"
        let key = Key(token: token, side: side, width: canvas.width)
        if let cached = images[key] { return cached }
        if images.count >= 256 { images.removeAll(keepingCapacity: true) }
        let badge = WorkspaceFileIcon.image(for: path)
        let padded = NSImage(size: canvas, flipped: false) { _ in
            badge.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        images[key] = padded
        return padded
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
    /// A newline can make the aggregate used rect span the whole container.
    /// Cache completed lines and remeasure the final line as glyphs arrive.
    fileprivate struct CodeWidth {
        private var lastLineStart = 0
        private var completed: CGFloat = 1

        mutating func measure(_ layout: NSLayoutManager, in container: NSTextContainer) -> CGFloat {
            let end = NSMaxRange(layout.glyphRange(for: container))
            if lastLineStart > end { self = .init() }
            let tail = NSRange(location: lastLineStart, length: end - lastLineStart)
            var widest = completed
            var nextStart = lastLineStart
            var prefix = completed
            layout.enumerateLineFragments(forGlyphRange: tail) { _, used, _, range, _ in
                nextStart = range.location
                prefix = widest
                widest = max(widest, used.maxX)
            }
            lastLineStart = nextStart
            completed = prefix
            return ceil(widest)
        }
    }

    fileprivate var codeWidth = CodeWidth()
    fileprivate var measurements: [CGFloat: CGSize] = [:]
    fileprivate var rendered: (source: SelectableMarkdown.Source, style: SelectableMarkdown.Style)? {
        didSet { measurements.removeAll(keepingCapacity: true) }
    }
    private var ownedStorage: NSTextStorage?
    fileprivate(set) var findRowID: String?
    fileprivate(set) var streamingReply: Namespace.ID?
    private(set) var isRestoringSelection = false
    private var highlightedQuery = ""
    private var backgrounds: [(range: NSRange, color: NSColor?)] = []
    private var firstMatch: NSRange?
    private var rescanStart = 0

    fileprivate func appendRenderedText(_ suffix: NSAttributedString, query: String) {
        guard let storage = textStorage else { return }
        if query != highlightedQuery || query.isEmpty {
            storage.append(suffix)
            highlight(query)
            return
        }
        // Preserve matches in the untouched prefix. Only the last match
        // and the text after it can be extended by the streamed suffix.
        storage.beginEditing()
        defer { storage.endEditing() }
        restoreBackgrounds(in: storage, from: rescanStart)
        storage.append(suffix)
        highlightMatches(in: storage, from: rescanStart)
    }

    /// Keep the original runs, selection and measurements when only the
    /// find query changes. TextKit and NSString both use UTF-16 offsets.
    fileprivate func highlight(_ query: String) {
        guard query != highlightedQuery, let storage = textStorage else { return }
        highlightedQuery = query
        rescanStart = 0
        guard !backgrounds.isEmpty || !query.isEmpty else { return }
        storage.beginEditing()
        defer { storage.endEditing() }
        restoreBackgrounds(in: storage, from: 0)
        highlightMatches(in: storage, from: 0)
    }

    private func restoreBackgrounds(in storage: NSTextStorage, from start: Int) {
        while let (range, color) = backgrounds.last, range.location >= start {
            if let color { storage.addAttribute(.backgroundColor, value: color, range: range) }
            else { storage.removeAttribute(.backgroundColor, range: range) }
            backgrounds.removeLast()
        }
        if backgrounds.isEmpty { firstMatch = nil }
    }

    private func highlightMatches(in storage: NSTextStorage, from offset: Int) {
        let needle = highlightedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, offset < storage.length else { return }
        let text = storage.string as NSString
        let locale = Locale.current.textSearchLocale
        let color = NSColor.systemOrange.withAlphaComponent(0.55)
        // A combining mark or a joiner may change the last grapheme.
        let lastCharacter = text.rangeOfComposedCharacterSequence(at: text.length - 1).location
        var start = offset
        while start < text.length {
            let remaining = NSRange(location: start, length: text.length - start)
            let match = text.range(of: needle, options: .caseInsensitive, range: remaining, locale: locale)
            guard match.location != NSNotFound, match.length > 0 else { break }
            if match.location <= lastCharacter { rescanStart = match.location }
            // A single hit may straddle several styled backgrounds.
            if firstMatch == nil { firstMatch = match }
            storage.enumerateAttribute(.backgroundColor, in: match) { previous, range, _ in
                backgrounds.append((range, previous as? NSColor))
            }
            storage.addAttribute(.backgroundColor, value: color, range: match)
            start = NSMaxRange(match)
        }
        // Even an unsuccessful single-line search can skip completed lines.
        if !needle.contains(where: \.isNewline) {
            let line = text.lineRange(for: NSRange(location: text.length, length: 0))
            rescanStart = max(rescanStart, line.location)
        }
    }

    fileprivate func resetHighlights() {
        findRowID = nil
        highlightedQuery = ""
        rescanStart = 0
        backgrounds.removeAll()
        firstMatch = nil
    }

    func firstHighlight(for query: String) -> CGRect? {
        guard highlightedQuery == query, let range = firstMatch,
              NSMaxRange(range) <= (textStorage?.length ?? 0), !bounds.isEmpty,
              let layoutManager, let textContainer else { return nil }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        return rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    var openLink: ((URL) -> Void)?
    private let hover = GitHubHover()
    private var tracking: NSTrackingArea?
    var tracksGitHub = false {
        didSet { if tracksGitHub != oldValue { updateTrackingAreas() } }
    }

    convenience init(tracksWidth: Bool = true) {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = tracksWidth
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        ownedStorage = storage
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
            // A correction may shorten the tail without touching a selection.
            // Compare through the last selected character, in TextKit offsets.
            let ranges = selectedRanges
            let selectedEnd = ranges.map { NSMaxRange($0.rangeValue) }.max() ?? 0
            let keepSelection = ranges.contains { $0.rangeValue.length > 0 }
                && selectedEnd <= min(end, rendered.length)
                && (rendered.string as NSString).compare((storage.string as NSString).substring(to: selectedEnd),
                                                         options: .literal, range: NSRange(location: 0, length: selectedEnd)) == .orderedSame
            // TextKit posts both the temporary collapse and the restored
            // range synchronously. Neither is a new selection by the reader.
            isRestoringSelection = keepSelection
            defer { isRestoringSelection = false }
            storage.setAttributedString(rendered)
            if keepSelection, selectedRanges != ranges { selectedRanges = ranges }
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
        let destination = url.isWebLink ? url.absoluteString : MarkdownFileLinks.parseURL(url)?.path
        if modifiers.contains(.option), let destination {
            pasteboard.clearContents()
            pasteboard.setString(destination, forType: .string)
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

/// Reuse a bounded number of empty TextKit stacks. Keep wrapped prose and
/// horizontally scrolling code separate: their container sizing differs.
@MainActor
enum MarkdownTextPool {
    private static var wrapped: [MarkdownTextView] = []
    private static var unwrapped: [MarkdownTextView] = []

    static func acquire(tracksWidth: Bool) -> MarkdownTextView? {
        tracksWidth ? wrapped.popLast() : unwrapped.popLast()
    }

    static func release(_ view: MarkdownTextView) {
        // A selection or a responder may still be serving a copy or drag.
        guard view.window?.firstResponder !== view,
              view.selectedRanges.allSatisfy({ $0.rangeValue.length == 0 }),
              let storage = view.textStorage, storage.length <= 8192,
              let tracks = view.textContainer?.widthTracksTextView,
              tracks ? wrapped.count < 16 : unwrapped.count < 4 else { return }
        if let clip = view.superview as? NSClipView { clip.documentView = nil }
        else { view.removeFromSuperview() }
        view.streamingReply = nil
        view.openLink = nil
        view.tracksGitHub = false
        view.rendered = nil
        view.resetHighlights()
        view.codeWidth = .init()
        view.setSelectedRange(NSRange(location: 0, length: 0))
        storage.setAttributedString(NSAttributedString())
        view.typingAttributes = [:]
        if tracks { wrapped.append(view) } else { unwrapped.append(view) }
    }

    static func clear() {
        wrapped.removeAll()
        unwrapped.removeAll()
    }
}
