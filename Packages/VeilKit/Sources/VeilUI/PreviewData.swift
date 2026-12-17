import Foundation

public enum FileReaderKind: Sendable {
    case markdown, csv, tsv, json, jsonComments, propertyList, jsonLines, html, mermaid, math
    case pdf, media, office, archive, database

    public init?(_ path: String) {
        let name = (path as NSString).lastPathComponent.lowercased()
        if name == "tsconfig.json" || name == "jsconfig.json" || (name.hasPrefix("tsconfig.") && name.hasSuffix(".json")) {
            self = .jsonComments
            return
        }
        if name == "package.resolved" {
            self = .json
            return
        }
        switch (name as NSString).pathExtension {
        case "md", "markdown", "mdown", "mkd", "mdx": self = .markdown
        case "csv": self = .csv
        case "tsv": self = .tsv
        case "json", "geojson", "xcstrings": self = .json
        case "jsonc": self = .jsonComments
        case "plist", "entitlements", "stringsdict": self = .propertyList
        case "jsonl", "ndjson": self = .jsonLines
        case "html", "htm": self = .html
        case "mmd", "mermaid": self = .mermaid
        case "tex": self = .math
        case "pdf": self = .pdf
        case "mov", "mp4", "m4v", "webm", "avi", "mkv", "mpg", "mpeg",
             "mp3", "m4a", "wav", "aac", "aiff", "aif", "flac", "caf", "ogg", "opus": self = .media
        case "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "key", "numbers", "rtf": self = .office
        case "zip": self = .archive
        case "db", "db3", "sqlite", "sqlite3": self = .database
        default: return nil
        }
    }

    /// Source highlighting is independent of structured preview support.
    public static func sourceLanguage(for path: String) -> String {
        switch FileReaderKind(path) {
        case .json: return "json"
        case .jsonComments: return "jsonc"
        case .propertyList: return "xml"
        default:
            let name = (path as NSString).lastPathComponent.lowercased()
            let ext = (name as NSString).pathExtension
            if name == "makefile" || name == "dockerfile" { return name }
            if ["xsl", "xsd", "xib", "storyboard", "xcscheme", "xcworkspacedata"].contains(ext) { return "xml" }
            return ext == "yml" ? "yaml" : ext
        }
    }

    public var hasSource: Bool {
        switch self {
        case .pdf, .media, .office, .archive, .database: false
        default: true
        }
    }
}

public struct PreviewTable: Sendable {
    public let columns: [String]
    public let rows: [[String]]
    public let truncated: Bool

    public init(columns: [String], rows: [[String]], truncated: Bool = false) {
        self.columns = columns
        self.rows = rows
        self.truncated = truncated
    }

    /// Preserve multiline fields, doubled quotes and ragged rows. Swift treats CRLF as one Character.
    public init?(source: String, separator: Character) {
        var records = [[String]]()
        var row = [String]()
        var field = ""
        var quoted = false
        var closed = false
        var truncated = false
        var cells = 0
        for c in source.dropFirst(source.first == "\u{feff}" ? 1 : 0) {
            if records.count > 10_000 || cells > 100_000 {
                truncated = true
                break
            }
            if quoted {
                if c == "\"" { quoted = false; closed = true } else { field.append(c) }
            } else if c == separator || c.isNewline {
                row.append(field)
                guard row.count <= 256 else { return nil }
                field = ""
                closed = false
                if c.isNewline {
                    cells += row.count
                    records.append(row)
                    row = []
                }
            } else if c == "\"" && (field.isEmpty || closed) {
                if closed { field.append(c) }
                quoted = true
                closed = false
            } else {
                guard !closed else { return nil }
                field.append(c)
            }
        }
        guard !quoted, row.count < 256 else { return nil }
        if !field.isEmpty || !row.isEmpty || closed { records.append(row + [field]) }
        guard var headers = records.first, let count = records.map(\.count).max() else { return nil }
        while headers.count < count { headers.append("") }
        self.init(columns: headers, rows: Array(records.dropFirst()), truncated: truncated)
    }
}

public struct PreviewNode: Sendable, Identifiable {
    public var id: String { path }
    public let path: String
    public let label: String
    public let value: String
    public let children: [Self]?

    public init(json: String, lines: Bool = false, allowingComments: Bool = false) throws {
        guard json.utf8.count <= ConfigPreview.byteLimit else { throw CocoaError(.fileReadTooLarge) }
        let root: Any
        if lines {
            let records = json.split(whereSeparator: \.isNewline)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard records.count < ConfigPreview.nodeLimit else { throw CocoaError(.fileReadTooLarge) }
            root = try records.map { try ConfigPreview.json(String($0), allowingComments: false) }
        } else {
            root = try ConfigPreview.json(json, allowingComments: allowingComments)
        }
        var remaining = ConfigPreview.nodeLimit
        self = try Self(root, label: "$", path: "$", depth: 0, remaining: &remaining)
    }

    public init(propertyList: Data) throws {
        let root = try ConfigPreview.propertyList(propertyList)
        var remaining = ConfigPreview.nodeLimit
        self = try Self(root, label: "$", path: "$", depth: 0, remaining: &remaining)
    }

    private init(_ item: Any, label: String, path: String, depth: Int, remaining: inout Int) throws {
        guard depth < ConfigPreview.depthLimit, remaining > 0, path.utf8.count <= 4096 else { throw CocoaError(.fileReadTooLarge) }
        remaining -= 1
        self.path = path
        self.label = label
        if let dict = item as? [String: Any] {
            value = "{ \(dict.count) }"
            children = try dict.keys.sorted().map { key in
                let escaped = String(decoding: try JSONEncoder().encode(key), as: UTF8.self)
                return try Self(dict[key]!, label: key, path: path + "[\(escaped)]", depth: depth + 1, remaining: &remaining)
            }
        } else if let array = item as? [Any] {
            value = "[ \(array.count) ]"
            children = try array.enumerated().map { i, child in
                try Self(child, label: "[\(i)]", path: path + "[\(i)]", depth: depth + 1, remaining: &remaining)
            }
        } else {
            children = nil
            if let number = item as? NSNumber {
                value = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
            } else if let date = item as? Date {
                value = date.formatted(.iso8601)
            } else if let data = item as? Data {
                value = "<\(data.count) B>"
            } else if item is String || item is NSNull {
                value = String(decoding: try JSONSerialization.data(withJSONObject: item, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
            } else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }
}
