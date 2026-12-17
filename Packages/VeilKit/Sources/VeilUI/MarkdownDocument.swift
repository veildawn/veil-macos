import Foundation

/// A bounded, native interpretation of documentation Markdown. The shared
/// chat parser remains unchanged; no HTML is sent to a browser or importer.
public struct MarkdownDocument: Sendable {
    let blocks: [Block]
    public let headings: [Heading]

    public struct Heading: Equatable, Sendable {
        public let index: Int
        public let title: String
        public let anchor: String
        public let level: Int
    }

    indirect enum Block: Equatable, Sendable {
        case markdown(MarkdownBlock)
        case text([Run], level: Int? = nil, centered: Bool = false)
        case image(Asset, centered: Bool = false)
        case disclosure([Run], [Block], expanded: Bool)
    }

    struct Asset: Equatable, Sendable {
        let source: String
        let alt: String
        let width: Int?
    }

    struct Run: Equatable, Sendable {
        var text: String
        var style: Style = []
        var href: String?
        var markdown = false
    }

    struct Style: OptionSet, Equatable, Sendable {
        let rawValue: UInt8
        static let bold = Self(rawValue: 1)
        static let italic = Self(rawValue: 2)
        static let code = Self(rawValue: 4)
        static let strike = Self(rawValue: 8)
        static let small = Self(rawValue: 16)
        static let sub = Self(rawValue: 32)
        static let sup = Self(rawValue: 64)
    }

    public init(_ source: String) {
        let native = MarkdownParser.blocks(source)
        var pending: [(label: [Run], expanded: Bool, body: [Block])] = []
        var result: [Block] = []
        var html = HTML.State()
        for block in native {
            var output: [Block]
            if case let .paragraph(text) = block {
                if html.ignoredElement == nil, let open = HTML.disclosure(text), pending.count < 12 {
                    pending.append((label: open.label, expanded: open.expanded, body: []))
                    if open.rest.lowercased().hasSuffix("</details>") {
                        let body = String(open.rest.dropLast("</details>".count))
                        let section = Block.disclosure(open.label, HTML.blocks(body), expanded: open.expanded)
                        _ = pending.popLast()
                        if pending.isEmpty { result.append(section) }
                        else { pending[pending.count - 1].body.append(section) }
                    } else if !open.rest.isEmpty {
                        pending[pending.count - 1].body += HTML.blocks(open.rest)
                    }
                    continue
                }
                if html.ignoredElement == nil, text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "</details>",
                   let closed = pending.popLast() {
                    output = [.disclosure(closed.label, closed.body, expanded: closed.expanded)]
                } else {
                    output = HTML.blocks(text, state: &html)
                }
            } else {
                output = html.ignoredElement == nil ? [.markdown(block)] : []
            }
            if pending.isEmpty { result += output }
            else { pending[pending.count - 1].body += output }
        }
        while let open = pending.popLast() {
            let block = Block.disclosure(open.label, open.body, expanded: open.expanded)
            if pending.isEmpty { result.append(block) }
            else { pending[pending.count - 1].body.append(block) }
        }
        blocks = result

        var used: Set<String> = []
        var nextSuffix: [String: Int] = [:]
        headings = result.enumerated().compactMap { index, block in
            let level: Int
            let title: String
            switch block {
            case let .markdown(.heading(value, markdown)):
                level = value
                title = Self.headingText(markdown)
            case let .text(runs, value?, _):
                level = value
                title = runs.map { $0.markdown ? Self.headingText($0.text) : $0.text }.joined()
            default: return nil
            }
            let base = Self.slug(title)
            guard !base.isEmpty else { return nil }
            var candidate = base
            var suffix = nextSuffix[base, default: 1]
            while used.contains(candidate) {
                candidate = "\(base)-\(suffix)"
                suffix += 1
            }
            used.insert(candidate)
            nextSuffix[base] = suffix
            return Heading(index: index, title: title, anchor: candidate, level: level)
        }
    }

    public func anchorIndex(_ fragment: String) -> Int? {
        headings.first { $0.anchor == fragment || $0.anchor == fragment.lowercased() }?.index
    }

    private static func headingText(_ source: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnly)
        return (try? AttributedString(markdown: source, options: options)).map { String($0.characters) } ?? source
    }

    static func slug(_ source: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.nonBaseCharacters)
        return String(String.UnicodeScalarView(source.lowercased().unicodeScalars
            .filter { allowed.contains($0) || $0 == "-" || $0 == "_" || CharacterSet.whitespaces.contains($0) }))
            .replacingOccurrences(of: " ", with: "-")
    }
}

