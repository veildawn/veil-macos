import Foundation
import SwiftUI
import VeilClientRuntime

/// Parsed file reference from an inline Markdown code span such as
/// `ConversationView.swift:42` or `README.md#L10-L20`.
public struct MarkdownFileReference: Equatable, Sendable {
    public let path: String
    public let line: Int?
    public let endLine: Int?
    public var lines: ClosedRange<Int>? { line.map { $0...(endLine ?? $0) } }

    public init(path: String, line: Int? = nil, endLine: Int? = nil) {
        self.path = path
        self.line = line
        self.endLine = line.flatMap { start in endLine.flatMap { $0 > start ? $0 : nil } }
    }
}

/// Sendable MainActor action wrapper stored in SwiftUI Environment without
/// breaking `Equatable` on `MarkdownView` or invalidating descendant `InlineText`
/// nodes when a parent view re-renders with the same logical action identity.
public struct MarkdownFileLinkAction: Equatable, @unchecked Sendable {
    private let token: AnyHashable
    private let handler: @MainActor (MarkdownFileReference) -> Void

    @MainActor
    public init(id: AnyHashable = UUID(), _ handler: @escaping @MainActor (MarkdownFileReference) -> Void) {
        self.token = id
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token
    }

    @MainActor
    public func callAsFunction(_ reference: MarkdownFileReference) {
        handler(reference)
    }
}

/// Sendable MainActor action wrapper for intercepting HTTP(S) web links.
public struct MarkdownWebLinkAction: Equatable, @unchecked Sendable {
    private let token: AnyHashable
    private let handler: @MainActor (URL) -> Bool

    @MainActor
    public init(id: AnyHashable = UUID(), _ handler: @escaping @MainActor (URL) -> Bool) {
        self.token = id
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token
    }

    @MainActor
    public func callAsFunction(_ url: URL) -> Bool {
        handler(url)
    }
}

private struct VeilOpenFileLinkKey: EnvironmentKey {
    static let defaultValue: MarkdownFileLinkAction? = nil
}

private struct VeilOpenWebURLKey: EnvironmentKey {
    static let defaultValue: MarkdownWebLinkAction? = nil
}

public extension EnvironmentValues {
    var veilOpenFileLink: MarkdownFileLinkAction? {
        get { self[VeilOpenFileLinkKey.self] }
        set { self[VeilOpenFileLinkKey.self] = newValue }
    }

    var veilOpenWebURL: MarkdownWebLinkAction? {
        get { self[VeilOpenWebURLKey.self] }
        set { self[VeilOpenWebURLKey.self] = newValue }
    }
}

/// Recognizes likely workspace file references inside inline Markdown code
/// spans and resolves clicks to an open diff or local workspace file.
public enum MarkdownFileLinks {
    public static let scheme = "veil-file"

    public struct Resolution: Equatable, Sendable {
        public let diffPath: String?
        public let filePath: String?

        public init(diffPath: String?, filePath: String?) {
            self.diffPath = diffPath
            self.filePath = filePath
        }
    }

