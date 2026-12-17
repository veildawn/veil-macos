import AppKit
import SwiftUI

enum GitHubLink {
    // Only join explicit continuations inside GitHub URLs, outside code spans.
    private static let escaped = try! NSRegularExpression(
        pattern: #"(\x60++)[\s\S]*?\1|(?<![\w./])https\\?://(?:www\.)?github\.com/(?:[^\s\\\x60<>]|\\[ \t]*\r?\n[ \t]*)+"#,
        options: .caseInsensitive
    )

    static func normalize(_ source: String) -> String {
        guard source.contains("\\"), source.localizedCaseInsensitiveContains("github.com/") else { return source }
        let output = NSMutableString(string: source)
        for match in escaped.matches(in: source, range: NSRange(source.startIndex..., in: source)).reversed() {
            guard match.range(at: 1).location == NSNotFound, let range = Range(match.range, in: source) else { continue }
            let fixed = source[range].replacingOccurrences(of: "\\:", with: ":")
                .replacingOccurrences(of: #"\\[ \t]*\r?\n[ \t]*"#, with: "", options: .regularExpression)
            output.replaceCharacters(in: match.range, with: fixed)
        }
        return output as String
    }

    static func release(_ url: URL) -> (asset: String, detail: String)? {
        let parts = url.pathComponents
        guard accepts(url), parts.count == 7, parts[3] == "releases", parts[4] == "download",
              !url.hasDirectoryPath else { return nil }
        return (parts[6], "\(parts[1])/\(parts[2]) · \(parts[5])")
    }

    static func detect(in text: inout AttributedString) {
        let plain = String(text.characters)
        let links = detector?.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) ?? []
        for match in links {
            guard let url = match.url, accepts(url), let range = Range(match.range, in: plain),
                  let converted = Range(range, in: text),
                  text[converted].runs.allSatisfy({ $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true }) else { continue }
            text[converted].link = url
        }
    }
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func accepts(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        return ["github.com", "www.github.com"].contains(url.host?.lowercased())
    }

    static func label(for url: URL, original: String) -> String {
        let parts = url.pathComponents
        if let release = release(url), original == url.absoluteString || original == url.absoluteString.removingPercentEncoding {
            return release.asset
        }
        guard accepts(url), parts.count == 5, parts[3] == "commit",
              (7...64).contains(parts[4].count), parts[4].allSatisfy(\.isHexDigit),
              original == url.absoluteString || original == parts[4] else { return original }
        return String(parts[4].prefix(7))
    }

    @MainActor static func icon() -> NSImage? {
        guard let mark = Bundle.module.image(forResource: "GitHubMark") else { return nil }
        let size = NSSize(width: 22, height: 16)
        let image = NSImage(size: size)
        image.lockFocus()
        mark.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16))
        NSColor(VeilTheme.link).setFill()
        NSRect(origin: .zero, size: size).fill(using: .sourceAtop)
        image.unlockFocus()
        return image
    }
}

@MainActor final class GitHubHover {
    private weak var card: NSView?
    private var pending: Task<Void, Never>?
    private var current: URL?
    private var anchor: NSRect = .zero
    private var observer: NSObjectProtocol?

    func show(_ url: URL, bounds: NSRect, in text: MarkdownTextView) {
        guard let container = text.enclosingScrollView ?? text.window?.contentView else { return }
        let rect = text.convert(bounds, to: container)
        pending?.cancel()
        if current == url && anchor == rect && card != nil { return }
        dismiss()
        anchor = rect
        current = url
        pending = Task { [weak self, weak text, weak container] in
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            guard let self, let text, let container, text.window != nil else { return }
            let hover = GitHubHoverCard(url: url) { [weak self, weak text] in
                self?.dismiss()
                text?.openLink?(url)
            } inside: { [weak self] inside in
                if inside { self?.pending?.cancel() } else { self?.scheduleDismissal() }
            }
            let view = NSHostingView(rootView: hover)
            let width = min(GitHubLink.release(url) == nil ? 360 : 400, container.bounds.width - 24)
            let x = min(max(0, rect.minX - 12), container.bounds.width - width)
            let above = container.isFlipped ? rect.minY - 61 : rect.maxY - 7
            let below = container.isFlipped ? rect.maxY - 7 : rect.minY - 61
            view.frame = NSRect(x: x, y: above >= 0 && above + 68 <= container.bounds.height ? above : below,
                                width: width, height: 68)
            view.wantsLayer = true
            view.layer?.zPosition = 1000
            container.addSubview(view, positioned: .above, relativeTo: nil)
            self.card = view
            guard let clip = text.enclosingScrollView?.contentView else { return }
            self.observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                object: clip, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.dismiss() }
                }
        }
    }

    func scheduleDismissal() {
        guard current != nil else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        pending?.cancel()
        current = nil
        card?.removeFromSuperview()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }
}

private struct GitHubHoverCard: View {
    let url: URL
    let open: () -> Void
    let inside: (Bool) -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 9) {
                Image("GitHubMark", bundle: .module).resizable().frame(width: 14, height: 14).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: url.host ?? "").foregroundStyle(.secondary)
                    if let release = GitHubLink.release(url) {
                        Text(verbatim: release.detail).font(.caption).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer()
                Text(verbatim: VeilLabels.string("github.open"))
                Image(systemName: GitHubLink.release(url) == nil ? "arrow.up.forward.square" : "arrow.down.to.line")
            }
            .font(.system(size: 13))
            .padding(.horizontal, 16).frame(height: 44)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.17), radius: 7, y: 4)
        }
        .buttonStyle(.plain)
        .padding(12)
        .contentShape(Rectangle())
        .onHover(perform: inside)
        .help(url.absoluteString)
    }
}
