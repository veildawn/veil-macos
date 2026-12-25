import SwiftUI
import AppKit

final class MarkdownRenderingCache {
    private final class Blocks: NSObject {
        let value: [MarkdownBlock]
        init(_ value: [MarkdownBlock]) { self.value = value }
    }

    private final class Attributed: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private struct StreamState {
        var guardPrefixUTF8Count: Int
        var reparseUTF8Offset: Int
        var stableCount: Int
        var lastSource: String
        var lastSourceUTF8Count: Int
        var lastBlocks: [MarkdownBlock]
    }

    @MainActor static let shared = MarkdownRenderingCache()
    private static let streamStateLimit = 16
    private let streamCostLimit: Int
    private let blocks = NSCache<NSString, Blocks>()
    private let inline = NSCache<NSString, Attributed>()
    private let highlights = NSCache<NSString, Attributed>()
    private var streamStates: [StreamState] = []

    init(streamCostLimit: Int = 4 << 20) {
        self.streamCostLimit = streamCostLimit
        blocks.countLimit = 1024
        blocks.totalCostLimit = 8 * 1024 * 1024
        inline.countLimit = 8192
        inline.totalCostLimit = 16 * 1024 * 1024
        highlights.countLimit = 512
        highlights.totalCostLimit = 8 * 1024 * 1024
    }

    var streamCost: Int {
        streamStates.reduce(0) { $0 + $1.lastSourceUTF8Count + $1.lastBlocks.count * 128 }
    }

    private func remember(_ state: StreamState) {
        guard state.lastSourceUTF8Count + state.lastBlocks.count * 128 <= streamCostLimit else { return }
        streamStates.insert(state, at: 0)
        while streamStates.count > Self.streamStateLimit || streamCost > streamCostLimit {
            streamStates.removeLast()
        }
    }

    func clear() {
        streamStates.removeAll()
        blocks.removeAllObjects()
        inline.removeAllObjects()
        highlights.removeAllObjects()
    }

    // A stream only needs the first prefixCount bytes of its previous
    // source. Avoid allocating a second copy of that prefix on every append.
    static func utf8StartsWith(_ source: String, sourceCount: Int, prefix: String, prefixCount: Int) -> Bool {
        guard sourceCount >= prefixCount else { return false }
        guard prefixCount > 0 else { return true }
        if let matched = source.utf8.withContiguousStorageIfAvailable({ srcBuf -> Bool? in
            prefix.utf8.withContiguousStorageIfAvailable { preBuf in
                guard srcBuf.count >= prefixCount, preBuf.count >= prefixCount else { return false }
                return memcmp(srcBuf.baseAddress!, preBuf.baseAddress!, prefixCount) == 0
            }
        }), let result = matched {
            return result
        }
        var contiguousSource = source
        contiguousSource.makeContiguousUTF8()
        var contiguousPrefix = prefix
        contiguousPrefix.makeContiguousUTF8()
        return contiguousSource.utf8.withContiguousStorageIfAvailable { srcBuf in
            contiguousPrefix.utf8.withContiguousStorageIfAvailable { preBuf in
                guard srcBuf.count >= prefixCount, preBuf.count >= prefixCount else { return false }
                return memcmp(srcBuf.baseAddress!, preBuf.baseAddress!, prefixCount) == 0
            } ?? false
        } ?? false
    }

    private static func sliceUTF8(_ source: String, from startOffset: Int, to endOffset: Int? = nil) -> String {
        if let sliced = source.utf8.withContiguousStorageIfAvailable({ buf -> String in
            let upper = endOffset ?? buf.count
            return String(decoding: buf[startOffset..<upper], as: UTF8.self)
        }) {
            return sliced
        }
        var contiguous = source
        contiguous.makeContiguousUTF8()
        return contiguous.utf8.withContiguousStorageIfAvailable { buf in
            let upper = endOffset ?? buf.count
            return String(decoding: buf[startOffset..<upper], as: UTF8.self)
        } ?? source
    }

    // Only completed immutable results cross from the worker to the main actor.
    // Streaming parse state stays on its original executor.
    func cachedBlocks(_ source: String) -> [MarkdownBlock]? {
        blocks.object(forKey: source as NSString)?.value
    }

    func storeBlocks(_ value: [MarkdownBlock], source: String) {
        blocks.setObject(Blocks(value), forKey: source as NSString, cost: source.utf8.count)
    }

