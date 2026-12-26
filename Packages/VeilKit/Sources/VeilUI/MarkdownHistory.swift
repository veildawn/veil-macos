import SwiftUI
import QuickLook
import VeilProtocol

extension HistoryCardKind {
    var style: (LocalizedStringKey, String, Color) {
        switch self {
        case .note: ("markdown.note", "info.circle", VeilTheme.link)
        case .tip: ("markdown.tip", "lightbulb", .green)
        case .important: ("markdown.important", "exclamationmark.circle", .purple)
        case .warning: ("markdown.warning", "exclamationmark.triangle", VeilTheme.warning)
        case .caution: ("markdown.caution", "exclamationmark.octagon", .red)
        case .plan: ("markdown.plan", "list.number", VeilTheme.link)
        case .steps: ("markdown.steps", "checklist", .teal)
        case .question: ("markdown.question", "questionmark.bubble", VeilTheme.link)
        case .artifact: ("markdown.artifact", "doc.richtext", .purple)
        case .error: ("markdown.error", "exclamationmark.triangle", .red)
        }
    }
}

enum MarkdownStep: Hashable {
    case pending, active, done, skipped

    init?(_ item: MarkdownListItem) {
        guard item.depth == 0 else { return nil }
        if let checked = item.checked {
            self = checked ? .done : .pending
        } else if item.text.hasPrefix("◉ ") {
            self = .active
        } else if item.text.hasPrefix("↷ ") {
            self = .skipped
        } else {
            return nil
        }
    }

    func title(_ text: String) -> String {
        self == .active || self == .skipped ? String(text.dropFirst(2)) : text
    }

    var symbol: String {
        switch self {
        case .pending: "circle"
        case .active: "record.circle"
        case .done: "checkmark.circle.fill"
        case .skipped: "forward.end.circle"
        }
    }
}

struct MarkdownCallout {
    typealias Kind = HistoryCardKind
    let kind: Kind
    let blocks: [MarkdownBlock]

    /// A thread can contain ordinary quotes or a callout followed by more prose.
    /// Only move actions into the header when it owns the entire message.
    static func standalone(_ blocks: [MarkdownBlock]) -> Self? {
        guard blocks.count == 1, case let .quote(quoted) = blocks.first else { return nil }
        return Self(quoted)
    }

    var progress: (done: Int, total: Int)? {
        guard kind == .steps else { return nil }
        let tasks = blocks.flatMap { block -> [MarkdownListItem] in
            guard case let .list(items) = block else { return [] }
            return items.filter { $0.depth == 0 }
        }
        guard !tasks.isEmpty, tasks.allSatisfy({ MarkdownStep($0) != nil }) else { return nil }
        return (tasks.filter { $0.checked == true }.count, tasks.count)
    }

    init?(_ quoted: [MarkdownBlock]) {
        guard case let .paragraph(first) = quoted.first, first.hasPrefix("[!"),
              let end = first.firstIndex(of: "]"),
              let kind = Kind(rawValue: String(first.dropFirst(2).prefix(upTo: end))) else { return nil }
        self.kind = kind
        let body = first[first.index(after: end)...].trimmingCharacters(in: .whitespacesAndNewlines)
        blocks = (body.isEmpty ? [] : [.paragraph(body)]) + quoted.dropFirst()
    }
}

struct MarkdownCalloutView: View {
    let callout: MarkdownCallout
    let size: CGFloat
    let muted: Bool
    var actions: AssistantMessageFooter?
    @State private var expanded = false

    var body: some View {
        let (title, symbol, tint) = callout.kind.style
        let folding = callout.kind == .steps || callout.kind == .plan
        let framed = callout.kind != .question
        let progress = callout.progress
        let header = HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(title, bundle: .module)
                .foregroundStyle(VeilTheme.primaryText)
                .layoutPriority(1)
            if let progress {
                Spacer(minLength: 0)
                GeometryReader { proxy in
                    Capsule().fill(VeilTheme.border)
                        .overlay(alignment: .leading) {
                            if progress.done > 0 {
                                Capsule().fill(tint)
                                    .frame(width: proxy.size.width * CGFloat(progress.done) / CGFloat(progress.total))
                            }
                        }
                }
                .frame(maxWidth: 76)
                .frame(height: 4)
                .accessibilityHidden(true)
                Text(verbatim: "\(progress.done) / \(progress.total)")
                    .font(.system(size: size - 2, weight: .medium).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize()
            } else if !expanded, callout.kind == .plan, case let .paragraph(text) = callout.blocks.first {
                Text(InlineText.attributed(text, size: size - 1))
                    .fontWeight(.regular).foregroundStyle(VeilTheme.secondaryText).lineLimit(1)
            }
            if progress == nil { Spacer(minLength: 0) }
        }
        .font(.system(size: size - 1, weight: .semibold))

        VStack(alignment: .leading, spacing: 7) {
            if folding {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        if progress != nil { Divider() }
                        contents(isChecklist: progress != nil)
                    }
                    .padding(.top, 6)
                } label: {
                    header.frame(minHeight: 22).padding(.trailing, actions == nil ? 0 : 28)
                }
                .overlay(alignment: .topTrailing) { actions?.fixedSize() }
            } else {
                HStack(spacing: 6) {
                    header
                    actions?.fixedSize()
                }
                contents(isChecklist: false)
            }
        }
        .padding(.horizontal, framed ? 13 : 0)
        .padding(.vertical, framed ? 10 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if framed {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                shape.fill(folding ? VeilTheme.surface.opacity(0.65) : tint.opacity(0.055))
                    .overlay(shape.strokeBorder(folding ? VeilTheme.border : tint.opacity(0.18)))
            }
        }
    }

    private func contents(isChecklist: Bool) -> some View {
        MarkdownStack(count: callout.blocks.count, spacing: 8) {
            ForEach(callout.blocks.indices, id: \.self) { index in
                MarkdownBlockView(block: callout.blocks[index], fontSize: size, muted: muted, isChecklist: isChecklist)
            }
        }
    }
}