    private static let githubLineRegex = try! NSRegularExpression(pattern: #"#L(\d+)(?:-L?(\d+))?$"#)
    private static let colonLineRegex = try! NSRegularExpression(pattern: #":(\d+)(?::\d+|-(\d+))?$"#)
    private static let forbiddenChars = CharacterSet(charactersIn: "*?<>|\"';()[]{}\t\r\n")

    private static func isAbbreviated(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == "..." || $0 == "…" }
    }

    private static let knownExtensionlessNames: Set<String> = [
        "Makefile", "Dockerfile", "Procfile", "Gemfile", "Podfile",
        "Package", "README", "LICENSE", "CHANGELOG", "AGENTS", "CLAUDE",
        ".gitignore", ".editorconfig", ".env", ".gitattributes", ".npmrc", ".dockerignore",
        "Rakefile", "Brewfile", "Jenkinsfile", "Justfile", "gradlew", "NOTICE", "COPYING"
    ]

    /// Recognize inline paths without probing the workspace.
    public static func parseCandidate(_ span: String) -> MarkdownFileReference? {
        var raw = span.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.utf8.count < 1024,
              !raw.contains(" ") || ((raw.hasPrefix("/") || raw.hasPrefix("~/")) && !raw.contains(" -") && !raw.contains(" /")) else { return nil }
        guard raw.rangeOfCharacter(from: forbiddenChars) == nil else { return nil }
        guard !raw.contains("://"), !raw.lowercased().hasPrefix("mailto:") else { return nil }
        guard !raw.hasPrefix("-"), !raw.hasPrefix("@"), !raw.hasPrefix("$"), !raw.hasPrefix("#") else {
            return nil
        }

        var line: Int?
        var endLine: Int?
        if let stripped = stripLineSuffix(githubLineRegex, from: raw) {
            raw = stripped.path
            line = stripped.line
            endLine = stripped.endLine
        } else if let stripped = stripLineSuffix(colonLineRegex, from: raw) {
            raw = stripped.path
            line = stripped.line
            endLine = stripped.endLine
        }

        let explicitPath = raw.hasPrefix("./") || raw.hasPrefix("/") || raw.hasPrefix("~/")
        if raw.hasPrefix("./") {
            raw = String(raw.dropFirst(2))
        }
        guard !raw.isEmpty, !isAbbreviated(raw), !raw.hasSuffix("/"), !raw.contains("//") else { return nil }

        let segments = raw.dropFirst(raw.hasPrefix("/") ? 1 : 0).split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return nil }
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != ".." || raw.hasPrefix("../") else { return nil }
        }

        let containsSlash = raw.dropFirst(raw.hasPrefix("/") ? 1 : 0).contains("/")
        let lastComponent = String(segments.last!)
        let ext = fileExtension(of: lastComponent)

        if explicitPath {
            return MarkdownFileReference(path: raw, line: line, endLine: endLine)
        }
        if containsSlash {
            let validExt = !ext.isEmpty && ext.count <= 16 && ext.contains(where: \.isLetter)
            guard validExt || knownExtensionlessNames.contains(lastComponent) else { return nil }
        } else {
            let matchesExt = !ext.isEmpty && FileBadge.known(ext.lowercased()) != nil
            guard matchesExt || knownExtensionlessNames.contains(lastComponent) else { return nil }
        }