    func blocks(for rawSource: String) -> [MarkdownBlock] {
        var source = rawSource
        source.makeContiguousUTF8()
        let sourceCount = source.utf8.count
        if let exactIndex = streamStates.firstIndex(where: {
            $0.lastSourceUTF8Count == sourceCount
                && Self.utf8StartsWith(source, sourceCount: sourceCount, prefix: $0.lastSource, prefixCount: sourceCount)
        }) {
            let hit = streamStates.remove(at: exactIndex)
            streamStates.insert(hit, at: 0)
            return hit.lastBlocks
        }

        var bestIndex: Int?
        var bestPrefixBytes = 0
        for (index, state) in streamStates.enumerated() {
            let prefixCount = state.guardPrefixUTF8Count
            if prefixCount > bestPrefixBytes,
               Self.utf8StartsWith(source, sourceCount: sourceCount, prefix: state.lastSource, prefixCount: prefixCount) {
                bestIndex = index
                bestPrefixBytes = prefixCount
            }
        }

        if let bestIndex {
            var state = streamStates.remove(at: bestIndex)
            let tailSource = Self.sliceUTF8(source, from: state.reparseUTF8Offset)
            let tail = MarkdownParser.parseTopLevel(tailSource)
            let combined = Array(state.lastBlocks.prefix(state.stableCount)) + tail.blocks
            if tail.blocks.count >= 3 {
                let keepCount = tail.blocks.count - 2
                state.stableCount += keepCount
                let rebaseDelta = tailSource.utf8.distance(from: tailSource.utf8.startIndex, to: tail.startIndices[keepCount])
                let guardDelta = tailSource.utf8.distance(from: tailSource.utf8.startIndex, to: tail.startIndices[tail.blocks.count - 1])
                let newGuardCount = state.reparseUTF8Offset + guardDelta
                state.reparseUTF8Offset += rebaseDelta
                state.guardPrefixUTF8Count = newGuardCount
            }
            state.lastSource = source
            state.lastSourceUTF8Count = sourceCount
            state.lastBlocks = combined
            remember(state)
            return combined
        }

        let key = source as NSString
        if let cached = blocks.object(forKey: key) { return cached.value }

        let parsed = MarkdownParser.parseTopLevel(source)
        blocks.setObject(Blocks(parsed.blocks), forKey: key, cost: sourceCount)
        if parsed.blocks.count >= 3, sourceCount >= 512 {
            let count = parsed.blocks.count
            let reparseOffset = source.utf8.distance(from: source.utf8.startIndex, to: parsed.startIndices[count - 2])
            let guardCount = source.utf8.distance(from: source.utf8.startIndex, to: parsed.startIndices[count - 1])
            let entry = StreamState(
                guardPrefixUTF8Count: guardCount,
                reparseUTF8Offset: reparseOffset,
                stableCount: count - 2,
                lastSource: source,
                lastSourceUTF8Count: sourceCount,
                lastBlocks: parsed.blocks
            )
            remember(entry)
        }
        return parsed.blocks
    }

    func inline(_ source: String, size: CGFloat, enableFileLinks: Bool) -> AttributedString? {
        inline.object(forKey: Self.inlineKey(source, size, enableFileLinks))?.value
    }

    func storeInline(_ value: AttributedString, source: String, size: CGFloat, enableFileLinks: Bool) {
        inline.setObject(Attributed(value), forKey: Self.inlineKey(source, size, enableFileLinks), cost: source.utf8.count)
    }

    func highlight(_ code: String, language: String?) -> AttributedString? {
        highlights.object(forKey: Self.highlightKey(code, language))?.value
    }

    func storeHighlight(_ value: AttributedString, code: String, language: String?) {
        highlights.setObject(Attributed(value), forKey: Self.highlightKey(code, language), cost: code.utf8.count)
    }

    private static func inlineKey(_ source: String, _ size: CGFloat, _ enableFileLinks: Bool) -> NSString {
        "\(size)\u{0}\(enableFileLinks ? 1 : 0)\u{0}\(source)" as NSString
    }

    private static func highlightKey(_ code: String, _ language: String?) -> NSString {
        "\(language ?? "")\u{0}\(code)" as NSString
    }
}

