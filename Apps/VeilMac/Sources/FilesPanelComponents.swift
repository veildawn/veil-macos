import AppKit
import UniformTypeIdentifiers
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct FileBrowserToolbar: View {
    @Binding var query: String
    let workspace: String
    let browserRoot: String
    let loadingList: Bool
    let browse: (String) -> Void
    let openFile: (String) -> Void
    let refresh: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            if browserRoot.isEmpty {
                searchField
            } else {
                InspectorButton(icon: .back, help: "inspector.files.workspace") {
                    browse("")
                }
                Text(verbatim: (browserRoot as NSString).lastPathComponent)
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(Text(verbatim: browserRoot))
            }
            InspectorButton(icon: .folder, help: "inspector.files.open") {
                chooseFileOrFolder()
            }
            if loadingList { ProgressView().controlSize(.mini) }
            InspectorButton(icon: .refresh, help: "inspector.files.refresh") {
                refresh()
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            InspectorGlyph(.search, size: 14)
                .foregroundStyle(VeilTheme.secondaryText)
            TextField("inspector.files.search", text: $query)
                .onSubmit {
                    if query.hasPrefix("/") || query.hasPrefix("~/") || query.hasPrefix("../") {
                        openFile(query)
                    }
                }
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    InspectorGlyph(.close, size: 13)
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                .buttonStyle(.plain)
                .help(Text("inspector.files.search.clear"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(VeilTheme.primaryText.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
    }

    private func chooseFileOrFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        let directory = browserRoot.isEmpty ? workspace : browserRoot
        if !directory.isEmpty {
            let base = URL(fileURLWithPath: workspace, isDirectory: true)
            panel.directoryURL = URL(fileURLWithPath: directory, isDirectory: true, relativeTo: base)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if url.hasDirectoryPath {
            browse(url.path)
        } else {
            openFile(url.path)
        }
    }
}

struct TreeEntryRow: View {
    let entry: VPFileEntry
    let depth: Int
    let expanded: Bool
    let loadingChildren: Bool
    let selected: Bool
    let onActivate: () -> Void
    let onEdit: () -> Void
    let onCopyPath: () -> Void

    var body: some View {
        Button(action: onActivate) {
            HStack(spacing: 6) {
                if entry.isDirectory {
                    InspectorGlyph(expanded ? .down : .forward)
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .frame(width: 11)
                    InspectorGlyph(.folder)
                        .foregroundStyle(VeilTheme.accent)
                        .frame(width: 15)
                } else {
                    Spacer().frame(width: 11)
                    WorkspaceFileIcon(entry.path).frame(width: 15, height: 17)
                }

                Text(verbatim: entry.name)
                    .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                if loadingChildren {
                    ProgressView().controlSize(.mini)
                }
            }
            .padding(.leading, CGFloat(6 + depth * 14))
            .padding(.trailing, 10)
            .frame(minHeight: 29)
            .background(selected ? VeilTheme.link.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .help(Text(verbatim: entry.path))
        .contextMenu {
            if !entry.isDirectory, !entry.path.hasPrefix("/"), FileReaderKind(entry.path) != .media, !WorkspaceImageKind.isRasterImagePath(entry.path) {
                Button("inspector.files.edit", action: onEdit)
            }
            Button("inspector.files.copy_path", action: onCopyPath)
        }
    }
}

struct SearchFileRow: View {
    let path: String
    let selected: Bool
    let onSelect: () -> Void
    let onEdit: () -> Void
    let onCopyPath: () -> Void

    private var name: String { (path as NSString).lastPathComponent }
    private var directory: String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent == "." ? "" : parent
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                WorkspaceFileIcon(path).frame(width: 17, height: 17)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: name)
                        .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1).truncationMode(.middle)
                    if !directory.isEmpty {
                        Text(verbatim: directory)
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 6)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6.5)
            .background(selected ? VeilTheme.link.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .help(Text(verbatim: path))
        .contextMenu {
            if FileReaderKind(path) != .media, !WorkspaceImageKind.isRasterImagePath(path) {
                Button("inspector.files.edit", action: onEdit)
            }
            Button("inspector.files.copy_path", action: onCopyPath)
        }
    }
}

/// Native AppKit monospaced text editor for lightweight file inspection and editing.
private final class LineRuler: NSRulerView {
    // No wrapping in the file editor. Count only the visible lines when drawing.
    private var starts = [0]
    func updateLines() {
        starts = [0]
        guard let text = clientView as? NSTextView else { return }
        let source = text.string as NSString
        var offset = 0
        while offset < source.length {
            offset = NSMaxRange(source.lineRange(for: NSRange(location: offset, length: 0)))
            starts.append(offset)
        }
        needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let text = clientView as? NSTextView, let layoutManager = text.layoutManager,
              let textContainer = text.textContainer else { return }
        // AppKit may return glyphs outside the dirty rect (including whole
        // preceding lines). Limit drawing to the clip view's vertical span,
        // not its x coordinates: horizontal scrolling must not move the ruler.
        guard let clip = scrollView?.contentView else { return }
        let viewport = convert(clip.bounds, from: clip)
        let band = NSRect(x: bounds.minX, y: viewport.minY, width: bounds.width, height: viewport.height)
        let dirty = bounds.intersection(rect).intersection(band)
        guard !dirty.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: dirty).addClip()
        // The system ruler can be translucent over horizontally scrolled text.
        NSColor(VeilTheme.background).setFill()
        dirty.fill()

        let origin = text.textContainerOrigin
        let lines = text.convert(dirty, from: self)
        let query = NSRect(x: 0, y: lines.minY - origin.y, width: max(1, text.bounds.width), height: lines.height)
        let range = layoutManager.glyphRange(forBoundingRect: query, in: textContainer)
        let right = bounds.maxX - 5
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        layoutManager.enumerateLineFragments(forGlyphRange: range) { [starts] fragment, _, _, glyphs, _ in
            let line = self.convert(fragment.offsetBy(dx: origin.x, dy: origin.y), from: text)
            guard line.maxY > dirty.minY, line.minY < dirty.maxY else { return }
            let index = layoutManager.characterIndexForGlyph(at: glyphs.location)
            var low = 0, high = starts.count
            while low < high {
                let mid = (low + high) / 2
                if starts[mid] <= index { low = mid + 1 } else { high = mid }
            }
            let label = String(low) as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: right - size.width, y: (line.midY - size.height / 2).rounded()), withAttributes: attributes)
        }
    }
}

