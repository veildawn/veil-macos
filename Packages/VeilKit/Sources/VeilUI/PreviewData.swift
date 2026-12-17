import Foundation

public enum FileReaderKind: Sendable {
    case markdown, csv, tsv, json, jsonLines, html, mermaid, math
    case pdf, media, office, archive, database

    public init?(_ path: String) {
        switch (path as NSString).pathExtension.lowercased() {
        case "md", "markdown", "mdown", "mkd", "mdx": self = .markdown
        case "csv": self = .csv
        case "tsv": self = .tsv
        case "json", "geojson": self = .json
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

    public init(json: String, lines: Bool) throws {
        func parse(_ text: String) throws -> Any {
            try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        }
        let root: Any
        if lines { root = try json.split(whereSeparator: \.isNewline).map { try parse(String($0)) } }
        else { root = try parse(json) }
        var remaining = 20_000
        self = try Self(root, label: "$", path: "$", depth: 0, remaining: &remaining)
    }

    private init(_ item: Any, label: String, path: String, depth: Int, remaining: inout Int) throws {
        guard depth < 64, remaining > 0, path.utf8.count <= 4096 else { throw CocoaError(.fileReadTooLarge) }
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
        } else if let number = item as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            value = number.stringValue
            children = nil
        } else {
            value = String(decoding: try JSONSerialization.data(withJSONObject: item, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
            children = nil
        }
    }
}