/// Keep the mutable incremental cache isolated from the short, synchronous
/// path. A long paragraph cannot hold a lock needed by the main actor.
actor MarkdownRenderWorker {
    static let shared = MarkdownRenderWorker()
    private let cache = MarkdownRenderingCache()

    func clear() { cache.clear() }

    @MainActor static func renderBlocks(_ text: String) async -> [MarkdownBlock] {
        let value = await shared.blocks(text)
        if !Task.isCancelled { MarkdownRenderingCache.shared.storeBlocks(value, source: text) }
        return value
    }

    @MainActor static func renderInline(_ text: String, size: CGFloat, links: Bool) async -> AttributedString {
        let value = await shared.inline(text, size: size, fileLinks: links)
        if !Task.isCancelled {
            MarkdownRenderingCache.shared.storeInline(value, source: text, size: size, enableFileLinks: links)
        }
        return value
    }

    func blocks(_ source: String) -> [MarkdownBlock] {
        guard !Task.isCancelled else { return [] }
        return cache.blocks(for: source)
    }

    func inline(_ source: String, size: CGFloat, fileLinks: Bool) -> AttributedString {
        guard !Task.isCancelled else { return AttributedString() }
        return InlineText.render(source, size: size, enableFileLinks: fileLinks, cache: cache)
    }
}

/// Keep one render in flight and only the latest queued revision. Short and
/// cached inputs seed the same buffer, so crossing a size limit preserves the
/// visible prefix and the identity of its selectable text view.
@MainActor @Observable
final class MarkdownRenderBuffer<Value: Sendable> {
    private var result: (source: String, value: Value)?
    @ObservationIgnored private var pending: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    func display(for source: String) -> Value? {
        guard let result,
              MarkdownRenderingCache.utf8StartsWith(source, sourceCount: source.utf8.count,
                                                     prefix: result.source, prefixCount: result.source.utf8.count) else { return nil }
        return result.value
    }

    func update(_ source: String, ready: Value?, render: @escaping @Sendable (String) async -> Value) {
        if let ready {
            cancel()
            result = (source, ready)
            return
        }
        if result?.source == source {
            cancel()
            return
        }
        pending = source
        guard task == nil else { return }
        task = Task {
            while let text = pending {
                pending = nil
                let value = await render(text)
                guard !Task.isCancelled else { return }
                // A replacement or truncation must never show an obsolete revision.
                if let pending, !pending.hasPrefix(text) { continue }
                result = (text, value)
            }
            task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        pending = nil
    }
}

private struct DeferredMarkdown<Value: Sendable, Content: View>: View {
    let source: String
    let ready: Value?
    let render: @Sendable (String) async -> Value
    @ViewBuilder let content: (Value?) -> Content
    @State private var buffer = MarkdownRenderBuffer<Value>()

    var body: some View {
        content(ready ?? buffer.display(for: source))
            .onAppear { buffer.update(source, ready: ready, render: render) }
            .onChange(of: source) { buffer.update(source, ready: ready, render: render) }
            .onDisappear { buffer.cancel() }
    }
}

extension EnvironmentValues {
    /// Short messages should occupy their natural width inside a trailing bubble.
    @Entry var veilBubbleMarkdown = false
}

/// Agent-authored Markdown. Text is shown, never executed (SEC-06); links open
/// only when clicked.
public struct MarkdownView: View, Equatable {
    @Environment(\.veilBubbleMarkdown) private var bubble
    @Environment(\.reasoningDetail) private var reasoningDetail
    @Environment(\.veilFontScale) private var fontScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let text: String
    let fontSize: CGFloat
    let muted: Bool

    public init(_ text: String, fontSize: CGFloat = 14, muted: Bool = false) {
        self.text = text
        self.fontSize = fontSize
        self.muted = muted
    }

    /// Let the initial history layout measure the latest replies with their
    /// parsed blocks. Very large documents still use the deferred renderer.
    public static func prepareHistoryText(_ text: String) async {
        guard !Task.isCancelled, (2048...16_384).contains(text.utf8.count),
              MarkdownRenderingCache.shared.cachedBlocks(text) == nil else { return }
        _ = await MarkdownRenderWorker.renderBlocks(text)
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.fontSize == rhs.fontSize && lhs.muted == rhs.muted
    }

    private var effectiveFontSize: CGFloat {
        fontSize * fontScale * VeilDynamicType.multiplier(for: dynamicTypeSize)
    }