/// Provider extensions are inert in code spans and outside local conversations.
enum HistoryEmbed: Equatable {
    case text(String), html(URL), plugin(String)

    private static let pattern = try! NSRegularExpression(
        pattern: #"\\.|(`++)[\s\S]*?\1|\[[^\]\r\n]*\]\((file://[^)\r\n]+\.html?|veil-plugin:[a-zA-Z0-9._-]+)\)"#
    )

    static func parts(_ text: String) -> [Self] {
        guard text.contains("veil-plugin:") || text.contains("file://") else { return [.text(text)] }
        var result = [Self]()
        var start = text.startIndex
        func append(_ end: String.Index) {
            let segment = text[start..<end].trimmingCharacters(in: .newlines)
            if !segment.isEmpty { result.append(.text(segment)) }
        }
        for m in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(m.range, in: text) else { continue }
            let embed: Self
            guard let target = Range(m.range(at: 2), in: text) else { continue }
            let href = String(text[target])
            if href.hasPrefix("veil-plugin:") {
                embed = .plugin(String(href.dropFirst("veil-plugin:".count)))
            } else {
                guard let url = URL(string: href), allowed(url) else { continue }
                embed = .html(url)
            }
            append(range.lowerBound)
            result.append(embed)
            start = range.upperBound
        }
        guard !result.isEmpty else { return [.text(text)] }
        append(text.endIndex)
        return result
    }

    static func allowed(_ url: URL, home: URL = .homeDirectory) -> Bool {
        guard url.isFileURL, (url.host ?? "").isEmpty, ["htm", "html"].contains(url.pathExtension.lowercased()),
              !url.pathComponents.contains("..") else { return false }
        if url.path.hasPrefix(home.path + "/.codex/visualizations/") {
            let parts = url.pathComponents.dropFirst(home.pathComponents.count + 2)
            return parts.count == 5 && parts.prefix(3).allSatisfy { Int($0) != nil }
                && UUID(uuidString: parts.dropFirst(3).first ?? "") != nil
        }
        guard url.path.hasPrefix(home.path + "/.gemini/") else { return false }
        let parts = url.pathComponents.dropFirst(home.pathComponents.count + 1)
        guard parts.count >= 4, let client = parts.first,
              ["antigravity", "antigravity-cli", "antigravity-ide", "antigravity-insiders"].contains(client),
              parts.dropFirst().first == "brain", let id = parts.dropFirst(2).first else { return false }
        return UUID(uuidString: id) != nil
    }

    static func read(_ url: URL, home: URL = .homeDirectory) -> String? {
        guard allowed(url, home: home), url.resolvingSymlinksInPath().path == url.path,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        let limit = 4 * 1024 * 1024
        guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

struct HistoryHTMLCard: View {
    let url: URL
    @State private var expanded = false
    @State private var source: String?
    @State private var failed = false
    @State private var interactive = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                Group {
                    if let source {
                        VStack(alignment: .leading) {
                            if source.localizedCaseInsensitiveContains("<script") {
                                Toggle(isOn: $interactive) { Text("history.html.interactive", bundle: .module) }
                                    .toggleStyle(.switch).controlSize(.small)
                            }
                            RestrictedWebPreview(source: source, interactive: interactive)
                                .id(interactive).frame(height: 360)
                        }
                    }
                    else if failed { Text("media.unavailable", bundle: .module) }
                    else { ProgressView().controlSize(.small) }
                }
                .task(id: url) {
                    let html = await Task.detached { [url] in HistoryEmbed.read(url) }.value
                    guard !Task.isCancelled else { return }
                    source = html
                    failed = html == nil
                }
            }
        } label: {
            Label { Text(verbatim: url.lastPathComponent).lineLimit(1) } icon: { Image(systemName: "doc.richtext") }
                .font(.system(size: 13, weight: .medium))
        }
        .padding(10).background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 9))
    }
}

