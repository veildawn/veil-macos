import SwiftUI

/// A completion advertised by the current thread. Only skills supply artwork.
public struct TimelineCommand: Sendable, Equatable {
    let icon: Image?
    let detail: String

    public init(icon: Image?, detail: String) {
        self.icon = icon
        self.detail = detail
    }

    static func match(_ text: String, in commands: [String: Self]) -> (token: String, command: Self)? {
        guard text.hasPrefix("/"), !commands.isEmpty else { return nil }
        let token = text.prefix { !$0.isWhitespace }
        let name = token.dropFirst()
        guard !name.isEmpty, !name.contains("/"), let command = commands[name.lowercased()] else { return nil }
        return (String(token), command)
    }
}

public extension EnvironmentValues {
    @Entry var timelineCommands: [String: TimelineCommand] = [:]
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
            let tag = HStack(spacing: 5) {
                icon.resizable().interpolation(.high).scaledToFit()
                    .frame(width: 17, height: 17)
                    .accessibilityHidden(true)
                title.font(.system(size: 13))
                    .lineLimit(query.isEmpty ? 1 : nil)
                    .truncationMode(.middle)
            }
            .padding(.leading, 5)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .background(VeilTheme.userCommand.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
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