    public var body: some View {
        let cache = MarkdownRenderingCache.shared
        let ready = text.utf8.count < 2048 ? cache.blocks(for: text) : cache.cachedBlocks(text)
        DeferredMarkdown(source: text, ready: ready, render: { await MarkdownRenderWorker.renderBlocks($0) }) { blocks in
            if let blocks {
                rendered(blocks)
            } else if reasoningDetail {
                SelectableMarkdown(value: AttributedString(String(text.suffix(2048))), size: effectiveFontSize,
                                   weight: .regular, muted: muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView { Text("markdown.rendering", bundle: .module) }
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func rendered(_ blocks: [MarkdownBlock]) -> some View {
        let segments = Self.proseSegments(blocks)
        return MarkdownStack(count: segments.count, spacing: 10) {
            ForEach(segments.indices, id: \.self) { index in
                switch segments[index] {
                case let .prose(prose):
                    InlineText(prose, size: effectiveFontSize, muted: muted).equatable()
                case let .block(block):
                    MarkdownBlockView(block: block, fontSize: effectiveFontSize, muted: muted)
                        .equatable()
                }
            }
        }
        .frame(maxWidth: bubble ? nil : .infinity, alignment: .leading)
    }

    enum ProseSegment {
        case prose(String)
        case block(MarkdownBlock)
    }

    /// Every run of text is an AppKit text view to build, lay out and measure,
    /// and a lazy timeline mounts whole messages while the reader scrolls.
    /// Adjacent paragraphs share one view, which keeps short replies in a
    /// single selection and renders the same 10 pt gap between the lines.
    /// Media previews and embeds are all written as Markdown links, and long
    /// runs still stream through the deferred renderer.
    static func proseSegments(_ blocks: [MarkdownBlock]) -> [ProseSegment] {
        var segments: [ProseSegment] = []
        var run: [String] = []
        func flush() {
            defer { run.removeAll() }
            guard run.count > 1 else {
                segments.append(contentsOf: run.map { .block(.paragraph($0)) })
                return
            }
            let joined = run.joined(separator: "\n\n")
            guard joined.utf8.count < 1024, !joined.contains("](") else {
                segments.append(contentsOf: run.map { .block(.paragraph($0)) })
                return
            }
            segments.append(.prose(joined))
        }
        for block in blocks {
            if case let .paragraph(paragraph) = block {
                run.append(paragraph)
            } else {
                flush()
                segments.append(.block(block))
            }
        }
        flush()
        return segments
    }
}

/// A single assistant row can contain hundreds of native text views. Keep
/// small groups fully measured and give large groups one lazy child per index.
struct MarkdownStack<Content: View>: View {
    let count: Int
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        if count >= 48 {
            LazyVStack(alignment: .leading, spacing: spacing, content: content)
        } else {
            VStack(alignment: .leading, spacing: spacing, content: content)
        }
    }
}

public struct MarkdownBlockView: View, Equatable {
    public init(block: MarkdownBlock, fontSize: CGFloat, muted: Bool, isChecklist: Bool = false) {
        self.isChecklist = isChecklist
        self.block = block
        self.fontSize = fontSize
        self.muted = muted
    }
    let block: MarkdownBlock
    let isChecklist: Bool
    let fontSize: CGFloat
    let muted: Bool
    @Environment(\.veilDocumentOpenURL) private var documentOpenURL

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isChecklist == rhs.isChecklist && lhs.block == rhs.block && lhs.fontSize == rhs.fontSize && lhs.muted == rhs.muted
    }

    public var body: some View {
        switch block {
        case let .heading(level, text):
            MarkdownMediaContent(source: text) { segment in
                InlineText(segment, size: level == 1 ? fontSize + 6 : level == 2 ? fontSize + 4 : fontSize + 1, weight: .semibold, muted: muted)
                    .equatable()
            }
            .padding(.top, level <= 2 ? 4 : 2)
            .accessibilityAddTraits(.isHeader)
        case let .paragraph(text):
            MarkdownMediaContent(source: text) { segment in
                InlineText(segment, size: fontSize, muted: muted).equatable()
            }
        case let .code(language, code):
            if let language, ["mermaid", "latex", "tex", "math", "html", "svg"].contains(language.lowercased()),
               code.utf8.count < 32_768,
               documentOpenURL == nil || !["html", "svg"].contains(language.lowercased()) {
                DiagramBlock(language: language, code: code)
            } else {
                CodeBlockView(language: language, code: code)
            }
        case let .list(items):
            MarkdownStack(count: items.count, spacing: isChecklist ? 7 : 9) {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    let step = isChecklist ? MarkdownStep(item) : nil
                    let size = step == nil ? fontSize : fontSize - 1
                    HStack(alignment: .top, spacing: 8) {
                        if let step {
                            Image(systemName: step.symbol)
                                .font(.system(size: size))
                                .foregroundStyle(step == .active || step == .done ? Color.teal : VeilTheme.tertiaryText)
                                .frame(width: size + 2, height: ceil(size * 1.35))
                        } else {
                            marker(item).frame(height: ceil(size * 1.35))
                        }
                        MarkdownMediaContent(source: step?.title(item.text) ?? item.text) { segment in
                            InlineText(segment, size: size, weight: step == .active ? .medium : .regular,
                                       muted: muted || step == .done || step == .skipped).equatable()
                        }
                    }
                    .padding(.leading, CGFloat(item.depth) * 18)
                }
            }
        case let .quote(blocks):
            if let callout = MarkdownCallout(blocks) {
                MarkdownCalloutView(callout: callout, size: fontSize, muted: muted)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5).fill(VeilTheme.tick).frame(width: 3)
                    MarkdownStack(count: blocks.count, spacing: 8) {
                        ForEach(blocks.indices, id: \.self) { index in
                            MarkdownBlockView(block: blocks[index], fontSize: fontSize, muted: muted)
                                .equatable()
                        }
                    }
                    .foregroundStyle(VeilTheme.secondaryText)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        case .rule:
            Rectangle().fill(VeilTheme.separator).frame(height: 1).padding(.vertical, 4)
        case let .table(header, rows):
            TableBlockView(header: header, rows: rows, fontSize: fontSize, muted: muted)
        }
    }

    @ViewBuilder private func marker(_ item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: fontSize - 1))
                .foregroundStyle(checked ? VeilTheme.accent : VeilTheme.secondaryText)
        } else if item.isOrdered {
            Text(verbatim: item.marker)
                .font(.system(size: fontSize).monospacedDigit())
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(minWidth: 16, alignment: .trailing)
        } else {
            Text(verbatim: item.depth == 0 ? "•" : "◦")
                .font(.system(size: fontSize))
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(minWidth: 10, alignment: .center)
        }
    }
}

