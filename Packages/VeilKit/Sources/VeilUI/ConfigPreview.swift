import Foundation

/// Config previews only transform authorized bytes into text and a bounded
/// data tree. Paths, includes, YAML tags, and any contained code remain inert.
enum ConfigPreview {
    static let byteLimit = 512 * 1024
    static let nodeLimit = 20_000
    static let depthLimit = 64

    /// JSONC is JSON with C-style comments and (optionally) trailing commas.
    /// Keep quoted strings intact, and reject duplicate keys rather than
    /// letting Foundation silently choose one value. Keep source unmodified.
    static func json(_ source: String, allowingComments: Bool) throws -> Any {
        guard source.utf8.count <= byteLimit else { throw CocoaError(.fileReadTooLarge) }
        let source = Array(source.utf8)
        var tokens = [Token]()
        var offset = source.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        while offset < source.count {
            let first = source[offset]
            if whitespace(first) { offset += 1; continue }
            let start = offset
            offset += 1
            if first == 34 {
                var closed = false
                while offset < source.count {
                    let byte = source[offset]
                    offset += 1
                    if byte == 34 { closed = true; break }
                    if byte == 92 { offset += 1 }
                }
                guard closed else { throw CocoaError(.fileReadCorruptFile) }
            } else if first == 47, allowingComments, offset < source.count {
                if source[offset] == 47 {
                    while offset < source.count, source[offset] != 10, source[offset] != 13 { offset += 1 }
                    continue
                } else if source[offset] == 42 {
                    offset += 1
                    while offset + 1 < source.count, source[offset] != 42 || source[offset + 1] != 47 {
                        offset += 1
                    }
                    guard offset + 1 < source.count else { throw CocoaError(.fileReadCorruptFile) }
                    offset += 2
                    continue
                }
            } else if !punctuation(first) {
                while offset < source.count, !whitespace(source[offset]), !punctuation(source[offset]),
                      source[offset] != 34, source[offset] != 47 { offset += 1 }
            }
            tokens.append(Token(first: first, range: start..<offset))
            guard tokens.count <= nodeLimit * 4 else { throw CocoaError(.fileReadTooLarge) }
        }

        var stack = [Container]()
        var sanitized = Data()
        sanitized.reserveCapacity(source.count)
        for index in tokens.indices {
            let token = tokens[index]
            let next = tokens.indices.contains(index + 1) ? tokens[index + 1].first : nil
            let previous = index > 0 ? tokens[index - 1].first : nil
            switch token.first {
            case 123, 91: // { [
                guard stack.count < depthLimit else { throw CocoaError(.fileReadTooLarge) }
                stack.append(Container(object: token.first == 123))
            case 125, 93: // } ]
                guard let container = stack.popLast(), container.object == (token.first == 125) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            case 34 where next == 58 && stack.last?.object == true: // "key":
                let encoded = Data(source[token.range])
                guard let key = try JSONSerialization.jsonObject(with: encoded, options: [.fragmentsAllowed]) as? String,
                      stack[stack.count - 1].keys.insert(key).inserted else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            case 44 where allowingComments && (next == 125 || next == 93):
                guard let previous, ![123, 91, 44, 58].contains(previous) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                continue
            default: break
            }
            // Separate token slices: deleting a comment must not join
            // malformed tokens into a valid number or identifier.
            if !sanitized.isEmpty { sanitized.append(32) }
            sanitized.append(contentsOf: source[token.range])
        }
        guard stack.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONSerialization.jsonObject(with: sanitized, options: [.fragmentsAllowed])
    }

    static func propertyList(_ bytes: Data) throws -> Any {
        guard bytes.count <= byteLimit else { throw CocoaError(.fileReadTooLarge) }
        if bytes.starts(with: "bplist00".utf8) {
            // The fixed trailer holds the object count as a big-endian UInt64.
            guard bytes.count >= 40 else { throw CocoaError(.fileReadCorruptFile) }
            let objects = bytes.suffix(24).prefix(8).reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
            guard objects > 0, objects <= UInt64(nodeLimit) else { throw CocoaError(.fileReadTooLarge) }
            return try PropertyListSerialization.propertyList(from: bytes, options: [], format: nil)
        }
        guard var xml = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        // Apple tooling writes this declaration for plist files. Strip only
        // this exact, inert declaration; do not hand any DTD to an XML parser.
        let apple = #"<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">"#
        if let range = xml.range(of: apple) { xml.removeSubrange(range) }
        guard !xml.localizedCaseInsensitiveContains("<!DOCTYPE"), !xml.localizedCaseInsensitiveContains("<!ENTITY"),
              xml.contains("<plist") else { throw CocoaError(.fileReadCorruptFile) }
        try verifyXMLNesting(xml)
        return try PropertyListSerialization.propertyList(from: Data(xml.utf8), options: [], format: nil)
    }

    /// Only check the XML envelope and limits. Foundation remains the plist
    /// grammar parser. Disable external references even without a DTD.
    private static func verifyXMLNesting(_ xml: String) throws {
        let parser = XMLParser(data: Data(xml.utf8))
        let limit = PlistXMLBounds()
        parser.delegate = limit
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse() else { throw CocoaError(limit.exceeded ? .fileReadTooLarge : .fileReadCorruptFile) }
    }

    private static func whitespace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 || byte == 10 || byte == 13 }
    private static func punctuation(_ byte: UInt8) -> Bool { [123, 125, 91, 93, 44, 58].contains(byte) }

    private struct Token {
        let first: UInt8
        let range: Range<Int>
    }

    private struct Container {
        let object: Bool
        var keys: Set<String> = []
    }

    private final class PlistXMLBounds: NSObject, XMLParserDelegate {
        var count = 0
        var depth = 0
        var exceeded = false

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            count += 1
            depth += 1
            if count > ConfigPreview.nodeLimit * 2 || depth > ConfigPreview.depthLimit {
                exceeded = true
                parser.abortParsing()
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            depth -= 1
        }
    }
}
