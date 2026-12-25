import SwiftUI

/// Only local conversations opt in. Other Markdown (including release notes)
/// must never cause reads from the user's filesystem.
public struct MarkdownMediaContext: Sendable, Equatable {
    public let workspaceRoot: String?
    let blobRoot: URL?
    public init(workspaceRoot: String?, blobRoot: URL? = nil) {
        self.workspaceRoot = workspaceRoot
        self.blobRoot = blobRoot
    }
}

private struct MediaContextKey: EnvironmentKey {
    static let defaultValue: MarkdownMediaContext? = nil
}

public extension EnvironmentValues {
    var veilMarkdownMedia: MarkdownMediaContext? {
        get { self[MediaContextKey.self] }
        set { self[MediaContextKey.self] = newValue }
    }
}

enum MarkdownMedia: Equatable {
    enum Kind: Equatable {
        case image, video, audio, document

        init?(_ url: URL) {
            switch url.pathExtension.lowercased() {
            case "png", "jpg", "jpeg", "jpe", "jfif", "gif", "webp", "bmp", "tif", "tiff",
                 "heic", "heif", "avif", "ico", "icns": self = .image
            case "mov", "mp4", "m4v", "webm", "mkv", "avi", "mpg", "mpeg": self = .video
            case "mp3", "m4a", "wav", "aac", "aiff", "aif", "flac", "caf", "ogg", "opus": self = .audio
            case "pdf", "svg", "doc", "docx", "rtf", "pages", "xls", "xlsx", "numbers",
                 "ppt", "pptx", "key": self = .document
            default: return nil
            }
        }
    }

    case text(String)
    case local(URL, Kind, String)
    case remote(RemoteMarkdownImage)

