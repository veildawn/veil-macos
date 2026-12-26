import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VeilUI

enum ComposerReplacement {
    case text(String)
    case thread(ComposerThreadRef)
}

/// The system text view, so input methods compose normally (§19.4). Return
/// sends; Shift- or Option-Return inserts a newline; Return that confirms an
/// input-method candidate never sends.
struct ComposerTextView: NSViewRepresentable {
    /// Three lines of 14 pt text (17 pt each) plus the vertical insets: the
    /// empty prompt box is never a single cramped line.
    static let minHeight: CGFloat = 3 * 17 + 8
    static let maxHeight: CGFloat = 200
    static let horizontalInset: CGFloat = 4

    @Environment(\.colorScheme) var colorScheme
    @Binding var text: String
    @Binding var threadRefs: [ComposerThreadRef]
    @Binding var resolvingReferences: Bool
    let commands: [String: TimelineCommand]
    let currentThread: String?
    let resolveReference: (String) async -> String?
    @Binding var height: CGFloat
    @Binding var focused: Bool
    @Binding var isComposing: Bool
    var enabled: Bool = true
    let emojiTarget: ComposerEmojiTarget
    let focusRequest: Int?
    var clickAcceptNonce: Int = 0
    let submit: () -> Void
    var submitBackground: (() -> Void)? = nil
    var pasteFiles: ([URL]) -> Void = { _ in }
    var pasteVideo: (Data, UTType) -> Void = { _, _ in }
    var pasteImage: (Data) -> Void = { _ in }
    var pasteLongText: (String) -> Void = { _ in }
    /// `@` / `/` completion (THR-04, THR-10): reports the active trigger & query
    /// while live, nil when it ends; keys the panel handles return true.
    var completionChanged: ((CompletionTrigger, String)?) -> Void = { _ in }
    var completionKey: (CompletionKey) -> Bool = { _ in false }
    var completionReplacement: () -> ComposerReplacement = { .text("") }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PastingTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let textView = scroll.documentView as! NSTextView
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 14)
        textView.textColor = .labelColor
        textView.isEditable = enabled
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: Self.horizontalInset, height: 4)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        context.coordinator.load(textView)
        emojiTarget.editor = textView
        context.coordinator.textView = textView
        (textView as? PastingTextView)?.paster = context.coordinator
        (textView as? PastingTextView)?.compositionChanged = { [weak coordinator = context.coordinator] active in
            coordinator?.parent.isComposing = active
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        if !textView.hasMarkedText(), height < Self.minHeight || (text.isEmpty && height != Self.minHeight) {
            coordinator.measure()
        }
        if textView.isEditable != enabled {
            if !enabled, let window = textView.window, window.firstResponder === textView {
                window.makeFirstResponder(nil)
            }
            textView.isEditable = enabled
        }
        if !textView.hasMarkedText(), coordinator.needsLoad {
            coordinator.load(textView)
            coordinator.measure()
            coordinator.updateCompletion()
        }
        if !textView.hasMarkedText() {
            (textView as? PastingTextView)?.highlightCommands(commands)
        }
        if coordinator.focusRequest != focusRequest {
            coordinator.focusRequest = focusRequest
            // Reactivation changes nil back to the current request, even on Back/Forward.
            if let focusRequest {
                Task { @MainActor in
                    guard coordinator.focusRequest == focusRequest, textView.isEditable else { return }
                    textView.window?.makeFirstResponder(textView)
                }
            }
        }
        if coordinator.clickAcceptNonce != clickAcceptNonce {
            coordinator.clickAcceptNonce = clickAcceptNonce
            Task { @MainActor in coordinator.acceptSelectedFromPanel() }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate, ComposerPaster {
        var parent: ComposerTextView
        weak var textView: NSTextView?
        var focusRequest: Int?
        var clickAcceptNonce = 0

        init(_ parent: ComposerTextView) {
            self.parent = parent
            super.init()
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undoCompleted), name: name, object: nil)
            }
        }

        // AppKit can restore attributed storage without a textDidChange notification.
        @objc private func undoCompleted(_ notification: Notification) {
            guard let view = textView, let manager = notification.object as? UndoManager,
                  manager === view.undoManager, !view.hasMarkedText() else { return }
            synchronize(view)
        }

        private var lastText = ""
        private var lastRefs: [ComposerThreadRef] = []
        private var lastScheme: ColorScheme?
        private var lookup: Task<Void, Never>?
        private var missing: Set<String> = []
        private var applyingReferences = false

        var needsLoad: Bool {
            lastText != parent.text || lastRefs != parent.threadRefs || lastScheme != parent.colorScheme
        }

        func load(_ view: NSTextView) {
            let selection = view.selectedRange()
            if lastText != parent.text { missing.removeAll() }
            lastText = parent.text
            lastRefs = parent.threadRefs
            lastScheme = parent.colorScheme
            let value = InlineThreadReference.editorText(lastText, refs: lastRefs, dark: lastScheme == .dark)
            view.textStorage?.setAttributedString(value)
            view.setSelectedRange(NSRange(location: min(selection.location, value.length), length: 0))
        }

        func focusChanged(_ focused: Bool) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.parent.focused = focused
                if !focused {
                    self.completionToken = nil
                    self.lastCompletion = nil
                    self.parent.completionChanged(nil)
                }
            }
        }

        func paste(files: [URL]) { parent.pasteFiles(files) }
        func paste(video: Data, type: UTType) { parent.pasteVideo(video, type) }
        func paste(image: Data) { parent.pasteImage(image) }
        func paste(longText: String) { parent.pasteLongText(longText) }
        func submitWithCommand() -> Bool {
            guard let submitBackground = parent.submitBackground else { return false }
            submitBackground()
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let textView, !applyingReferences else { return }
            synchronize(textView)
            resolveMentions(in: textView)
        }

        private func synchronize(_ textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            let contents = InlineThreadReference.contents(storage)
            lastText = contents.text
            lastRefs = contents.refs
            if parent.text != lastText { parent.text = lastText }
            if parent.threadRefs != lastRefs { parent.threadRefs = lastRefs }
            measure()
            updateCompletion()
        }

        private func resolveMentions(in view: NSTextView) {
            lookup?.cancel()
            let text = view.string
            let candidates = InlineThreadReference.candidates(in: text)
            missing.formIntersection(candidates.map(\.id))
            let matches = candidates.filter { $0.id != parent.currentThread && !missing.contains($0.id) }
            guard !matches.isEmpty, !view.hasMarkedText(), view.undoManager?.isUndoing != true else {
                if parent.resolvingReferences { parent.resolvingReferences = false }
                return
            }
            parent.resolvingReferences = true
            let thread = parent.currentThread
            lookup = Task { @MainActor [weak self, weak view] in
                guard let self else { return }
                defer { if !Task.isCancelled { parent.resolvingReferences = false } }
                var found: [String: String] = [:]
                for id in Set(matches.map(\.id)) {
                    guard !Task.isCancelled else { return }
                    found[id] = await parent.resolveReference(id)
                }
                guard !Task.isCancelled, let view, parent.currentThread == thread,
                      !view.hasMarkedText(), view.string == text else { return }
                missing.formUnion(matches.map(\.id).filter { found[$0] == nil })
                guard !found.isEmpty else { return }
                applyingReferences = true
                for match in matches.reversed() {
                    guard let title = found[match.id] else { continue }
                    insert(.init(id: match.id, title: title), at: match.range, in: view)
                }
                applyingReferences = false
                synchronize(view)
            }
        }

        private func insert(_ ref: ComposerThreadRef, at range: NSRange, in view: NSTextView) {
            let value = InlineThreadReference.attachment(ref, dark: parent.colorScheme == .dark)
            let selection = view.selectedRange()
            guard view.shouldChangeText(in: range, replacementString: value.string) else { return }
            view.textStorage?.replaceCharacters(in: range, with: value)
            func shifted(_ position: Int) -> Int {
                if position <= range.location { return position }
                return max(range.location + 1, position - range.length + 1)
            }
            let start = shifted(selection.location)
            view.setSelectedRange(NSRange(location: start, length: shifted(NSMaxRange(selection)) - start))
            view.typingAttributes = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor]
            view.didChangeText()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            updateCompletion()
        }

        /// The active completion range uses NSTextView's UTF-16 coordinates.
        private var completionToken: NSRange?

        func updateCompletion() {
            guard let textView else { return }
            let cursor = textView.selectedRange().location
            let string = textView.string as NSString
            let scanned = !textView.hasMarkedText() ? CompletionTokenScanner.scan(string: string, cursor: cursor) : nil
            completionToken = scanned?.token
            let next: (CompletionTrigger, String)? = scanned.map { ($0.trigger, $0.query) }
            let same = switch (next, lastCompletion) {
            case (.none, .none): true
            case let (.some(a), .some(b)): a.0 == b.0 && a.1 == b.1
            default: false
            }
            guard !same else { return }
            lastCompletion = next
            parent.completionChanged(next)
        }

        private var lastCompletion: (CompletionTrigger, String)?

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if completionToken != nil, !textView.hasMarkedText() {
                switch selector {
                case #selector(NSResponder.moveUp(_:)):
                    if parent.completionKey(.up) { return true }
                case #selector(NSResponder.moveDown(_:)):
                    if parent.completionKey(.down) { return true }
                case #selector(NSResponder.insertTab(_:)):
                    let replacement = parent.completionReplacement()
                    if parent.completionKey(.accept) { acceptCompletion(in: textView, replacement: replacement); return true }
                case #selector(NSResponder.cancelOperation(_:)):
                    if parent.completionKey(.cancel) { return true }
                case #selector(NSResponder.insertNewline(_:)):
                    let flags = NSApp.currentEvent?.modifierFlags ?? []
                    if !flags.contains(.shift), !flags.contains(.option) {
                        let replacement = parent.completionReplacement()
                        if parent.completionKey(.accept) {
                            acceptCompletion(in: textView, replacement: replacement)
                            return true
                        }
                    }
                default:
                    break
                }
            }
            guard selector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() else { return false }
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                parent.submit()
            }
            return true
        }

        /// Replace only the active token and preserve text after the caret.
        private func acceptCompletion(in textView: NSTextView, replacement: ComposerReplacement) {
            guard let token = completionToken, token.location + token.length <= (textView.string as NSString).length else { return }
            switch replacement {
            case let .thread(ref):
                insert(ref, at: token, in: textView)
            case let .text(replacement):
                if replacement.hasPrefix("/"), replacement.last?.isWhitespace != true {
                    lastCompletion = (.slash, String(replacement.dropFirst()))
                }
                textView.insertText(replacement, replacementRange: token)
            }
        }

        func acceptSelectedFromPanel() {
            guard let textView, completionToken != nil, !textView.hasMarkedText() else { return }
            let replacement = parent.completionReplacement()
            if parent.completionKey(.accept) {
                acceptCompletion(in: textView, replacement: replacement)
            }
        }

        /// Starts at three lines, grows to about eleven,
        /// then scrolls.
        func measure() {
            guard let textView else { return }
            let width = max(textView.bounds.width - 2 * textView.textContainerInset.width, 100)
            let value = NSMutableAttributedString(attributedString: textView.attributedString())
            if value.length == 0 || value.string.hasSuffix("\n") {
                value.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 14)]))
            }
            let bounds = value.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                            options: [.usesLineFragmentOrigin, .usesFontLeading])
            var contentHeight = bounds.height
            if let container = textView.textContainer, (textView as? PastingTextView)?.hasSkillIcons == true,
               let layout = textView.layoutManager {
                // Account for extra wraps caused by inline skill icons.
                layout.ensureLayout(for: container)
                contentHeight = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
            }
            let natural = ceil(contentHeight) + textView.textContainerInset.height * 2
            let next = min(max(natural, ComposerTextView.minHeight), ComposerTextView.maxHeight)
            guard abs(next - parent.height) > 0.5 else { return }
            Task { @MainActor [weak self] in self?.parent.height = next }
        }
    }
}