extension View {
    func interceptMarkdownFileLinks(_ action: MarkdownFileLinkAction?, webURL: MarkdownWebLinkAction? = nil) -> some View {
        modifier(MarkdownLinkRouter(action: action, webURL: webURL))
    }
}

private struct MarkdownLinkRouter: ViewModifier {
    let action: MarkdownFileLinkAction?
    let webURL: MarkdownWebLinkAction?
    @Environment(\.veilDocumentOpenURL) private var documentOpenURL

    func body(content: Content) -> some View {
        if let documentOpenURL {
            content.environment(\.openURL, documentOpenURL)
        } else if action != nil || webURL != nil {
            content.environment(\.openURL, OpenURLAction { url in
                if let action, let ref = MarkdownFileLinks.parseURL(url) {
                    action(ref)
                    return .handled
                }
                if let webURL, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                   webURL(url) {
                    return .handled
                }
                // `file:` links must never reach `.systemAction`: opening an
                // executable that way runs it outside any approval flow. Route
                // them through the same file-link handler as `veil-file` refs;
                // where no handler exists the click is simply inert.
                if url.scheme?.lowercased() == "file" {
                    if let action, let ref = MarkdownFileLinks.localReference(url) {
                        action(ref)
                    }
                    return .handled
                }
                return .systemAction
            })
        } else {
            content
        }
    }
}

/// Inline Markdown (emphasis, code, links) with code spans drawn as chips.
public struct InlineText: View, Equatable {
    @Environment(\.veilBubbleMarkdown) private var bubble
    @Environment(\.reasoningDetail) private var reasoningDetail
    @Environment(\.veilOpenFileLink) private var openFileLink
    @Environment(\.veilOpenWebURL) private var openWebURL
    let text: String
    let size: CGFloat
    let weight: Font.Weight
    let muted: Bool

    public init(_ text: String, size: CGFloat, weight: Font.Weight = .regular, muted: Bool = false) {
        self.text = text
        self.size = size
        self.weight = weight
        self.muted = muted
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.size == rhs.size && lhs.weight == rhs.weight && lhs.muted == rhs.muted
    }