private extension MarkdownDocument {
    enum HTML {
        struct Tag {
            let name: String
            let closing: Bool
            let attributes: [String: String]
        }

        // Tokenize quoted attribute values and ignore Markdown escapes and
        // inline code spans before recognizing any tag. Unknown tags stay text.
        static let tokens = try! NSRegularExpression(pattern:
            #"\\.|(?<!\x60)(\x60++)[\s\S]*?(?<!\x60)\1(?!\x60)|<!--[\s\S]*?-->|<(/?)([a-zA-Z][a-zA-Z0-9-]*)(?=[\s/>])((?:"[^"]*"|'[^']*'|[^'">])*)>"#)
        static let attributes = try! NSRegularExpression(pattern: #"([a-zA-Z][a-zA-Z0-9_-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>]+)))?"#)
        static let entities = try! NSRegularExpression(pattern: #"&(#x[0-9a-fA-F]{1,6}|#[0-9]{1,7}|[a-zA-Z]{2,8});"#)
        static let details = try! NSRegularExpression(pattern: #"(?is)^\s*<details(?:\s+([^>]*))?>\s*<summary\s*>(.*?)</summary\s*>(.*)$"#)
        static let named: [String: Character] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
                                                  "nbsp": "\u{00a0}", "middot": "·", "copy": "©", "ndash": "–", "mdash": "—"]

        static func decode(_ text: String) -> String {
            guard text.contains("&") else { return text }
            let result = NSMutableString(string: text)
            for match in entities.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let key = String(text[range])
                let value: String?
                if key.hasPrefix("#") {
                    let hex = key.hasPrefix("#x")
                    if let scalar = UInt32(key.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10).flatMap(UnicodeScalar.init),
                       !CharacterSet.controlCharacters.contains(scalar) { value = String(scalar) }
                    else { value = nil }
                } else {
                    value = named[key].map(String.init)
                }
                if let value { result.replaceCharacters(in: match.range, with: value) }
            }
            return result as String
        }

        static func parseAttributes(_ text: String) -> [String: String] {
            let allowed: Set<String> = ["href", "align", "src", "alt", "width", "open"]
            var values: [String: String] = [:]
            attributes.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, _ in
                guard let match, let key = Range(match.range(at: 1), in: text).map({ text[$0].lowercased() }),
                      allowed.contains(key), values[key] == nil else { return }
                let value = (2...4).compactMap { Range(match.range(at: $0), in: text) }.first
                values[key] = value.map { decode(String(text[$0])) } ?? ""
            }
            return values
        }

        static func disclosure(_ text: String) -> (label: [Run], expanded: Bool, rest: String)? {
            guard text.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("<details"),
                  let match = details.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let summary = Range(match.range(at: 2), in: text), let rest = Range(match.range(at: 3), in: text)
            else { return nil }
            let label = blocks(String(text[summary]), forceInline: true).flatMap { block -> [Run] in
                if case let .text(runs, _, _) = block { return runs }
                return []
            }
            return (label, Range(match.range(at: 1), in: text)
                .map { parseAttributes(String(text[$0]))["open"] != nil } ?? false,
                    String(text[rest]).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        struct State {
            var ignoredElement: String?
            var containers: [String] = []
        }

        static let unsupportedElements: Set<String> = ["script", "style", "iframe", "object", "template", "svg", "math", "noscript"]

        static func blocks(_ source: String, forceInline: Bool = false) -> [Block] {
            var state = State()
            return blocks(source, forceInline: forceInline, state: &state)
        }

        static func blocks(_ source: String, forceInline: Bool = false, state: inout State) -> [Block] {
            guard state.ignoredElement != nil || !state.containers.isEmpty || source.contains("<") || forceInline else {
                return [.markdown(.paragraph(source))]
            }
            var output: [Block] = []
            var runs: [Run] = []
            var containers = state.containers
            var ignoredElement = state.ignoredElement
            defer {
                state.containers = containers
                state.ignoredElement = ignoredElement
            }
            var inline: [(name: String, style: Style, href: String?)] = []
            var level: Int?
            var converted = forceInline || ignoredElement != nil || containers.last == "center"
            var cursor = source.startIndex

            func add(_ text: String, markdown: Bool = false) {
                // HTML's soft newlines collapse; explicit <br> is added unmodified.
                let value = markdown && containers.isEmpty && inline.isEmpty ? text :
                    text.replacingOccurrences(of: #"\s*[\n\r]+\s*"#, with: " ", options: .regularExpression)
                guard !value.isEmpty else { return }
                if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, runs.isEmpty { return }
                runs.append(Run(text: value, style: inline.reduce(into: []) { $0.formUnion($1.style) },
                                href: inline.last(where: { $0.href != nil })?.href, markdown: markdown))
            }
            func flush() {
                guard !runs.isEmpty else { return }
                output.append(.text(runs, level: level, centered: containers.last == "center"))
                runs = []
            }

            func read(_ match: NSTextCheckingResult, _ group: Int) -> String? {
                Range(match.range(at: group), in: source).map { String(source[$0]) }
            }

            for match in tokens.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                guard let range = Range(match.range, in: source) else { continue }
                if ignoredElement == nil {
                    add(String(source[cursor..<range.lowerBound]), markdown: inline.isEmpty && containers.isEmpty && level == nil)
                }
                cursor = range.upperBound
                if let ignored = ignoredElement {
                    if read(match, 2) == "/", read(match, 3)?.lowercased() == ignored { ignoredElement = nil }
                    continue
                }
                guard let name = read(match, 3)?.lowercased() else {
                    if source[range].hasPrefix("<!--") { converted = true; continue }
                    add(String(source[range]), markdown: true)
                    continue
                }
                if unsupportedElements.contains(name) {
                    converted = true
                    if read(match, 2) != "/", !source[range].hasSuffix("/>") { ignoredElement = name }
                    continue
                }
                let tag = Tag(name: name, closing: read(match, 2) == "/", attributes: parseAttributes(read(match, 4) ?? ""))
                let heading = tag.name.count == 2 && tag.name.first == "h" ? tag.name.last?.wholeNumberValue : nil
                if tag.name == "div" || tag.name == "center" {
                    converted = true
                    flush()
                    if tag.closing {
                        _ = containers.popLast()
                    } else if containers.count < 24 {
                        containers.append(tag.name == "center" || tag.attributes["align"]?.lowercased() == "center" ?
                                          "center" : (containers.last ?? "left"))
                    }
                } else if tag.name == "p" || heading.map({ (1...6).contains($0) }) == true {
                    converted = true
                    flush()
                    level = tag.closing ? nil : heading
                } else if tag.name == "img" && !tag.closing, let source = tag.attributes["src"] {
                    converted = true
                    flush()
                    let width = tag.attributes["width"].flatMap(Int.init).flatMap { $0 > 0 ? min($0, 1024) : nil }
                    output.append(.image(.init(source: source, alt: tag.attributes["alt"] ?? "", width: width),
                                         centered: containers.last == "center"))
                } else if tag.name == "br", !tag.closing {
                    converted = true
                    runs.append(Run(text: "\n"))
                } else if ["strong", "b", "em", "i", "s", "del", "sub", "sup", "small", "code", "kbd", "a"].contains(tag.name) {
                    converted = true
                    if tag.closing {
                        if let last = inline.lastIndex(where: { $0.name == tag.name }) { inline.removeSubrange(last...) }
                    } else if inline.count < 24 {
                        let style: Style = switch tag.name {
                        case "b", "strong": .bold
                        case "em", "i": .italic
                        case "s", "del": .strike
                        case "sub": [.small, .sub]
                        case "sup": [.small, .sup]
                        case "small": .small
                        case "code", "kbd": .code
                        default: []
                        }
                        inline.append((tag.name, style, tag.name == "a" ? tag.attributes["href"] : nil))
                    }
                } else {
                    add(String(source[range]))
                }
            }
            guard converted else { return [.markdown(.paragraph(source))] }
            if ignoredElement == nil {
                add(String(source[cursor...]), markdown: inline.isEmpty && containers.isEmpty && level == nil)
            }
            flush()
            return output.map { block in
                guard case let .text(runs, level, centered) = block else { return block }
                return .text(runs.map { run in
                    var result = run
                    // Foundation decodes entities when running Markdown.
                    if !run.markdown { result.text = decode(run.text) }
                    return result
                }, level: level, centered: centered)
            }
        }
    }
}
