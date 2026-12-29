import AppKit
import SwiftUI

extension MarkdownDocument {
    enum Destination: Equatable {
        case anchor(String)
        case file(MarkdownFileReference)
        case web(URL)
    }

    /// Clicked links can leave the workspace. Automatic image loads stay rooted.
    static func relativePath(_ path: String, from document: String, allowParent: Bool = false) -> String? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"),
              !path.contains("\\"), !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        var components = Array(document.split(separator: "/").dropLast())
        for part in path.split(separator: "/") {
            if part == ".." {
                if components.isEmpty || components.last == ".." {
                    guard allowParent, !document.hasPrefix("/") else { return nil }
                    components.append(part)
                } else {
                    components.removeLast()
                }
            } else if part != "." {
                guard part.lowercased() != ".git" else { return nil }
                components.append(part)
            }
        }
        guard !components.isEmpty else { return nil }
        return (document.hasPrefix("/") ? "/" : "") + components.joined(separator: "/")
    }

    static func imagePath(_ raw: String, from document: String) -> String? {
        guard let value = URLComponents(string: raw), value.scheme == nil, value.host == nil,
              value.query == nil, value.fragment == nil else { return nil }
        return relativePath(value.path, from: document)
    }

    static func destination(_ url: URL, from document: String) -> Destination? {
        let scheme = url.scheme?.lowercased()
        if scheme == "http" || scheme == "https" {
            guard url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
            return .web(url)
        }
        if let reference = MarkdownFileLinks.parseURL(url) {
            let path: String
            if reference.path.hasPrefix("/") || reference.path.hasPrefix("~/") {
                path = reference.path
            } else {
                guard let relative = relativePath(reference.path, from: document, allowParent: true) else { return nil }
                path = relative
            }
            return .file(.init(path: path, line: reference.line, endLine: reference.endLine))
        }
        guard scheme == nil || scheme == "file",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.isEmpty != false else { return nil }
        let raw = components.path
        if raw.isEmpty, let fragment = components.fragment, !fragment.isEmpty { return .anchor(fragment) }

        var normalized = components
        if !raw.hasPrefix("/"), !raw.hasPrefix("~/") {
            guard let relative = relativePath(raw, from: document, allowParent: true) else { return nil }
            normalized.path = relative
        }
        let ref = normalized.url.flatMap(MarkdownFileLinks.localReference)
        let path = ref?.path ?? normalized.path
        if path == document, ref?.line == nil, let anchor = components.fragment, !anchor.isEmpty { return .anchor(anchor) }
        return .file(.init(path: path, line: ref?.line, endLine: ref?.endLine))
    }
}

struct MarkdownDocumentAssets {
    let documentPath: String
    let load: @MainActor (String) async -> NSImage?
}

private struct MarkdownDocumentAssetsKey: EnvironmentKey {
    static let defaultValue: MarkdownDocumentAssets? = nil
}

extension EnvironmentValues {
    var veilDocumentAssets: MarkdownDocumentAssets? {
        get { self[MarkdownDocumentAssetsKey.self] }
        set { self[MarkdownDocumentAssetsKey.self] = newValue }
    }
    @Entry var veilDocumentOpenURL: OpenURLAction?
}

public struct MarkdownDocumentView: View {
    let document: MarkdownDocument
    let path: String
    let outlineLabel: String
    let openFile: (MarkdownFileReference) -> Void
    let openWeb: (URL) -> Void
    let loadImage: @MainActor (String) async -> NSImage?

    public init(document: MarkdownDocument, path: String, outlineLabel: String,
                openFile: @escaping (MarkdownFileReference) -> Void, openWeb: @escaping (URL) -> Void,
                loadImage: @escaping @MainActor (String) async -> NSImage?) {
        self.document = document
        self.path = path
        self.outlineLabel = outlineLabel
        self.openFile = openFile
        self.openWeb = openWeb
        self.loadImage = loadImage
    }