    // Consume escapes and code spans first. Accept balanced parentheses in
    // paths and spaces in screenshot names, including nonstandard bare spaces.
    private static let pattern = try! NSRegularExpression(
        pattern: #"\\.|(`++)[\s\S]*?\1|(?<!!)(!?)\[((?:\\.|[^\[\]\\\r\n])*)\]\(((?:\\.|[^()\\\r\n]|\([^()\r\n]*\))*)\)"#
    )
    private static let title = try! NSRegularExpression(pattern: #"\s+(?:"[^"]*"|'[^']*')$"#)

    static func parts(_ text: String, context: MarkdownMediaContext?) -> [MarkdownMedia] {
        guard text.contains("](") else { return [.text(text)] }
        var result: [MarkdownMedia] = []
        var start = text.startIndex
        var mixed = false

        func appendText(_ range: Range<String.Index>) {
            let segment = text[range].trimmingCharacters(in: .whitespaces)
            let content = segment.trimmingCharacters(in: .newlines)
            guard !content.isEmpty else { return }
            if range.lowerBound != text.startIndex && segment.first?.isNewline != true { mixed = true }
            if range.upperBound != text.endIndex && segment.last?.isNewline != true { mixed = true }
            result.append(.text(content))
        }

        pattern.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, _ in
            guard let match, let full = Range(match.range, in: text),
                  let bang = Range(match.range(at: 2), in: text),
                  let label = Range(match.range(at: 3), in: text),
                  let target = Range(match.range(at: 4), in: text) else { return }
            let alt = text[label].trimmingCharacters(in: .whitespaces)
            let raw = destination(String(text[target]))
            let media: MarkdownMedia
            if let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased()),
               url.host?.isEmpty == false {
                guard !bang.isEmpty else { return }
                media = .remote(.init(alt: alt, url: url))
            } else if let context, let url = localURL(raw, context: context), let kind = Kind(url) {
                media = .local(url, kind, alt)
            } else { return }
            appendText(start..<full.lowerBound)
            result.append(media)
            start = full.upperBound
        }
        guard !result.isEmpty else { return [.text(text)] }
        appendText(start..<text.endIndex)
        // Keep the original inline formatting and links when a reference
        // occurs inside a sentence. Place previews below that paragraph.
        if mixed {
            result.removeAll { part in
                if case .text = part { return true }
                return false
            }
            result.insert(.text(text), at: 0)
        }
        return result
    }

    /// Whether `source` lays out as one text run, with no preview or embed beside it.
    /// It follows `MarkdownMediaContent`: an embed, then a media part, each alone and text.
    static func rendersAsText(_ source: String, media: MarkdownMediaContext?, document: MarkdownDocumentAssets?) -> Bool {
        if document != nil {
            return isSoleText(documentParts(source)) { if case .text = $0 { true } else { false } }
        }
        // Embeds only render where a workspace can resolve them.
        if media != nil, !isSoleText(HistoryEmbed.parts(source), isText: { if case .text = $0 { true } else { false } }) {
            return false
        }
        return isSoleText(parts(source, context: media)) { if case .text = $0 { true } else { false } }
    }

    private static func isSoleText<Part>(_ parts: [Part], isText: (Part) -> Bool) -> Bool {
        parts.count == 1 && isText(parts[0])
    }

    private static func destination(_ value: String) -> String {
        var raw = value.trimmingCharacters(in: .whitespaces)
        if let suffix = title.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
           let range = Range(suffix.range, in: raw) { raw.removeSubrange(range) }
        if raw.hasPrefix("<"), raw.hasSuffix(">") { raw = String(raw.dropFirst().dropLast()) }
        return raw.replacingOccurrences(of: #"\("#, with: "(").replacingOccurrences(of: #"\)"#, with: ")")
    }

    enum DocumentPart {
        case text(String)
        case image(MarkdownDocument.Asset)
    }

    /// Keep Markdown image syntax out of the normal chat-media reader in
    /// document mode; its resolver admits /tmp and supports network images.
    static func documentParts(_ text: String) -> [DocumentPart] {
        guard text.contains("![") else { return [.text(text)] }
        var result: [DocumentPart] = []
        var start = text.startIndex
        pattern.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, _ in
            guard let match, let full = Range(match.range, in: text),
                  let bang = Range(match.range(at: 2), in: text), !bang.isEmpty,
                  let label = Range(match.range(at: 3), in: text),
                  let target = Range(match.range(at: 4), in: text) else { return }
            if start < full.lowerBound {
                result.append(.text(String(text[start..<full.lowerBound])))
            }
            result.append(.image(.init(source: destination(String(text[target])), alt: String(text[label]), width: nil)))
            start = full.upperBound
        }
        if start < text.endIndex || result.isEmpty { result.append(.text(String(text[start...]))) }
        return result
    }

    private static func localURL(_ raw: String, context: MarkdownMediaContext) -> URL? {
        let path: String
        if raw.lowercased().hasPrefix("file:///"), let url = URL(string: raw), url.isFileURL {
            path = url.path
        } else {
            guard let decoded = raw.removingPercentEncoding, !decoded.contains(":") else { return nil }
            path = decoded
        }
        return localFileURL(path, context: context)
    }

    // Tool arguments are filesystem paths, so percent escapes there are literal.
    static func localFileURL(_ path: String, context: MarkdownMediaContext) -> URL? {
        guard !path.hasPrefix("//"), !path.contains("\\"), !path.contains(where: { $0.isNewline || $0 == "\0" }),
              !path.split(separator: "/").contains("..") else { return nil }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: false) }
        if path.hasPrefix("~/") {
            return URL.homeDirectory.appendingPathComponent(String(path.dropFirst(2)), isDirectory: false)
        }
        guard let root = context.workspaceRoot, root.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(path, isDirectory: false)
    }
}

struct MarkdownMediaContent<Content: View>: View {
    @Environment(\.veilMarkdownMedia) private var context
    @Environment(\.veilDocumentAssets) private var document
    let source: String
    @ViewBuilder let render: (String) -> Content