    public var body: some View {
        let links = openFileLink != nil
        let ready = text.utf8.count < 1024
            ? Self.attributed(text, size: size, enableFileLinks: links)
            : MarkdownRenderingCache.shared.inline(text, size: size, enableFileLinks: links)
        DeferredMarkdown(source: text, ready: ready, render: { [size] source in
            await MarkdownRenderWorker.renderInline(source, size: size, links: links)
        }) { rendered in
            if let rendered {
                content(rendered)
            } else if reasoningDetail {
                content(AttributedString(String(text.suffix(2048))))
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .id(InlineStyle(size: size, fileLinks: links))
        .interceptMarkdownFileLinks(openFileLink, webURL: openWebURL)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: bubble ? nil : .infinity, alignment: .leading)
    }

    private func content(_ value: AttributedString) -> some View {
        SelectableMarkdown(value: value, size: size, weight: weight, muted: muted, bubble: bubble)
    }

    private struct InlineStyle: Hashable {
        let size: CGFloat
        let fileLinks: Bool
    }

    nonisolated private static func containsInlineSyntax(_ text: String) -> Bool {
        for byte in text.utf8 {
            switch byte {
            case 0x60, 0x2A, 0x5F, 0x5B, 0x21, 0x7E, 0x3C, 0x5C, 0x26, 0x3A:
                return true
            default:
                continue
            }
        }
        return false
    }

    public static func attributed(_ text: String, size: CGFloat, enableFileLinks: Bool = false) -> AttributedString {
        render(text, size: size, enableFileLinks: enableFileLinks, cache: .shared)
    }

    // CommonMark can leave paired delimiters beside CJK punctuation.
    // Work backwards on the parsed runs to retain nested link and code styles.
    private nonisolated static func repairStrongEmphasis(_ value: inout AttributedString) {
        let source = String(value.characters)
        guard source.contains("**") else { return }
        let pairs = #/\*\*([^*\n]+?)\*\*(?!\*)/#
        for m in source.matches(of: pairs).reversed() {
            guard m.1.contains(where: { $0.isLetter || $0.isNumber }),
                  let range = Range(m.range, in: value),
                  let body = Range(m.1.startIndex..<m.1.endIndex, in: value),
                  value[range].runs.first?.inlinePresentationIntent?.contains(.code) != true,
                  value[range].runs.last?.inlinePresentationIntent?.contains(.code) != true else { continue }
            var replacement = AttributedString(value[body])
            for run in replacement.runs {
                replacement[run.range].inlinePresentationIntent = (run.inlinePresentationIntent ?? InlinePresentationIntent()).union(.stronglyEmphasized)
            }
            value.replaceSubrange(range, with: replacement)
        }
    }

    nonisolated static func render(_ text: String, size: CGFloat, enableFileLinks: Bool,
                                   cache: MarkdownRenderingCache) -> AttributedString {
        if let cached = cache.inline(text, size: size, enableFileLinks: enableFileLinks) {
            return cached
        }
        // Inline markup cannot span Markdown paragraph boundaries.
        if text.contains("\n\n") {
            var joined = AttributedString()
            for (index, paragraph) in text.components(separatedBy: "\n\n").enumerated() {
                if index > 0 { joined.append(AttributedString("\n\n")) }
                joined.append(render(paragraph, size: size, enableFileLinks: enableFileLinks, cache: cache))
            }
            cache.storeInline(joined, source: text, size: size, enableFileLinks: enableFileLinks)
            return joined
        }
        guard containsInlineSyntax(text) else {
            let plain = AttributedString(text)
            cache.storeInline(plain, source: text, size: size, enableFileLinks: enableFileLinks)
            return plain
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard var attributed = try? AttributedString(markdown: GitHubLink.normalize(text), options: options) else {
            let plain = AttributedString(text)
            cache.storeInline(plain, source: text, size: size, enableFileLinks: enableFileLinks)
            return plain
        }
        if text.contains("**"), !text.contains("\\*") {
            repairStrongEmphasis(&attributed)
        }
        if enableFileLinks, text.contains("<ref_file") {
            attributed = MarkdownFileLinks.renderReferences(attributed)
        }
        if text.localizedCaseInsensitiveContains("github.com/") {
            GitHubLink.detect(in: &attributed)
        }
        for run in attributed.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                attributed[run.range].font = .system(size: size - 1, design: .monospaced)
                attributed[run.range].backgroundColor = VeilTheme.inlineCode
                if enableFileLinks, run.link == nil {
                    let raw = String(attributed[run.range].characters)
                    if let ref = MarkdownFileLinks.parseCandidate(raw),
                       let url = MarkdownFileLinks.url(for: ref) {
                        attributed[run.range].link = url
                        attributed[run.range].foregroundColor = VeilTheme.link
                    }
                }
            }
            if let link = run.link {
                // A Markdown view with no inspector (e.g. release notes) must
                // not hand a file URL to the system's default application.
                if !enableFileLinks && (link.isFileURL || link.scheme == MarkdownFileLinks.scheme) {
                    attributed[run.range].link = nil
                    continue
                }
                if enableFileLinks, let ref = MarkdownFileLinks.localReference(link) {
                    attributed[run.range].link = MarkdownFileLinks.url(for: ref)
                }
                attributed[run.range].foregroundColor = VeilTheme.link
            }
        }
        cache.storeInline(attributed, source: text, size: size, enableFileLinks: enableFileLinks)
        return attributed
    }
}