        return MarkdownFileReference(path: raw, line: line, endLine: endLine)
    }

    public static func url(for reference: MarkdownFileReference) -> URL? {
        guard !isAbbreviated(reference.path) else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "open"
        var items = [URLQueryItem(name: "path", value: reference.path)]
        if let line = reference.line, line > 0 {
            items.append(URLQueryItem(name: "line", value: String(line)))
        }
        if let end = reference.endLine { items.append(URLQueryItem(name: "endLine", value: String(end))) }
        components.queryItems = items
        return components.url
    }

    public static func parseURL(_ url: URL) -> MarkdownFileReference? {
        guard url.scheme == scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawPath = components.queryItems?.first(where: { $0.name == "path" })?.value,
              !rawPath.isEmpty, !isAbbreviated(rawPath) else {
            return nil
        }
        let line = components.queryItems?.first(where: { $0.name == "line" })?.value.flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        let end = components.queryItems?.first(where: { $0.name == "endLine" })?.value.flatMap(Int.init)
        return MarkdownFileReference(path: rawPath, line: line, endLine: end)
    }

    /// Keep workspace paths relative for editing and outside links absolute for preview.
    public static func inspectorPath(_ path: String, workspaceRoot: String?) -> String {
        let expanded = path.hasPrefix("~/") ? NSHomeDirectory() + String(path.dropFirst()) : path
        guard expanded.hasPrefix("/"), let root = ActivityPathFormatter.normalizedRoot(workspaceRoot) else {
            return expanded
        }
        for candidate in ActivityPathFormatter.rootCandidates(for: root) {
            let prefix = candidate == "/" ? "/" : candidate + "/"
            if expanded.hasPrefix(prefix), expanded.count > prefix.count {
                return String(expanded.dropFirst(prefix.count))
            }
        }
        return expanded
    }

    /// Only for explicit local actions after a successful host read. Recheck
    /// the real file at click time in case a symlink changed since selection.
    public static func localFile(path: String, workspace: String, hostPath: String? = nil) -> URL? {
        guard workspace.hasPrefix("/"), !path.isEmpty, !path.contains("\0") else { return nil }
        if let hostPath, hostPath.hasPrefix("/") {
            let candidate = path.hasPrefix("/") ? path : (workspace as NSString).appendingPathComponent(path)
            guard let resolved = realpath(candidate, nil) else { return nil }
            defer { free(resolved) }
            guard String(cString: resolved) == hostPath,
                  !hostPath.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else { return nil }
            let target = URL(fileURLWithPath: hostPath, isDirectory: false)
            guard (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
            return target
        }
        guard !path.hasPrefix("/"), !path.hasPrefix("~"),
              !path.split(separator: "/").contains(where: {
                  $0 == ".." || $0 == "." || $0.lowercased() == ".git"
              }) else { return nil }
        let root = URL(fileURLWithPath: workspace, isDirectory: true).resolvingSymlinksInPath()
        let target = root.appendingPathComponent(path, isDirectory: false).resolvingSymlinksInPath()
        let prefix = root.path == "/" ? "/" : root.path + "/"
        guard target.path.hasPrefix(prefix),
              !target.path.dropFirst(prefix.count).split(separator: "/").contains(where: { $0.lowercased() == ".git" }),
              (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return target
    }

    /// Prefers an in-thread diff entry when the referenced file was modified,
    /// otherwise resolves to an existing file on disk inside the workspace.
    public static func resolve(
        _ reference: MarkdownFileReference,
        workspaceRoot: String?,
        changedPaths: [String],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Resolution {
        let rel = ActivityPathFormatter.relative(reference.path, workspaceRoot: workspaceRoot)
        if let exact = changedPaths.first(where: {
            $0 == reference.path || ActivityPathFormatter.relative($0, workspaceRoot: workspaceRoot) == rel
        }) {
            return Resolution(diffPath: exact, filePath: nil)
        }
        if !reference.path.hasPrefix("/"), !reference.path.hasPrefix("~/"),
           let match = uniqueMatch(for: rel, in: changedPaths) {
            return Resolution(diffPath: match, filePath: nil)
        }

        if reference.path.hasPrefix("/") {
            if fileExists(reference.path) {
                return Resolution(diffPath: nil, filePath: reference.path)
            }
            return Resolution(diffPath: nil, filePath: nil)
        }

        if reference.path.hasPrefix("~/") {
            let expanded = (NSHomeDirectory() as NSString).appendingPathComponent(String(reference.path.dropFirst(2)))
            if fileExists(expanded) {
                return Resolution(diffPath: nil, filePath: expanded)
            }
            return Resolution(diffPath: nil, filePath: nil)
        }

        if let root = ActivityPathFormatter.normalizedRoot(workspaceRoot) {
            let candidate = (root as NSString).appendingPathComponent(reference.path)
            if fileExists(candidate) {
                return Resolution(diffPath: nil, filePath: candidate)
            }
        }

        return Resolution(diffPath: nil, filePath: nil)
    }

    public static func uniqueMatch(for path: String, in paths: [String]) -> String? {
        let matches = Set(paths.filter { $0 == path || $0.hasSuffix("/" + path) })
        return matches.count == 1 ? matches.first : nil
    }

    /// Explicit local links may contain spaces and extensions unknown to the OS.
    public static func localReference(_ url: URL) -> MarkdownFileReference? {
        if let ref = parseURL(url) { return ref }
        guard url.scheme == nil || url.isFileURL, url.host == nil || url.host == "" else { return nil }
        var path = url.path(percentEncoded: false)
        guard !path.isEmpty, !isAbbreviated(path) else { return nil }
        if path.hasPrefix("./") { path.removeFirst(2) }
        if let fragment = url.fragment, let parsed = stripLineSuffix(githubLineRegex, from: path + "#" + fragment) {
            return MarkdownFileReference(path: parsed.path, line: parsed.line, endLine: parsed.endLine)
        }
        if let parsed = stripLineSuffix(colonLineRegex, from: path) {
            return MarkdownFileReference(path: parsed.path, line: parsed.line, endLine: parsed.endLine)
        }
        return MarkdownFileReference(path: path)
    }

    private static func stripLineSuffix(_ regex: NSRegularExpression, from text: String) -> (path: String, line: Int?, endLine: Int?)? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.range.location > 0 else {
            return nil
        }
        let lineText = ns.substring(with: match.range(at: 1))
        let prefix = ns.substring(to: match.range.location)
        let end = match.numberOfRanges > 2 && match.range(at: 2).location != NSNotFound
            ? Int(ns.substring(with: match.range(at: 2))) : nil
        return (prefix, Int(lineText).flatMap { $0 > 0 ? $0 : nil }, end)
    }

    private static func fileExtension(of filename: String) -> String {
        guard let dot = filename.lastIndex(of: "."), dot != filename.startIndex else {
            return ""
        }
        let ext = filename[filename.index(after: dot)...]
        return ext.isEmpty ? "" : String(ext)
    }
}

extension MarkdownFileLinks {
    /// Preserve the surrounding SwiftUI font, line limit and bubble color.
    @MainActor static func decoratedText(_ value: AttributedString, size: CGFloat) -> Text {
        guard value.runs.contains(where: { $0.link?.scheme == scheme }) else { return Text(value) }
        var output = Text(verbatim: "")
        var start = value.startIndex
        var previousLink: URL?
        for run in value.runs {
            defer { previousLink = run.link }
            guard let link = run.link, link != previousLink, let ref = parseURL(link),
                  let icon = WorkspaceFileIcon.image(for: ref.path).copy() as? NSImage else { continue }
            icon.size = NSSize(width: size, height: size)
            let preceding = Text(AttributedString(value[start..<run.range.lowerBound]))
            let badge = Text(Image(nsImage: icon)).baselineOffset(-3)
            let gap = Text(verbatim: " ")
            output = Text("\(output)\(preceding)\(badge)\(gap)")
            start = run.range.lowerBound
        }

        let tail = Text(AttributedString(value[start...]))
        return Text("\(output)\(tail)")
    }

    /// Replace complete references only. Keep literal examples in code and existing links intact.
    static func renderReferences(_ value: AttributedString) -> AttributedString {
        let source = String(value.characters)
        let pattern = #/<ref_file\s+file\s*=\s*(?:"([^"\r\n]+)"|'([^'\r\n]+)')\s*\/>/#
        var result = value
        for match in source.matches(of: pattern).reversed() {
            guard let captured = match.1 ?? match.2 else { continue }
            let path = String(captured)
            guard !path.contains("://"), !path.split(separator: "/").contains(".."),
                  !path.trimmingCharacters(in: .whitespaces).isEmpty,
                  let url = url(for: MarkdownFileReference(path: path)),
                  let range = Range(match.range, in: result),
                  !result[range].runs.contains(where: { $0.link != nil || $0.inlinePresentationIntent?.contains(.code) == true })
            else { continue }
            var chip = AttributedString(" " + path + " ")
            chip.link = url
            chip.backgroundColor = VeilTheme.inlineCode
            result.replaceSubrange(range, with: chip)
        }
        return result
    }
}

/// Outgoing messages keep their literal text apart from explicit file references.
public struct MessageFileText: View {
    @Environment(\.veilOpenFileLink) private var openFile
    @Environment(\.timelineFindQuery) private var query
    @Environment(\.timelineCommands) private var commands
    @Environment(\.displayScale) private var displayScale
    private let text: String
    private let highlightsSlashCommand: Bool
    private let threadRefs: [DraftThreadRef]
    @Environment(\.colorScheme) private var colorScheme

    public init(_ text: String, highlightsSlashCommand: Bool = false, threadRefs: [DraftThreadRef] = []) {
        self.threadRefs = threadRefs
        self.text = text
        self.highlightsSlashCommand = highlightsSlashCommand
    }

    public var body: some View {
        let mentions = InlineThreadReference.matches(text, refs: threadRefs)
        let matches = highlightsSlashCommand && mentions.isEmpty ? TimelineCommand.matches(text, in: commands) : []
        if !mentions.isEmpty {
            withMentions(mentions)
                .interceptMarkdownFileLinks(openFile)
                .help(Text(verbatim: threadRefs.map(\.title).joined(separator: "\n")))
        } else if matches.count == 1, let match = matches.first, match.token.startIndex == text.startIndex {
            let value = rendered()
            if let range = value.range(of: String(match.token)) {
                TimelineCommandText(command: match.command, label: AttributedString(value[range]),
                                    rest: AttributedString(value[range.upperBound...]))
                    .interceptMarkdownFileLinks(openFile)
            }
        } else if !matches.isEmpty || (openFile != nil && text.contains("<ref_file")) {
            fragment(text[...])
                .tint(.primary)
                .interceptMarkdownFileLinks(openFile)
        } else {
            TimelineText(text)
        }
    }

    // Render file references first so paths and thread titles never become skill tags.
    private func fragment(_ part: Substring) -> Text {
        let value = rendered(String(part))
        guard highlightsSlashCommand, !commands.isEmpty else {
            return MarkdownFileLinks.decoratedText(value, size: 15)
        }
        let source = String(value.characters)
        var result = Text(verbatim: "")
        var start = value.startIndex
        for match in TimelineCommand.matches(source, in: commands) {
            guard let range = Range(match.range, in: value),
                  !value[range].runs.contains(where: { $0.link != nil }) else { continue }
            let label = AttributedString(value[range])
            let tag: Text
            if let icon = match.command.icon {
                tag = TimelineCommandTag(icon: icon, label: label).inline(colorScheme: colorScheme, scale: displayScale)
            } else {
                guard part.startIndex == text.startIndex else { continue }
                tag = Text(label).foregroundColor(VeilTheme.userCommand).fontWeight(.semibold)
            }
            let preceding = MarkdownFileLinks.decoratedText(AttributedString(value[start..<range.lowerBound]), size: 15)
            result = Text("\(result)\(preceding)\(tag)")
            start = range.upperBound
        }
        let tail = MarkdownFileLinks.decoratedText(AttributedString(value[start...]), size: 15)
        return Text("\(result)\(tail)")
    }

    private func withMentions(_ mentions: [InlineThreadReference.Match]) -> Text {
        var result = Text(verbatim: "")
        var start = text.startIndex
        for mention in mentions {
            let badge = InlineThreadReference.badge(mention.ref.title, dark: colorScheme == .dark)
            let tag = Text(Image(nsImage: badge)).baselineOffset(-5)
            result = Text("\(result)\(fragment(text[start..<mention.range.lowerBound]))\(tag)")
            start = mention.range.upperBound
        }
        return Text("\(result)\(fragment(text[start...]))")
    }

    private func rendered(_ part: String? = nil) -> AttributedString {
        let source = AttributedString(part ?? text)
        let value = openFile != nil && text.contains("<ref_file") ? MarkdownFileLinks.renderReferences(source) : source
        return TimelineHighlight.apply(to: value, query: query, foreground: .primary)
    }
}