    var body: some View {
        if document != nil {
            let parts = MarkdownMedia.documentParts(source)
            if parts.count == 1, case .text = parts[0] {
                render(source)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        switch part {
                        case let .text(text):
                            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { render(text) }
                        case let .image(asset): MarkdownDocumentImage(asset: asset)
                        }
                    }
                }
            }
        } else {
            chatMedia
        }
    }

    @ViewBuilder private var chatMedia: some View {
        let segments = context == nil ? [HistoryEmbed.text(source)] : HistoryEmbed.parts(source)
        if segments.count == 1, case .text = segments[0] {
            media(source)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, part in
                    switch part {
                    case let .text(text): media(text)
                    case let .html(url): HistoryHTMLCard(url: url).id(url)
                    case let .plugin(id):
                        Label { Text(verbatim: id).textSelection(.enabled) } icon: { Image(systemName: "puzzlepiece.extension") }
                            .font(.system(size: 13, weight: .medium))
                            .padding(10).background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 9))
                    }
                }
            }
        }
    }

    @ViewBuilder private func media(_ source: String) -> some View {
        let parts = MarkdownMedia.parts(source, context: context)
        if parts.count == 1, case .text = parts[0] {
            render(source)
        } else if document == nil, isImageOnly(parts) {
            // One paragraph with several images renders as a horizontal strip
            // instead of a stack of tall cards.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        switch part {
                        case .text: EmptyView()
                        case let .local(url, _, alt):
                            LocalMediaCard(url: url, kind: .image, alt: alt, context: context,
                                           compactRow: true).id(url)
                        case .remote(let image):
                            MarkdownRemoteImageCard(image: image).id(image.url)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } else if document == nil, isImageRun(source) {
            // Adjacent image lines parse as one paragraph, so the strip also
            // covers the common "one screenshot per line" reply.
            let lines = source.split(whereSeparator: \.isNewline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        let parts = MarkdownMedia.parts(String(line), context: context)
                        ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                            switch part {
                            case .text: EmptyView()
                            case let .local(url, _, alt):
                                LocalMediaCard(url: url, kind: .image, alt: alt, context: context,
                                               compactRow: true).id(url)
                            case .remote(let image):
                                MarkdownRemoteImageCard(image: image).id(image.url)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    switch part {
                    case .text(let text): render(text)
                    case let .local(url, kind, alt):
                        LocalMediaCard(url: url, kind: kind, alt: alt, context: context).id(url)
                    case .remote(let image):
                        if let kind = MarkdownMedia.Kind(image.url), kind != .image {
                            Link(destination: image.url) {
                                Text(verbatim: image.alt.isEmpty ? image.url.lastPathComponent : image.alt)
                            }
                        } else {
                            MarkdownRemoteImageCard(image: image).id(image.url)
                        }
                    }
                }
            }
        }
    }

    /// A run of local images qualifies for the compact strip: mixed prose
    /// keeps the document flow, remote images keep their own cards.
    private func isImageOnly(_ parts: [MarkdownMedia]) -> Bool {
        parts.contains { if case .local = $0 { return true } else { return false } }
            && parts.allSatisfy { part in
                switch part {
                case .local(let url, let kind, _): kind == .image || url.pathExtension.lowercased() == "svg"
                case .text: true
                case .remote: false
                }
            }
    }

    /// Every non-blank line of the paragraph resolves to a local image, and
    /// at least two of them exist — the single-image case keeps its card.
    private func isImageRun(_ source: String) -> Bool {
        let lines = source.split(whereSeparator: \.isNewline).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard lines.count >= 2 else { return false }
        return lines.allSatisfy { line in
            let parts = MarkdownMedia.parts(String(line), context: context)
            guard parts.count == 1, case let .local(url, kind, _) = parts[0] else { return false }
            return kind == .image || url.pathExtension.lowercased() == "svg"
        }
    }
}
