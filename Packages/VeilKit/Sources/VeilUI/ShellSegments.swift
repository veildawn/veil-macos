import Foundation

/// One simple command of a shell script and the operator that follows it.
struct ShellSegment: Equatable, Sendable {
    enum Joint: Sendable { case and, or, pipe, sequence, end }
    var words: [String]
    var joint: Joint
}

/// Splits a script into simple commands for classification. Quoted text,
/// heredoc bodies, comments and redirections never start a command, and
/// `sh -c '…'` wrappers are replaced by the script they run.
enum ShellSegments {
    private static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash"]

    static func parse(_ script: String) -> [ShellSegment] {
        parse(script, depth: 0)
    }

    private static func parse(_ script: String, depth: Int) -> [ShellSegment] {
        let chars = Array(script)
        var segments: [ShellSegment] = []
        var words: [String] = []
        var word = ""
        var inWord = false
        var dropNextWord = false
        var heredocs: [(delimiter: String, stripsTabs: Bool)] = []
        var i = 0

        func endWord() {
            guard inWord else { return }
            if dropNextWord { dropNextWord = false } else { words.append(word) }
            word = ""
            inWord = false
        }

        func endSegment(_ joint: ShellSegment.Joint) {
            endWord()
            dropNextWord = false
            guard !words.isEmpty else { return }
            segments.append(ShellSegment(words: words, joint: joint))
            words = []
        }

        func skipRedirection() {
            // A leading descriptor such as the 2 in `2>&1` belongs to the operator.
            if inWord, word.allSatisfy(\.isNumber) {
                word = ""
                inWord = false
            } else {
                endWord()
            }
            if i < chars.count, chars[i] == "&" { i += 1 }
            while i < chars.count, chars[i] == "<" || chars[i] == ">" { i += 1 }
            if i < chars.count, chars[i] == "&" || chars[i] == "|" { i += 1 }
            dropNextWord = true
        }

        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

            if c.isNewline {
                endSegment(.sequence)
                i += 1
                for doc in heredocs {
                    while i < chars.count {
                        var line = ""
                        while i < chars.count, !chars[i].isNewline {
                            line.append(chars[i])
                            i += 1
                        }
                        i += 1
                        if doc.stripsTabs { line = String(line.drop { $0 == "\t" }) }
                        if line == doc.delimiter { break }
                    }
                }
                heredocs = []
                continue
            }

            switch c {
            case "\\":
                if let next, !next.isNewline {
                    word.append(next)
                    inWord = true
                }
                i += 2
            case "'":
                inWord = true
                i += 1
                while i < chars.count, chars[i] != "'" {
                    word.append(chars[i])
                    i += 1
                }
                i += 1
            case "\"":
                inWord = true
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    if chars[i] == "\\", i + 1 < chars.count {
                        let escaped = chars[i + 1]
                        if "\"\\$`".contains(escaped) {
                            word.append(escaped)
                        } else if !escaped.isNewline {
                            word.append(chars[i])
                            word.append(escaped)
                        }
                        i += 2
                    } else {
                        word.append(chars[i])
                        i += 1
                    }
                }
                i += 1
            case "`":
                inWord = true
                word.append(c)
                i += 1
                while i < chars.count, chars[i] != "`" {
                    word.append(chars[i])
                    i += 1
                }
                if i < chars.count { word.append("`") }
                i += 1
            case "$" where next == "(":
                // Substituted output is an argument, never a command of its own.
                inWord = true
                word.append(c)
                i += 1
                var nesting = 0
                repeat {
                    if chars[i] == "(" { nesting += 1 } else if chars[i] == ")" { nesting -= 1 }
                    word.append(chars[i])
                    i += 1
                } while i < chars.count && nesting > 0
            case "#" where !inWord:
                while i < chars.count, !chars[i].isNewline { i += 1 }
            case " ", "\t":
                endWord()
                i += 1
            case ";", "(", ")":
                endSegment(.sequence)
                i += 1
            case "&":
                if next == "&" {
                    endSegment(.and)
                    i += 2
                } else if next == ">" {
                    skipRedirection()
                } else {
                    endSegment(.sequence)
                    i += 1
                }
            case "|":
                if next == "|" {
                    endSegment(.or)
                    i += 2
                } else {
                    endSegment(.pipe)
                    i += next == "&" ? 2 : 1
                }
            case "<" where next == "<" && !(i + 2 < chars.count && chars[i + 2] == "<"):
                i += 2
                var stripsTabs = false
                if i < chars.count, chars[i] == "-" {
                    stripsTabs = true
                    i += 1
                }
                while i < chars.count, chars[i] == " " || chars[i] == "\t" { i += 1 }
                var delimiter = ""
                while i < chars.count, !chars[i].isWhitespace, !";|&()<>".contains(chars[i]) {
                    if !"'\"\\".contains(chars[i]) { delimiter.append(chars[i]) }
                    i += 1
                }
                if !delimiter.isEmpty { heredocs.append((delimiter, stripsTabs)) }
            case "<", ">":
                skipRedirection()
            default:
                word.append(c)
                inWord = true
                i += 1
            }
        }
        endSegment(.end)
        if !segments.isEmpty { segments[segments.count - 1].joint = .end }

        guard depth < 2 else { return segments }
        return segments.flatMap { segment -> [ShellSegment] in
            guard let script = wrappedScript(segment.words) else { return [segment] }
            var inner = parse(script, depth: depth + 1)
            guard !inner.isEmpty else { return [segment] }
            inner[inner.count - 1].joint = segment.joint
            return inner
        }
    }

    private static func wrappedScript(_ words: [String]) -> String? {
        var index = 0
        if let first = words.first, (first as NSString).lastPathComponent == "env" { index = 1 }
        guard index < words.count, shells.contains((words[index] as NSString).lastPathComponent) else { return nil }
        let arguments = words[(index + 1)...]
        guard let flag = arguments.firstIndex(where: { word in
            word.hasPrefix("-") && !word.hasPrefix("--") && word.contains("c")
                && word.dropFirst().allSatisfy { $0.isASCII && $0.isLetter }
        }), flag + 1 < words.count else { return nil }
        return words[flag + 1]
    }
}