/// All rows share one set of tracks. Each row starts with a decoration
/// (the header fill or a separator), so it spans even wrapped/empty cells.
struct MarkdownTableLayout: Layout {
    let columns: Int
    let viewport: CGFloat
    let fontSize: CGFloat

    /// Short labels keep their natural width. Longer columns wrap before
    /// scrolling; only scroll if wrapping any further would hurt readability.
    static func widths(ideal: [CGFloat], viewport: CGFloat, fontSize: CGFloat) -> [CGFloat] {
        guard !ideal.isEmpty, viewport > 0 else { return ideal }
        let minimum = ideal.map { min($0, 12 * fontSize + 24, viewport) }
        let floorWidth = minimum.reduce(0, +)
        guard viewport > floorWidth else { return minimum }
        let idealWidth = ideal.reduce(0, +)
        let extra = max(0, viewport - idealWidth)
        let fraction = idealWidth > floorWidth ? min(1, (viewport - floorWidth) / (idealWidth - floorWidth)) : 0
        var edge: CGFloat = 0
        return ideal.indices.map { index in
            let previous = edge.rounded()
            edge += minimum[index] + (ideal[index] - minimum[index]) * fraction + extra / CGFloat(ideal.count)
            return (index == ideal.count - 1 ? viewport : edge.rounded()) - previous
        }
    }

    struct Cache {
        var ideal: [CGFloat]
        var widths: [CGFloat] = []
        var heights: [CGFloat] = []
    }

    func makeCache(subviews: Subviews) -> Cache {
        var ideal = Array(repeating: CGFloat(56), count: columns)
        for i in subviews.indices {
            let column = i % (columns + 1) - 1
            guard column >= 0 else { continue }
            // The proposal caps ideal width without clipping unbroken text.
            let size = subviews[i].sizeThatFits(.init(width: 344, height: nil))
            ideal[column] = max(ideal[column], min(344, ceil(size.width)))
        }
        return Cache(ideal: ideal)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard columns > 0, subviews.count.isMultiple(of: columns + 1) else { return .zero }
        if cache.ideal.count != columns { cache = makeCache(subviews: subviews) }
        let widths = Self.widths(ideal: cache.ideal, viewport: viewport, fontSize: fontSize)
        cache.widths = widths
        cache.heights = stride(from: 0, to: subviews.count, by: columns + 1).map { start in
            widths.indices.reduce(CGFloat.zero) { height, column in
                let size = subviews[start + column + 1].sizeThatFits(.init(width: widths[column], height: nil))
                return max(height, ceil(size.height))
            }
        }
        return CGSize(width: widths.reduce(0, +), height: cache.heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard cache.heights.count * (columns + 1) == subviews.count else { return }
        var y = bounds.minY
        for (row, height) in cache.heights.enumerated() {
            let start = row * (columns + 1)
            var x = bounds.minX
            subviews[start].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                  proposal: .init(width: bounds.width, height: row == 0 ? height : 1))
            for (column, width) in cache.widths.enumerated() {
                subviews[start + column + 1].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                                   proposal: .init(width: width, height: nil))
                x += width
            }
            y += height
        }
    }
}

struct TableBlockView: View {
    @Environment(\.veilOpenFileLink) private var openFileLink
    @Environment(\.veilOpenWebURL) private var openWebURL
    let header: [String]
    let rows: [[String]]
    let fontSize: CGFloat
    let muted: Bool

    @State private var contentWidth: CGFloat = 0
    @State private var viewportWidth: CGFloat = 0

