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

    func update(_ source: String?, ready: Value?, render: @escaping @Sendable (String) async -> Value) {
        guard let source else {
            cancel()
            result = nil
            return
        }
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
    /// Already parsed runs share the native view but have no plain source to enqueue.
    let source: String?
    let ready: Value?
    let render: @Sendable (String) async -> Value
    @ViewBuilder let content: (Value?) -> Content
    @State private var buffer = MarkdownRenderBuffer<Value>()

    var body: some View {
        content(ready ?? source.flatMap(buffer.display(for:)))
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
    @Environment(\.veilMarkdownMedia) private var media
    @Environment(\.veilDocumentAssets) private var document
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
        let ready = text.utf8.count < 24_576 ? cache.blocks(for: text) : cache.cachedBlocks(text)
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
        let segments = Self.displaySegments(blocks, media: media, document: document)
        return Group {
            if segments.count >= 48 {
                SearchableMarkdownStack(source: blocks, count: segments.count, spacing: 10) { query in
                    try segments.firstIndex { try $0.containsMatch(query) }
                } content: { index in
                    segmentView(segments[index])
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(segments.indices, id: \.self) { index in segmentView(segments[index]) }
                }
            }
        }
        .frame(maxWidth: bubble ? nil : .infinity, alignment: .leading)
    }

    @ViewBuilder private func segmentView(_ segment: ProseSegment) -> some View {
        if let text = selectableText(segment) {
            text.equatable()
                .padding(.top, segment.topPadding)
                .accessibilityAddTraits(segment.isHeading ? .isHeader : [])
        } else if case let .block(block) = segment {
            MarkdownBlockView(block: block, fontSize: effectiveFontSize, muted: muted).equatable()
        }
    }

    private static let maxRunBytes = 8192
    private static let maxItemBytes = 4096
    private static let maxRunItems = 64

    // Keep the same text storage when a streamed heading, paragraph or short
    // list grows into a mixed run. Media and long lists need their own layout.
    private func selectableText(_ segment: ProseSegment) -> InlineText? {
        switch segment {
        case let .prose(text):
            InlineText(text, size: effectiveFontSize, muted: muted)
        case let .mixed(blocks):
            InlineText(blocks: blocks, size: effectiveFontSize, muted: muted)
        case let .block(.paragraph(text)) where MarkdownMedia.rendersAsText(text, media: media, document: document):
            InlineText(text, size: effectiveFontSize, muted: muted)
        case let .block(.heading(level, text)) where text.utf8.count < Self.maxItemBytes
                && MarkdownMedia.rendersAsText(text, media: media, document: document):
            InlineText(blocks: [.heading(level, text)], size: effectiveFontSize, muted: muted)
        case let .block(.list(items)) where !items.isEmpty && items.count <= Self.maxRunItems
                && items.reduce(0, { $0 + $1.text.utf8.count }) < Self.maxRunBytes
                && items.allSatisfy({ MarkdownListView.canMerge($0, media: media, document: document) }):
            InlineText(blocks: [.list(items)], size: effectiveFontSize, muted: muted)
        case .block:
            nil
        }
    }

    enum ProseSegment: Sendable {
        case prose(String)
        case mixed([MarkdownListText.Block])
        case block(MarkdownBlock)

        var isHeading: Bool {
            if case .block(.heading) = self { return true }
            return false
        }

        // TextKit ignores paragraphSpacingBefore on the very first line.
        var topPadding: CGFloat {
            switch self {
            case let .block(.heading(level, _)):
                return MarkdownListText.headingPadding(level)
            case let .mixed(blocks):
                guard case let .heading(level, _) = blocks.first else { return 0 }
                return MarkdownListText.headingPadding(level)
            default:
                return 0
            }
        }
    }

    /// Share a text view across adjacent text blocks, leaving media and
    /// large blocks on their own rendering paths.
    static func displaySegments(_ blocks: [MarkdownBlock], media: MarkdownMediaContext?,
                                document: MarkdownDocumentAssets?) -> [ProseSegment] {
        guard blocks.count > 1 else { return blocks.map(ProseSegment.block) }
        var segments: [ProseSegment] = []
        var run: [MarkdownListText.Block] = []
        var bytes = 0
        var itemCount = 0
        var hasHeadingOrLink = false
        func pureText(_ source: String, limit: Int) -> Bool {
            guard source.utf8.count < limit else { return false }
            if !source.contains("](") && !source.contains("![") { return true }
            return MarkdownMedia.rendersAsText(source, media: media, document: document)
        }
        func flush() {
            if run.count == 1 {
                switch run[0] {
                case let .heading(level, text): segments.append(.block(.heading(level: level, text: text)))
                case let .paragraph(text): segments.append(.block(.paragraph(text)))
                case let .list(items): segments.append(.block(.list(items)))
                }
            } else if itemCount > 0 || hasHeadingOrLink || bytes >= 4096 {
                segments.append(.mixed(run))
            } else if !run.isEmpty {
                let paragraphs = run.compactMap { block -> String? in
                    guard case let .paragraph(text) = block else { return nil }
                    return text
                }
                segments.append(.prose(paragraphs.joined(separator: "\n\n")))
            }
            run.removeAll(keepingCapacity: true)
            bytes = 0
            itemCount = 0
            hasHeadingOrLink = false
        }
        for block in blocks {
            let part: MarkdownListText.Block
            let length: Int
            let count: Int
            var addsHeadingOrLink = false
            switch block {
            case let .heading(level, text) where pureText(text, limit: maxItemBytes):
                part = .heading(level, text)
                length = text.utf8.count
                count = 1
                addsHeadingOrLink = true
            case let .paragraph(text) where pureText(text, limit: maxItemBytes):
                part = .paragraph(text)
                length = text.utf8.count
                count = 0
                if text.contains("](") { addsHeadingOrLink = true }
            case let .list(items) where !items.isEmpty && items.count <= maxRunItems
                    && items.allSatisfy({ pureText($0.text, limit: maxItemBytes) }):
                part = .list(items)
                length = items.reduce(0) { $0 + $1.text.utf8.count }
                count = items.count
            default:
                flush()
                segments.append(.block(block))
                continue
            }
            if bytes + length >= maxRunBytes || itemCount + count > maxRunItems { flush() }
            run.append(part)
            bytes += length + 2
            itemCount += count
            if addsHeadingOrLink { hasHeadingOrLink = true }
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
    var lazyThreshold = 48
    @ViewBuilder let content: () -> Content

    var body: some View {
        if count >= lazyThreshold {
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
            .padding(.top, MarkdownListText.headingPadding(level))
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
            MarkdownListView(items: items, checklist: isChecklist, fontSize: fontSize, muted: muted)
        case let .quote(blocks):
            if let callout = MarkdownCallout(blocks) {
                MarkdownCalloutView(callout: callout, size: fontSize, muted: muted)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5).fill(VeilTheme.tick).frame(width: 3)
                    SearchableMarkdownStack(blocks: blocks, spacing: 8) { block in
                        MarkdownBlockView(block: block, fontSize: fontSize, muted: muted).equatable()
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
                if url.scheme == MarkdownFileLinks.scheme {
                    if let ref = MarkdownFileLinks.parseURL(url) { action?(ref) }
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
    private enum Source: Equatable, Sendable {
        case text(String)
        case blocks([MarkdownListText.Block])

        var text: String? {
            guard case let .text(value) = self else { return nil }
            return value
        }
    }
    private let source: Source
    let size: CGFloat
    let weight: Font.Weight
    let muted: Bool

    public init(_ text: String, size: CGFloat, weight: Font.Weight = .regular, muted: Bool = false) {
        source = .text(text)
        self.size = size
        self.weight = weight
        self.muted = muted
    }

    fileprivate init(blocks: [MarkdownListText.Block], size: CGFloat, muted: Bool) {
        source = .blocks(blocks)
        self.size = size
        weight = .regular
        self.muted = muted
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source && lhs.size == rhs.size && lhs.weight == rhs.weight && lhs.muted == rhs.muted
    }

    public var body: some View {
        let links = openFileLink != nil
        let ready = source.text.flatMap { text in
            text.utf8.count < 4096
                ? Self.attributed(text, size: size, enableFileLinks: links)
                : MarkdownRenderingCache.shared.inline(text, size: size, enableFileLinks: links)
        }
        DeferredMarkdown(source: source.text, ready: ready, render: { [size] source in
            await MarkdownRenderWorker.renderInline(source, size: size, links: links)
        }) { rendered in
            if let text = content(rendered) {
                text
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .id(InlineStyle(size: size, fileLinks: links))
        .interceptMarkdownFileLinks(openFileLink, webURL: openWebURL)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: bubble ? nil : .infinity, alignment: .leading)
    }

    private func content(_ rendered: AttributedString?) -> SelectableMarkdown? {
        switch source {
        case let .blocks(blocks):
            let list = MarkdownListText(blocks: blocks, size: size, muted: muted, fileLinks: openFileLink != nil)
            return SelectableMarkdown(list: list, bubble: bubble)
        case let .text(text):
            guard let value = rendered ?? (reasoningDetail ? AttributedString(String(text.suffix(2048))) : nil) else { return nil }
            return SelectableMarkdown(value: value, size: size, weight: weight, muted: muted, bubble: bubble)
        }
    }

    private struct InlineStyle: Hashable {
        let size: CGFloat
        let fileLinks: Bool
    }

    nonisolated static func containsInlineSyntax(_ text: String) -> Bool {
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
                if enableFileLinks, link.scheme == nil || link.isFileURL || link.scheme == MarkdownFileLinks.scheme {
                    attributed[run.range].link = MarkdownFileLinks.localReference(link).flatMap(MarkdownFileLinks.url)
                    if attributed[run.range].link == nil { continue }
                }
                attributed[run.range].foregroundColor = VeilTheme.link
            }
        }
        cache.storeInline(attributed, source: text, size: size, enableFileLinks: enableFileLinks)
        return attributed
    }
}
