import AppKit
import SwiftUI

/// Who said a message in a team chat (MA-50): a member with an avatar, or a
/// member that has since left the team.
public struct MessageAuthor: Sendable, Equatable {
    public var name: String
    /// MemberAvatarStyle token and an sRGB hex colour.
    public var glyph: String
    public var color: String
    /// The member is no longer in the team.
    public var removed = false

    public init(name: String, glyph: String = "", color: String = "", removed: Bool = false) {
        self.name = name
        self.glyph = glyph
        self.color = color
        self.removed = removed
    }

    public var removedLabel: String? {
        removed ? VeilLabels.string("team.member.removed") : nil
    }

    /// The colour of an avatar, or nil when it is not written as "#RRGGBB".
    public var tintColor: Color? {
        let hex = color.hasPrefix("#") ? String(color.dropFirst()) : ""
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

/// The line above a member's first message in a turn: avatar and name.
public struct MessageAuthorView: View {
    let author: MessageAuthor

    let active: Bool

    public init(_ author: MessageAuthor, active: Bool = false) {
        self.active = active
        self.author = author
    }

    public var body: some View {
        HStack(spacing: 8) {
            MemberAvatarView(author, size: 22, active: active)
            Text(verbatim: author.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
            if let label = author.removedLabel {
                Text(verbatim: label)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

public struct ChatGrouping: Equatable, Sendable {
    public var continues = false
    public var hasNext = false
    public init() {}

    public enum Speaker: Equatable, Sendable {
        case user
        case member(String)
    }

    /// A nil speaker is a barrier, e.g. a tool, quoted request, or task result.
    public static func groups(_ messages: [(id: String, speaker: Speaker?, ms: Int64, separator: Bool)],
                              calendar: Calendar = .current) -> [String: Self] {
        var result: [String: Self] = [:]
        for (prior, next) in zip(messages, messages.dropFirst()) {
            guard let speaker = next.speaker, speaker == prior.speaker, !next.separator,
                  prior.ms > 0, next.ms >= prior.ms, next.ms - prior.ms < 180_000,
                  calendar.isDate(Date(timeIntervalSince1970: Double(prior.ms) / 1000),
                                  inSameDayAs: Date(timeIntervalSince1970: Double(next.ms) / 1000)) else { continue }
            result[prior.id, default: Self()].hasNext = true
            result[next.id, default: Self()].continues = true
        }
        return result
    }
}

public struct ChatDateDivider: View {
    let label: String
    let isDay: Bool

    public init(label: String, isDay: Bool) {
        self.label = label
        self.isDay = isDay
    }

    public var body: some View {
        HStack(spacing: 12) {
            if isDay { DividerLine() }
            Text(verbatim: label)
                .font(.system(size: 11.5, weight: isDay ? .medium : .regular))
                .foregroundStyle(VeilTheme.chatInk)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            if isDay { DividerLine() }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, isDay ? 12 : 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(.isHeader)
    }

    private struct DividerLine: View {
        @Environment(\.displayScale) private var scale
        var body: some View { Rectangle().fill(VeilTheme.separator).frame(height: 1 / scale) }
    }
}