    static func overflows(content: CGFloat, viewport: CGFloat) -> Bool {
        viewport > 0 && content > viewport + 1
    }

    private enum EdgeID { case start, end }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                if Self.overflows(content: contentWidth, viewport: viewportWidth) {
                    HStack(spacing: 8) {
                        Label { Text("markdown.scroll", bundle: .module) } icon: { Image(systemName: "arrow.left.and.right") }
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button { proxy.scrollTo(EdgeID.start, anchor: .leading) } label: { Image(systemName: "chevron.left.to.line") }
                            .accessibilityLabel(Text("markdown.first", bundle: .module))
                        Button { proxy.scrollTo(EdgeID.end, anchor: .trailing) } label: { Image(systemName: "chevron.right.to.line") }
                            .accessibilityLabel(Text("markdown.last", bundle: .module))
                    }
                    .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 6).fixedSize(horizontal: false, vertical: true)
                }
                table
                    .foregroundStyle(muted ? VeilTheme.secondaryText : VeilTheme.primaryText)
                    .tint(VeilTheme.link)
                    .interceptMarkdownFileLinks(openFileLink, webURL: openWebURL)
                    .textSelection(.enabled)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(VeilTheme.separator).frame(height: 1)
        }
    }

    private func tableCell(_ text: String, weight: Font.Weight) -> some View {
        MarkdownMediaContent(source: text) { segment in
            MarkdownFileLinks.decoratedText(InlineText.attributed(segment, size: fontSize - 1, enableFileLinks: openFileLink != nil), size: fontSize)
                .font(.system(size: fontSize - 1, weight: weight))
                .lineLimit(nil)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 7).padding(.vertical, 8)
    }

    // Measuring every cell twice on every new row stalls the timeline.
    // For a long table, sample a stable prefix and wrap later cells to those tracks.
    private var sampledWidths: [CGFloat] {
        let font = NSFont.systemFont(ofSize: fontSize - 1)
        let samples = [header] + rows.prefix(8)
        let ideal = header.indices.map { column in
            samples.reduce(CGFloat(56)) { width, row in
                guard row.indices.contains(column), width < 344 else { return width }
                let sample = String(row[column].prefix(64)) as NSString
                return max(width, min(344, ceil(sample.size(withAttributes: [.font: font]).width) + 18))
            }
        }
        return MarkdownTableLayout.widths(ideal: ideal, viewport: max(0, viewportWidth - 2), fontSize: fontSize - 1)
    }

    private func longTable(widths: [CGFloat]) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(header.indices, id: \.self) { column in
                    tableCell(header[column], weight: .semibold).frame(width: widths[column], alignment: .leading)
                }
            }
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                HStack(alignment: .top, spacing: 0) {
                    ForEach(header.indices, id: \.self) { column in
                        tableCell(row.indices.contains(column) ? row[column] : "", weight: .regular)
                            .monospacedDigit()
                            .frame(width: widths[column], alignment: .leading)
                    }
                }
                .overlay(alignment: .top) { Rectangle().fill(VeilTheme.separator).frame(height: 1) }
            }
        }
        .frame(width: widths.reduce(0, +))
    }

    private var measuredTable: some View {
        MarkdownTableLayout(columns: header.count, viewport: max(0, viewportWidth - 2), fontSize: fontSize - 1) {
            Rectangle().fill(Color.clear)
            ForEach(header.indices, id: \.self) { column in
                tableCell(header[column], weight: .semibold)
            }
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                Rectangle().fill(VeilTheme.separator)
                ForEach(header.indices, id: \.self) { column in
                    tableCell(row.indices.contains(column) ? row[column] : "", weight: .regular)
                        .monospacedDigit()
                }
            }
        }
    }

    @ViewBuilder private var table: some View {
        // A nested horizontal scroll view hides the timeline's vertical
        // viewport from LazyVStack. Only introduce it for overflowing tables.
        let widths = rows.count >= 64 ? sampledWidths : []
        if !widths.isEmpty, viewportWidth == 0 || widths.reduce(0, +) <= viewportWidth {
            longTable(widths: widths)
                .frame(minWidth: 0, maxWidth: .infinity)
                .onAppear { contentWidth = 0 }
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    Color.clear.frame(width: 1, height: 1).id(EdgeID.start)
                    measuredTable
                    Color.clear.frame(width: 1, height: 1).id(EdgeID.end)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
            }
            .scrollIndicators(.visible, axes: .horizontal)
        }
    }
}
