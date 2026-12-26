import SwiftUI
import VeilClientRuntime

/// A completion advertised by the current thread. Only skills supply artwork.
public struct TimelineCommand: Sendable, Equatable {
    let icon: Image?
    public var isSkill: Bool { icon != nil }
    let detail: String

    public init(icon: Image?, detail: String) {
        self.icon = icon
        self.detail = detail
    }

    public static func isBoundary(_ previous: Character, before marker: Character) -> Bool {
        if marker == "$" { return TeamPlan.isMentionBoundary(previous) || !previous.isASCII }
        return previous.isWhitespace || (!previous.isASCII && !previous.isPunctuation)
    }

    /// Match the completion menu's boundaries, including 使用/skill. A path or URL
    /// must never turn into a skill just because its last component is advertised.
    public static func tokens(in text: String) -> [Substring] {
        guard text.utf8.contains(UInt8(ascii: "/")) || text.utf8.contains(UInt8(ascii: "$")) else { return [] }
        return text.split(whereSeparator: \.isWhitespace).compactMap { word in
            guard let start = word.firstIndex(where: { $0 == "/" || $0 == "$" }),
                  start == word.startIndex || isBoundary(word[word.index(before: start)], before: word[start])
            else { return nil }
            let token = word[start...]
            let name = token.dropFirst()
            guard !name.isEmpty, !name.contains("/"), !name.hasPrefix("{") else { return nil }
            return token
        }
    }

    public struct Match {
        public let token: Substring
        public let command: TimelineCommand
        public var range: Range<String.Index> { token.startIndex..<token.endIndex }
    }

    public static func matches(_ text: String, in commands: [String: Self]) -> [Match] {
        guard !commands.isEmpty else { return [] }
        return tokens(in: text).compactMap { token in
            guard let command = commands[token.lowercased()],
                  command.isSkill || (token.first == "/" && token.startIndex == text.startIndex)
            else { return nil }
            return Match(token: token, command: command)
        }
    }
}

public extension EnvironmentValues {
    /// Lowercased tokens including the trigger, e.g. /skill:design or $design.
    @Entry var timelineCommands: [String: TimelineCommand] = [:]
}

struct TimelineCommandTag: View {
    let icon: Image
    let label: AttributedString

    // Like inline thread references, let the entire badge wrap as one unit inside Text.
    func inline(colorScheme: ColorScheme, scale: CGFloat) -> Text {
        let renderer = ImageRenderer(content: self.lineLimit(1).frame(maxWidth: 260).fixedSize()
            .padding(.horizontal, 2).environment(\.colorScheme, colorScheme))
        renderer.scale = scale
        guard let image = renderer.nsImage else { return Text(label).foregroundColor(VeilTheme.userCommand) }
        image.accessibilityDescription = String(label.characters)
        return Text(Image(nsImage: image)).baselineOffset(-6)
    }

    var body: some View {
        HStack(spacing: 5) {
            icon.resizable().interpolation(.high).scaledToFit()
                .frame(width: 17, height: 17)
                .accessibilityHidden(true)
            Text(label).foregroundColor(VeilTheme.userCommand)
                .font(.system(size: 13, weight: .semibold))
                .truncationMode(.middle)
        }
        .padding(.leading, 5)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(VeilTheme.userCommand.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
    }
}

struct TimelineCommandText: View {
    @Environment(\.timelineFindQuery) private var query
    let command: TimelineCommand
    let label: AttributedString
    let rest: AttributedString

    var body: some View {
        let title = Text(label).foregroundColor(VeilTheme.userCommand).fontWeight(.semibold)
        if let icon = command.icon {
            let name = String(label.characters)
            let tag = TimelineCommandTag(icon: icon, label: label)
                .lineLimit(query.isEmpty ? 1 : nil)
                .help(Text(verbatim: command.detail.isEmpty ? name : "\(name) — \(command.detail)"))

            // The layout supplies the first separator. Retain additional spaces and line breaks.
            let content = AttributedString(rest[rest.characters.dropFirst().startIndex...])
            if content.characters.isEmpty {
                tag
            } else {
                let prompt = MarkdownFileLinks.decoratedText(content, size: 15).tint(.primary)
                ViewThatFits(in: .horizontal) {
                    if rest.characters.prefix(100).count < 100, !rest.characters.contains(where: \.isNewline) {
                        HStack(spacing: 8) {
                            tag
                            prompt
                        }.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        tag
                        prompt
                    }
                }
            }
        } else {
            let prompt = MarkdownFileLinks.decoratedText(rest, size: 15)
            Text("\(title)\(prompt)").tint(.primary)
        }
    }
}