    public var body: some View {
        ScrollViewReader { proxy in
            let router = OpenURLAction { url in
                switch MarkdownDocument.destination(url, from: path) {
                case let .anchor(fragment):
                    if let target = document.anchorIndex(fragment) { proxy.scrollTo(target, anchor: .top) }
                case let .file(ref): openFile(ref)
                case let .web(url): openWeb(url)
                case nil: break
                }
                return .handled
            }
            VStack(spacing: 0) {
                let outline = document.headings.filter { $0.level <= 3 }
                if !outline.isEmpty {
                    HStack {
                        Menu {
                            ForEach(outline, id: \.index) { heading in
                                Button(heading.title) { proxy.scrollTo(heading.index, anchor: .top) }
                            }
                        } label: { Label(outlineLabel, systemImage: "list.bullet.indent") }
                        .fixedSize()
                        Spacer()
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    Divider()
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 13) {
                        ForEach(document.blocks.indices, id: \.self) { index in
                            MarkdownDocumentBlock(block: document.blocks[index]).id(index)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
                }
                .environment(\.veilMarkdownMedia, nil)
                .environment(\.veilDocumentOpenURL, router)
                .environment(\.openURL, router)
                .environment(\.veilOpenFileLink, MarkdownFileLinkAction(id: path) { ref in
                    if let url = MarkdownFileLinks.url(for: ref) { router(url) }
                })
                .environment(\.veilDocumentAssets, MarkdownDocumentAssets(documentPath: path, load: loadImage))
            }
        }
    }
}

private struct MarkdownDocumentBlock: View {
    let block: MarkdownDocument.Block

    var body: some View {
        switch block {
        case let .markdown(block):
            MarkdownBlockView(block: block, fontSize: 14, muted: false)
        case let .text(runs, level, centered):
            let size: CGFloat = level == 1 ? 22 : level == 2 ? 18 : level == nil ? 14 : 15
            inline(runs, size: size)
                .font(.system(size: size, weight: level == nil ? .regular : .semibold))
                .multilineTextAlignment(centered ? .center : .leading)
                .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
                .padding(.top, level == nil ? 0 : 4)
                .accessibilityAddTraits(level == nil ? [] : .isHeader)
        case let .image(asset, centered):
            MarkdownDocumentImage(asset: asset)
                .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        case let .disclosure(label, body, expanded):
            DocumentDisclosure(label: label, blocks: body, initiallyExpanded: expanded)
        }
    }

    private struct DocumentDisclosure: View {
        let label: [MarkdownDocument.Run]
        let blocks: [MarkdownDocument.Block]
        @State var expanded: Bool
        init(label: [MarkdownDocument.Run], blocks: [MarkdownDocument.Block], initiallyExpanded: Bool) {
            self.label = label
            self.blocks = blocks
            _expanded = State(initialValue: initiallyExpanded)
        }

        var body: some View {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(blocks.indices, id: \.self) { MarkdownDocumentBlock(block: blocks[$0]) }
                }
                .padding(.top, 8)
            } label: {
                if label.isEmpty { Text("markdown.details", bundle: .module).font(.system(size: 14, weight: .semibold)) }
                else { inline(label, size: 14) }
            }
            .padding(10)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 9))
        }
    }

    @MainActor private static func inline(_ runs: [MarkdownDocument.Run], size: CGFloat) -> Text {
        var result = Text(verbatim: "")
        for run in runs {
            var value = run.markdown ? InlineText.attributed(run.text, size: size, enableFileLinks: true) : AttributedString(run.text)
            if let href = run.href.flatMap({ URL(string: $0) }) {
                value.link = href
                value.foregroundColor = VeilTheme.link
            }
            if run.style.contains(.code) {
                value.font = .system(size: size - 1, design: .monospaced)
                value.backgroundColor = VeilTheme.inlineCode
            } else if run.style.contains(.small) {
                value.font = .system(size: size - 2)
                if run.href == nil { value.foregroundColor = VeilTheme.secondaryText }
            }
            let text = Text(value)
                .bold(run.style.contains(.bold))
                .italic(run.style.contains(.italic))
                .strikethrough(run.style.contains(.strike))
                .baselineOffset(run.style.contains(.sub) ? -2 : run.style.contains(.sup) ? 3 : 0)
            result = Text("\(result)\(text)")
        }
        return result
    }

    @MainActor private func inline(_ runs: [MarkdownDocument.Run], size: CGFloat) -> Text { Self.inline(runs, size: size) }
}

struct MarkdownDocumentImage: View {
    let asset: MarkdownDocument.Asset
    @Environment(\.veilDocumentAssets) private var assets
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: asset.width.map { CGFloat($0) } ?? min(640, image.size.width))
                    .accessibilityLabel(asset.alt)
                    .accessibilityHidden(asset.alt.isEmpty)
            } else if !asset.alt.isEmpty {
                Label(asset.alt, systemImage: "photo")
                    .foregroundStyle(VeilTheme.secondaryText)
                    .font(.caption)
            } else {
                // Empty-alt HTML images are decorative, but still need a
                // layout node so their load task runs in a lazy scroll view.
                Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            }
        }
        .task(id: asset.source) {
            guard let assets, let path = MarkdownDocument.imagePath(asset.source, from: assets.documentPath) else { return }
            let loaded = await assets.load(path)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}
