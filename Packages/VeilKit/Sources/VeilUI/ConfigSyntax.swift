import SwiftUI

/// Syntax coloring only; in particular, YAML/TOML/INI are shown as source,
/// not as a guessed key/value tree. The original text is never rewritten.
enum ConfigSyntax {
    private static let quoted = #"(?<literal>"(?:\\.|[^"\\\r\n])*"|'(?:''|[^'\r\n])*')"#
    private static let number = #"(?<number>(?<![\w./])[-+]?\d+(?:[._]\d+)*(?![\w./]))"#
    private static let boolean = #"(?<literalValue>(?<![\w.-])(?:true|false|null)(?![\w.-]))"#
    private static let yaml = regex([
        #"(?<directive>^[ \t]*(?:---|\.\.\.)(?=[ \t]*(?:#|$))|^%[^\r\n]*)"#,
        #"^[ \t]*(?:-[ \t]+)?(?<key>"(?:\\.|[^"\\\r\n])*"|'(?:''|[^'\r\n])*'|[A-Za-z0-9_\p{L}][-\w. /]*?)(?=:[ \t]|:$)"#,
        #"(?<comment>(?:^|(?<=[\s,\[\]{}]))[#][^\r\n]*)"#, quoted,
        #"(?<reference>(?:[&*][-\w.]+|![\w./:-]+))"#, boolean, number,
    ])
    private static let toml = regex([
        #"^[ \t]*(?<directive>\[{1,2}[^\r\n]*?\]{1,2})(?=[ \t]*(?:#|$))"#,
        #"^[ \t]*(?<key>"(?:\\.|[^"\\\r\n])*"|'[^'\r\n]*'|[-\w.]+)(?=[ \t]*=)"#,
        #"(?<comment>#[^\r\n]*)"#,
        #"(?<multiline>"""[\s\S]*?"""|'''[\s\S]*?''')"#, quoted, boolean, number,
    ])
    private static let ini = regex([
        #"^[ \t]*(?<directive>\[[^\r\n\]]+\])"#,
        #"^[ \t]*(?<key>[-\w.][-\w. ]*?)(?=[ \t]*[=:])"#,
        #"(?<comment>(?:^|(?<=[ \t]))[;#!][^\r\n]*)"#, quoted, boolean, number,
    ])
    private static let json = regex([
        #"(?<comment>//[^\r\n]*|/\*[\s\S]*?(?:\*/|\z))"#,
        #"(?<key>"(?:\\.|[^"\\\r\n])*")(?=[ \t\r\n]*:)"#,
        quoted, boolean, number,
    ])
    private static let xml = regex([
        #"(?<comment><!--[\s\S]*?(?:-->|\z))"#,
        #"(?<directive></?[A-Za-z_:][-.\w:]*|/?>|<\?[A-Za-z]+|\?>)"#,
        #"(?<key>[A-Za-z_:][-.\w:]*)(?=[ \t]*=)"#, quoted,
    ])

    private static func regex(_ alternatives: [String]) -> NSRegularExpression {
        try! NSRegularExpression(pattern: "(?m)" + alternatives.joined(separator: "|"))
    }

    static func highlight(_ source: String, language: String?) -> AttributedString? {
        let rule: NSRegularExpression? = switch language {
        case "yaml", "yml": yaml
        case "toml": toml
        case "ini", "properties", "conf", "cfg": ini
        case "json", "jsonc", "json5": json
        case "xml", "plist", "entitlements", "stringsdict": xml
        default: nil
        }
        guard let rule else { return nil }
        var output = AttributedString()
        var start = source.startIndex
        rule.enumerateMatches(in: source, range: NSRange(source.startIndex..., in: source)) { match, _, _ in
            guard let match, let range = Range(match.range, in: source) else { return }
            let style: [(String, Color)] = [
                ("key", VeilTheme.link), ("comment", VeilTheme.secondaryText),
                ("literal", VeilTheme.added), ("literalValue", .purple), ("multiline", VeilTheme.added),
                ("number", VeilTheme.warning), ("directive", .purple), ("reference", .purple),
            ]
            let emphasis = style.compactMap { name, color in
                Range(match.range(withName: name), in: source).map { ($0, color) }
            }.first
            if let (target, color) = emphasis {
                if start < target.lowerBound { output.append(AttributedString(String(source[start..<target.lowerBound]))) }
                var token = AttributedString(String(source[target]))
                token.foregroundColor = color
                output.append(token)
                start = target.upperBound
            } else {
                if start < range.upperBound { output.append(AttributedString(String(source[start..<range.upperBound]))) }
                start = range.upperBound
            }
        }
        if start < source.endIndex { output.append(AttributedString(String(source[start...]))) }
        return output
    }
}