@MainActor protocol ComposerPaster: AnyObject {
    func focusChanged(_ focused: Bool)
    func measure()
    func paste(files: [URL])
    func paste(video: Data, type: UTType)
    func paste(image: Data)
    func paste(longText: String)
    func submitWithCommand() -> Bool
}

/// Pasted files and images become attachments, and so does text too long to
/// read in the prompt box (THR-04). Everything else pastes as usual.
final class PastingTextView: NSTextView {
    private struct Decoration: Equatable {
        let range: NSRange
        let icon: NSImage?
        var marker: NSRange { NSRange(location: range.location, length: 1) }
    }

    private var decorations: [Decoration] = []
    var hasSkillIcons: Bool { decorations.contains { $0.icon != nil } }
    private static let iconWidth: CGFloat = 17
    private static let iconSpace = iconWidth + 6
    private let commandColor = NSColor(VeilTheme.userCommand)

    func highlightCommands(_ commands: [String: TimelineCommand]) {
        guard !decorations.isEmpty || !commands.isEmpty, let layoutManager, let textStorage else { return }
        // Thread attachments occupy a single character here, unlike their serialized draft markers.
        let text = string
        let next = TimelineCommand.matches(text, in: commands).map { match in
            let range = NSRange(match.range, in: text)
            let icon = match.command.isSkill ? SkillArtwork.commandImage(String(match.token.dropFirst()), isSkill: true) : nil
            return Decoration(range: range, icon: icon)
        }
        let full = NSRange(location: 0, length: textStorage.length)
        // Reserve space on the marker itself, so the icon follows it across line breaks.
        // TextKit ignores temporary kerning. Reconcile storage after edits and undo,
        // without inserting placeholders into the draft, selection or clipboard.
        let markers = next.compactMap { $0.icon == nil ? nil : $0.marker }
        var existing: [NSRange] = []
        textStorage.enumerateAttribute(.kern, in: full) { value, range, _ in
            if value != nil { existing.append(range) }
        }
        let changed = existing != markers
        if changed {
            textStorage.beginEditing()
            textStorage.removeAttribute(.kern, range: full)
            for marker in markers { textStorage.addAttribute(.kern, value: Self.iconSpace, range: marker) }
            textStorage.endEditing()
        }
        if typingAttributes[.kern] != nil { typingAttributes.removeValue(forKey: .kern) }
        if !changed, next == decorations, next.allSatisfy({ item in
            var effective = NSRange()
            let color = layoutManager.temporaryAttribute(.foregroundColor, atCharacterIndex: NSMaxRange(item.range) - 1,
                                                         effectiveRange: &effective)
            let start = item.range.location + (item.icon == nil ? 0 : 1)
            return effective.location == start && NSMaxRange(effective) == NSMaxRange(item.range) && color as? NSColor == commandColor
        }) { return }
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        decorations = next
        for item in next {
            layoutManager.addTemporaryAttribute(.foregroundColor, value: commandColor, forCharacterRange: item.range)
            if item.icon != nil {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: item.marker)
            }
        }
        needsDisplay = true
        if changed { paster?.measure() }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard !decorations.isEmpty, let layoutManager, let textContainer, let textStorage else { return }
        let origin = textContainerOrigin
        for item in decorations where NSMaxRange(item.range) <= textStorage.length {
            let glyphs = layoutManager.glyphRange(forCharacterRange: item.range, actualCharacterRange: nil)
            var firstLine = true
            layoutManager.enumerateEnclosingRects(forGlyphRange: glyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: textContainer) { box, _ in
                let frame = box.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -1.5, dy: 0)
                self.commandColor.withAlphaComponent(0.11).setFill()
                NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6).fill()
                guard firstLine, let icon = item.icon else { return }
                firstLine = false
                let target = NSRect(x: frame.minX + 4, y: frame.midY - Self.iconWidth / 2,
                                    width: Self.iconWidth, height: Self.iconWidth)
                icon.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1,
                          respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
                let marker = (textStorage.string as NSString).substring(with: item.marker)
                let font = self.font ?? NSFont.systemFont(ofSize: 14)
                let baseline = layoutManager.location(forGlyphAt: glyphs.location).y
                marker.draw(at: NSPoint(x: origin.x + box.minX + Self.iconSpace,
                                        y: origin.y + box.minY + baseline - layoutManager.defaultBaselineOffset(for: font)),
                            withAttributes: [.font: font, .foregroundColor: self.commandColor])
            }
        }
    }

    private weak var paletteAnchor: NSView?
    private var paletteDeadline: TimeInterval = 0

    func showEmojiPalette(at anchor: NSView?) {
        // AppKit requests the insertion rect asynchronously after opening the palette.
        paletteAnchor = anchor
        paletteDeadline = ProcessInfo.processInfo.systemUptime + 0.5
        NSApp.orderFrontCharacterPalette(nil)
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let caret = super.firstRect(forCharacterRange: range, actualRange: actualRange)
        guard let anchor = paletteAnchor else { return caret }
        // Keep the anchor for repeated queries while the popover dismisses.
        guard ProcessInfo.processInfo.systemUptime < paletteDeadline,
              !hasMarkedText(), let window, anchor.window === window else { return caret }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        return NSRect(x: rect.midX, y: rect.minY, width: 0, height: rect.height)
    }

    static let longPasteCharacters = 4000
    static let longPasteLines = 80
    weak var paster: ComposerPaster?

    // Marked text can appear before textDidChange updates the draft.
    var compositionChanged: ((Bool) -> Void)?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        compositionChanged?(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        compositionChanged?(hasMarkedText())
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        compositionChanged?(hasMarkedText())
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           window?.firstResponder === self,
           !hasMarkedText(),
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            if (event.keyCode == 36 || event.keyCode == 76), paster?.submitWithCommand() == true {
                return true
            }
            // SwiftUI's plain-text Paste command can be disabled for image-only content.
            if isEditable, event.charactersIgnoringModifiers == "v",
               NSPasteboard.general.availableType(from: Self.videoTypes + Self.imageTypes + [.fileURL]) != nil {
                paste(nil)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        paster?.focusChanged(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        paster?.focusChanged(false)
        return true
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previousWidth = bounds.width
        super.setFrameSize(newSize)
        if bounds.width != previousWidth, !string.isEmpty { paster?.measure() }
    }

    private static let videoTypes: [NSPasteboard.PasteboardType] =
        [UTType.quickTimeMovie, .mpeg4Movie, .movie, .video].map { .init($0.identifier) }

    private static let imageTypes: [NSPasteboard.PasteboardType] =
        [UTType.png, .tiff, .jpeg, .heic, .webP, .gif].map { .init($0.identifier) }

    // AppKit validates Paste against this list before dispatching ⌘V to a plain-text view.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + [.fileURL] + Self.videoTypes + Self.imageTypes
    }

    override func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .string, let selected = textStorage?.attributedSubstring(from: selectedRange()),
           selected.string.contains("\u{fffc}") {
            let contents = InlineThreadReference.contents(selected)
            return board.setString(InlineThreadReference.clipboardText(contents.text, ids: contents.refs.map(\.id)), forType: type)
        }
        return super.writeSelection(to: board, type: type)
    }

    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        let board = NSPasteboard.general
        if let paster {
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                return paster.paste(files: urls)
            }
            // Photos can also advertise a still preview. Prefer the movie.
            for type in board.types ?? [] {
                guard let media = UTType(type.rawValue), media.conforms(to: .movie) || media.conforms(to: .video),
                      let data = board.data(forType: type), !data.isEmpty else { continue }
                return paster.paste(video: data, type: media)
            }
            for type in Self.imageTypes {
                guard let data = board.data(forType: type), !data.isEmpty else { continue }
                if type == .png { return paster.paste(image: data) }
                if let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) {
                    return paster.paste(image: png)
                }
            }
            if let text = board.string(forType: .string),
               text.count > Self.longPasteCharacters || text.split(whereSeparator: \.isNewline).count > Self.longPasteLines {
                return paster.paste(longText: text)
            }
        }
        super.paste(sender)
    }
}

/// Keep insertion local to the originating composer, including in split panes.
@MainActor final class ComposerEmojiTarget {
    weak var editor: NSTextView?
    weak var anchor: NSView?

    func choose(_ emoji: String?) {
        // Let the popover release focus before restoring the text responder.
        DispatchQueue.main.async { [weak editor, weak anchor] in
            guard let editor, editor.isEditable, let window = editor.window,
                  window.makeFirstResponder(editor) else { return }
            if let emoji {
                editor.insertText(emoji, replacementRange: NSRange(location: NSNotFound, length: 0))
            } else {
                (editor as? PastingTextView)?.showEmojiPalette(at: anchor)
            }
        }
    }
}

/// A geometry reference only. The SwiftUI button owns all interaction.
struct ComposerEmojiAnchor: NSViewRepresentable {
    let target: ComposerEmojiTarget

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        target.anchor = view
    }
}
