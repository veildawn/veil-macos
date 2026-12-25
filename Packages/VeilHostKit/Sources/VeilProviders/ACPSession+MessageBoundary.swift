import Foundation

extension ACPSession {
    static func advanceMessageBoundary(with text: String, backtickParity: inout Bool, endsNewline: inout Bool, previousBoundary: Bool) -> Bool {
        for character in text where character == "`" { backtickParity.toggle() }
        let prevEndedNewline = endsNewline
        endsNewline = text.last == "\n" || text.last == "\r"
        if backtickParity { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("\n\n") || text.hasSuffix("\r\n\r\n")
            || (prevEndedNewline && (text.hasPrefix("\n") || text.hasPrefix("\r\n")) && trimmed.isEmpty) {
            return true
        }
        guard let last = trimmed.last else { return previousBoundary }
        if ["。", "！", "？", "!", "?"].contains(last) { return true }
        if last == ".", trimmed.count >= 2 {
            let prev = trimmed[trimmed.index(before: trimmed.index(before: trimmed.endIndex))]
            return prev != "." && !prev.isNumber && (prev.isLetter || [")", "\"", "”", "'", "’", "`", "]"].contains(prev))
        }
        return false
    }

    static func startsNewParagraph(_ text: String, previousEndedNewline: Bool) -> Bool {
        text.hasPrefix("\n\n") || text.hasPrefix("\r\n\r\n")
            || (previousEndedNewline && (text.hasPrefix("\n") || text.hasPrefix("\r\n")))
    }
}