/// On macOS the ruler overlays the clip view and its left inset is set
/// during layout. Origin zero can put the first characters behind the ruler.
private final class FileEditorScrollView: NSScrollView {
    private var aligned = false

    override func layout() {
        super.layout()
        let clip = contentView
        guard !aligned, clip.bounds.width > 0, clip.contentInsets.left > 0 else { return }
        aligned = true
        clip.scroll(to: NSPoint(x: -clip.contentInsets.left, y: clip.bounds.minY))
        reflectScrolledClipView(clip)
    }
}

struct LightweightCodeTextView: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool
    let focusToken: Int
    let targetLine: ClosedRange<Int>?
    let language: String
    var comment: ((UInt32, String) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = FileEditorScrollView()
        scrollView.clipsToBounds = true
        scrollView.contentView.clipsToBounds = true
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.textColor = .textColor
        textView.insertionPointColor = .textColor
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 5, height: 10)
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.string = text
        textView.isSelectable = true
        textView.isEditable = isEditable

        if isEditable, focusToken > 0 {
            context.coordinator.lastFocusToken = focusToken
            scheduleFocus(for: textView)
        }

        scrollView.documentView = textView
        let ruler = LineRuler(scrollView: scrollView, orientation: .verticalRuler)
        ruler.clipsToBounds = true
        ruler.clientView = textView
        ruler.ruleThickness = 38
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.isSelectable = true
        textView.isEditable = isEditable
        // Never overwrite while IME composition is active (I18N-07).
        if !textView.hasMarkedText(), textView.string != text {
            let selectedRange = textView.selectedRange()
            textView.string = text
            let maxLocation = (text as NSString).length
            let clamped = NSRange(
                location: min(selectedRange.location, maxLocation),
                length: min(selectedRange.length, max(0, maxLocation - min(selectedRange.location, maxLocation)))
            )
            textView.setSelectedRange(clamped)
        }
        let coordinator = context.coordinator
        if coordinator.rendered != text || coordinator.editable != isEditable {
            (scrollView.verticalRulerView as? LineRuler)?.updateLines()
            coordinator.rendered = text
            coordinator.editable = isEditable
            coordinator.lastLine = nil
            if let manager = textView.layoutManager {
                let range = NSRange(location: 0, length: (text as NSString).length)
                manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
                manager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
                if !isEditable && text.utf8.count <= 40_000 {
                    var offset = 0
                    let styled = CodeHighlighter.highlight(text, language: language)
                    for run in styled.runs {
                        let length = String(styled[run.range].characters).utf16.count
                        if let color = run.foregroundColor {
                            manager.addTemporaryAttribute(.foregroundColor, value: NSColor(color),
                                                          forCharacterRange: NSRange(location: offset, length: length))
                        }
                        offset += length
                    }
                }
            }
        }
        if !isEditable, targetLine != coordinator.lastLine {
            coordinator.lastLine = targetLine
            let content = text as NSString
            let all = NSRange(location: 0, length: content.length)
            textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            if let targetLine, targetLine.lowerBound > 0 {
                var start = 0
                var line = 1
                while line < targetLine.lowerBound, start < content.length {
                    start = NSMaxRange(content.lineRange(for: NSRange(location: start, length: 0)))
                    line += 1
                }
                let first = content.lineRange(for: NSRange(location: start, length: 0))
                var end = NSMaxRange(first)
                while line < targetLine.upperBound, end < content.length {
                    end = NSMaxRange(content.lineRange(for: NSRange(location: end, length: 0)))
                    line += 1
                }
                let range = NSRange(location: start, length: end - start)
                textView.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.18),
                                                             forCharacterRange: range)
                DispatchQueue.main.async { [weak textView] in
                    guard let textView, NSMaxRange(range) <= (textView.string as NSString).length else { return }
                    textView.scrollRangeToVisible(first)
                }
            }
        }
        if focusToken != context.coordinator.lastFocusToken {
            context.coordinator.lastFocusToken = focusToken
            if isEditable {
                scheduleFocus(for: textView)
            }
        }
    }

    private func scheduleFocus(for textView: NSTextView) {
        DispatchQueue.main.async { [weak textView] in
            guard let textView, textView.isEditable else { return }
            textView.window?.makeFirstResponder(textView)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: LightweightCodeTextView
        var lastFocusToken = 0
        var rendered = ""
        var editable = false
        var lastLine: ClosedRange<Int>?

        init(_ parent: LightweightCodeTextView) {
            self.parent = parent
        }

        private var line: FileCommentSelection?

        func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            guard parent.comment != nil, !textView.hasMarkedText() else { return menu }
            let selected = textView.selectedRange()
            let range = NSLocationInRange(charIndex, selected) ? selected : NSRange(location: charIndex, length: 0)
            guard let selection = FileCommentSelection(text: textView.string, range: range) else { return menu }
            line = selection
            let item = NSMenuItem(title: String(localized: "review.comment.file"), action: #selector(addComment), keyEquivalent: "")
            item.target = self
            menu.insertItem(.separator(), at: 0)
            menu.insertItem(item, at: 0)
            return menu
        }

        @MainActor @objc private func addComment() {
            if let line { parent.comment?(line.number, line.snippet) }
            line = nil
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if !textView.hasMarkedText() {
                parent.text = textView.string
            }
        }
    }
}

