import Foundation
import VeilProtocol

/// Import adapters use the same Markdown subset as live conversations. Cards
/// remain readable as plain text, including on clients without callout views.
enum HistoryContent {
    typealias Card = HistoryCardKind

    static func card(_ kind: Card, _ body: String) -> String {
        let lines = body.components(separatedBy: .newlines).map { "> " + $0 }
        return (["> [!\(kind.rawValue)]"] + lines).joined(separator: "\n")
    }

    static func file(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let href = url.absoluteString.replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
        let label = url.lastPathComponent.replacingOccurrences(of: "]", with: "\\]")
        return "[\(label)](\(href))"
    }
}