extension MarkdownMediaContext {
    func attachmentImage(_ attachment: VPAttachment) -> URL? {
        let id = attachment.blobID.lowercased()
        let name = attachment.fileName
        guard let blobRoot, id.wholeMatch(of: #/[a-f0-9]{64}/#) != nil,
              !name.isEmpty, name != ".", name != "..",
              !name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\\" || $0 == "\0" }) else { return nil }
        let url = blobRoot.appendingPathComponent(id, isDirectory: true).appendingPathComponent(name, isDirectory: false)
        // The composer sends images as generic files to providers without image input.
        let type = attachment.mediaType.lowercased()
        guard type.hasPrefix("image/") ||
                ((type.isEmpty || type == "application/octet-stream") && MarkdownMedia.Kind(url) == .image)
        else { return nil }
        return url
    }

    func importedImage(_ attachment: VPAttachment) -> URL? {
        guard attachment.mediaType.hasPrefix("image/"),
              attachment.fileName.wholeMatch(of: #/image-[0-9]+\.(png|jpeg|gif|webp)/#) != nil else { return nil }
        return attachmentImage(attachment)
    }
}

/// Sent images appear above the message text in both conversations and team chats.
public struct MessageAttachmentView: View {
    let attachment: VPAttachment
    @Environment(\.veilMarkdownMedia) private var media

    public init(attachment: VPAttachment) {
        self.attachment = attachment
    }

    public var body: some View {
        if let root = media?.blobRoot, let url = media?.attachmentImage(attachment) {
            MessageImage(url: url, root: root, attachment: attachment).id(url)
        } else {
            AttachmentChip(attachment: attachment)
        }
    }
}

private struct MessageImage: View {
    let url: URL
    let root: URL
    let attachment: VPAttachment
    @State private var thumbnail: MediaThumbnail?
    @State private var failed = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.veilImageQuote) private var quote

    var body: some View {
        preview.modifier(TimelineImageTask(load: {
            guard thumbnail == nil, !failed else { return }
            let result = await MediaThumbnail.Decoder.shared.load(url, layout: .attachment, blobRoot: root)
            guard !Task.isCancelled else { return }
            thumbnail = result
            failed = result == nil
        }, release: { thumbnail = nil }))
    }

    @ViewBuilder private var preview: some View {
        if let thumbnail {
            let size = MediaThumbnail.Layout.attachment.size
            let open = { openWindow(value: LocalImagePreview(url: url, title: attachment.fileName, quote: quote)) }
            Button(action: open) {
                Image(decorative: thumbnail.image, scale: 2)
                    .resizable().aspectRatio(thumbnail.aspectRatio, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
                    .frame(maxWidth: size.width, maxHeight: size.height, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: attachment.fileName))
            .help(Text("media.preview", bundle: .module))
            .mediaHoverOverlay { MediaFileActions(save: nil, preview: open) }
            .contextMenu { quote?.button(for: url) }
        } else if failed {
            AttachmentChip(attachment: attachment)
        } else {
            TimelineImagePlaceholder(url: url, layout: .attachment, blobRoot: root)
        }
    }
}

struct HistoryAttachmentViews: View {
    let item: VPItem
    var foldsLargeSets = false
    @Environment(\.veilMarkdownMedia) private var media
    @State private var preview: URL?
    @State private var expanded = false

    private let foldAt = 4

    private var attachments: [VPAttachment] {
        guard foldsLargeSets, !expanded, item.attachments.count > foldAt else { return item.attachments }
        return Array(item.attachments.prefix(foldAt - 1))
    }

    var body: some View {
        Group {
            ForEach(Array(attachments.enumerated()), id: \.offset) { _, attachment in
                if item.turnID.isEmpty, let url = media?.importedImage(attachment) {
                    LocalMediaCard(generatedImage: url).id(url)
                } else if item.turnID.isEmpty, let root = media?.blobRoot,
                          attachment.mediaType == "text/x-patch",
                          attachment.blobID.wholeMatch(of: #/[a-f0-9]{64}/#) != nil,
                          attachment.fileName.wholeMatch(of: #/attachment-[0-9]+\.patch/#) != nil {
                    Button {
                        preview = root.appendingPathComponent(attachment.blobID).appendingPathComponent(attachment.fileName)
                    } label: { AttachmentChip(attachment: attachment) }.buttonStyle(.plain)
                } else if item.kind == .userMessage {
                    MessageAttachmentView(attachment: attachment)
                } else {
                    AttachmentChip(attachment: attachment)
                }
            }
            if foldsLargeSets, item.attachments.count > foldAt {
                Button { expanded.toggle() } label: {
                    Text(expanded ? "attachments.show_less" : "attachments.show_more \(item.attachments.count - attachments.count)", bundle: .module)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .quickLookPreview($preview)
    }
}