struct FilesPanelConflictBanner: View {
    let savingFile: Bool
    let onReload: () -> Void
    let onOverwrite: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.warning)
            Text("inspector.files.conflict.message")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("inspector.files.conflict.reload", action: onReload)
                .buttonStyle(SecondaryCapsuleStyle())
            Button("inspector.files.conflict.overwrite", action: onOverwrite)
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(savingFile)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(VeilTheme.warning.opacity(0.10))
    }
}

struct FilesPanelFooter: View {
    let file: VPFileReadResponse
    let draftContent: String
    let isEffectivelyEditing: Bool
    let savingFile: Bool
    let savedBadge: Bool
    let fileFailure: VPVeilError?
    let conflictError: Bool

    var body: some View {
        let lineCount = draftContent.isEmpty ? 0 : draftContent.split(separator: "\n", omittingEmptySubsequences: false).count
        let byteCount = Int64(draftContent.utf8.count)
        let formattedSize = ByteCountFormatter.string(
            fromByteCount: file.isBinary || file.tooLarge ? Int64(file.sizeBytes) : byteCount,
            countStyle: .file
        )

        HStack(spacing: 10) {
            if !file.isBinary && !file.tooLarge {
                Text("inspector.files.footer.lines \(lineCount)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Text(verbatim: formattedSize)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(VeilTheme.secondaryText)
            if file.isBinaryPropertyList {
                Text("inspector.files.binary.plist")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(VeilTheme.tertiaryText)
                Text("inspector.files.read_only")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(VeilTheme.secondaryText.opacity(0.12), in: Capsule())
            } else if !file.isBinary && !file.tooLarge {
                Text("inspector.files.encoding.utf8")
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            if !file.isBinary && !file.tooLarge {
                if file.readOnly {
                    Text("inspector.files.read_only")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(VeilTheme.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(VeilTheme.warning.opacity(0.12), in: Capsule())
                } else if isEffectivelyEditing {
                    Text("inspector.files.editing")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(VeilTheme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(VeilTheme.accent.opacity(0.12), in: Capsule())
                } else {
                    Text("inspector.files.read_only")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(VeilTheme.secondaryText.opacity(0.12), in: Capsule())
                        .help(Text("inspector.files.read_only.hint"))
                }
            }
            Spacer(minLength: 0)
            if savingFile {
                ProgressView().controlSize(.mini)
            } else if savedBadge {
                Text("inspector.files.saved")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(VeilTheme.added)
            } else if let fileFailure, conflictError {
                Text(verbatim: ErrorText.describe(fileFailure))
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.danger)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

/// Files whose default "open" action executes code — `.command` in Terminal or
/// application bundles — must never launch from a file reference: the user
/// clicked to view, not to run. Reveal those in Finder instead (THR-04).
enum SafeExternalOpen {
    static func open(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if executesOnOpen(path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Non-file URLs (mailto:, ssh:, …) open as usual; `file:` links — which
    /// terminal output can mint without any approval — get the execution guard.
    static func open(_ url: URL) {
        if url.isFileURL {
            open(url.path)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Empirically (macOS 27): `.command` and extension-less executables run in
    /// Terminal, app bundles launch, but `.sh`/`.py` open as text — so neither
    /// the extension nor shellScript conformance alone is a safe discriminator.
    /// The system type identifier catches extension-less `public.unix-executable`
    /// files that a purely extension-based lookup would miss entirely.
    private static func executesOnOpen(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        if let identifier = try? url.resourceValues(forKeys: [.typeIdentifierKey]).typeIdentifier,
           let type = UTType(identifier) {
            if type.conforms(to: .application) || type.conforms(to: .unixExecutable) {
                return true
            }
            if type.identifier == "com.apple.terminal.shell-script" {
                return true
            }
        }
        let ext = (path as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        if type.conforms(to: .application) { return true }
        return type.identifier == "com.apple.terminal.shell-script"
    }
}
