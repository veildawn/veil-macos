import Darwin
import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

public typealias HistoryImportSource = HistorySource

extension ImportedMessage {
    func sameContent(as other: Self) -> Bool {
        speaker == other.speaker && text == other.text && answers == other.answers && attachments == other.attachments
    }

    func dated(_ date: Date?) -> Self {
        var copy = self
        copy.recordedAt = date
        return copy
    }
}

public struct HistorySessionCandidate: Sendable, Equatable {
    public var source: HistoryImportSource
    public var sessionID: String
    var selectionID: String { source.rawValue + ":" + sessionID }
    public var filePath: String
    public var projectPath: String?
    public var title: String
    public var updatedAt: Date
    public var messageCount: Int
    var messages: [ImportedMessage]
    var imageRecords: [Int: HistoryImageRecord] = [:]
    var legacyRows: [ImportedMessage] = []
    var legacyOffsets: [Int] = []
    var nativeID = false
    var incomplete = false
    var ambiguous = false
    var codexBase: CodexPageBoundary?
    var prefixPage: CodexPrefixPage?
    func starts(with other: Self) -> Bool {
        guard messages.starts(with: other.messages, by: { $0.sameContent(as: $1) }) else { return false }
        let prefixImages = imageRecords.filter { $0.key < other.messageCount }
        return prefixImages.mapValues(\.digest) == other.imageRecords.mapValues(\.digest)
    }

    public var transcriptPreview: String {
        messages.map { "[\($0.speaker)] \($0.text)" }.joined(separator: "\n\n")
    }
}

/// Scans and imports local conversation transcripts (ONB-18).
/// Strictly complies with C2: only JSONL transcripts (including Zstandard archives) and local
/// session databases are read; credentials, tokens, and auth configs are never touched.
public enum HistoryImporter {
    struct Cache {
        struct Entry {
            let modified: Date
            let size: Int
            let changed: timespec
            let inode: ino_t
            let candidate: HistorySessionCandidate?
        }
        var entries: [String: Entry] = [:]
    }

    /// Keep independent source quotas so a busy desktop client cannot bury CLI sessions.
    public static func scan(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        limit: Int = HistorySource.scanLimit
    ) -> [HistorySessionCandidate] {
        var cache = Cache()
        return scan(homeDirectory: homeDirectory, limit: limit, cache: &cache)
    }

    static func scan(homeDirectory: String, limit: Int, cache: inout Cache) -> [HistorySessionCandidate] {
        guard let canonicalHome = PathTools.canonical(homeDirectory) else { return [] }
        let fm = FileManager.default
        var candidates: [HistorySessionCandidate] = []
        var next = Cache()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]

        let roots: [(HistorySource, String)] = [
            (.claudeProjects, ".claude/projects"), (.codexSessions, ".codex/sessions"),
            (.piCLI, ".pi/agent/sessions"),
            (.antigravityDesktop, ".gemini/antigravity/brain"), (.antigravityDesktop, ".gemini/antigravity-ide/brain"),
            (.antigravityDesktop, ".gemini/antigravity-insiders/brain"), (.antigravityCLI, ".gemini/antigravity-cli/brain")
        ]
        var positions: [String: Int] = [:]
        var counts: [HistorySource: Int] = [:]
        for (source, directory) in roots {
            let base = (canonicalHome as NSString).appendingPathComponent(directory)
            guard let canonicalBase = PathTools.canonical(base),
                  canonicalBase == base else {
                continue
            }
            let antigravity = source == .antigravityDesktop || source == .antigravityCLI
            let summaries = antigravity ? antigravitySummaries(brain: base) : [:]
            var files: [(path: String, date: Date, size: Int)] = []
            if antigravity {
                for id in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
                    guard UUID(uuidString: id) != nil, summaries[id]?.nested != true else { continue }
                    let logs = URL(fileURLWithPath: base).appendingPathComponent(id + "/.system_generated/logs")
                    for name in ["transcript_full.jsonl", "transcript.jsonl"] {
                        let url = logs.appendingPathComponent(name)
                        guard PathTools.canonical(url.path) == url.path,
                              let values = try? url.resourceValues(forKeys: keys),
                              values.isRegularFile == true, let size = values.fileSize, size > 0 else { continue }
                        files.append((url.path, values.contentModificationDate ?? .distantPast, size))
                        break
                    }
                }
            } else {
                guard let enumerator = fm.enumerator(
                    at: URL(fileURLWithPath: canonicalBase),
                    includingPropertiesForKeys: Array(keys),
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else {
                    continue
                }

                for case let url as URL in enumerator {
                    guard url.pathExtension == "jsonl" || (source == .codexSessions && url.lastPathComponent.hasSuffix(".jsonl.zst")),
                          !url.pathComponents.contains("subagents"),
                          !url.lastPathComponent.hasPrefix("agent-"),
                          let values = try? url.resourceValues(forKeys: keys),
                          values.isRegularFile == true, let size = values.fileSize, size > 0,
                          PathTools.canonical(url.path) == url.path else { continue }
                    files.append((url.path, values.contentModificationDate ?? .distantPast, size))
                }
            }
            for file in files.sorted(by: { ($0.date, $0.path) > ($1.date, $1.path) }) {
                if Task.isCancelled { return [] }
                var info = stat()
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                let entry: Cache.Entry
                if let cached = cache.entries[file.path], cached.modified == file.date,
                   cached.inode == info.st_ino, cached.size == file.size,
                   cached.changed.tv_sec == info.st_ctimespec.tv_sec, cached.changed.tv_nsec == info.st_ctimespec.tv_nsec {
                    entry = cached
                } else {
                    var parsed = parseTranscriptFile(at: file.path, source: source, modifiedAt: file.date)
                    var end = stat()
                    if lstat(file.path, &end) != 0 || end.st_ino != info.st_ino || end.st_size != info.st_size ||
                        end.st_ctimespec.tv_sec != info.st_ctimespec.tv_sec || end.st_ctimespec.tv_nsec != info.st_ctimespec.tv_nsec {
                        parsed?.incomplete = true
                    }
                    entry = Cache.Entry(modified: file.date, size: file.size, changed: info.st_ctimespec,
                                        inode: info.st_ino, candidate: parsed)
                }
                next.entries[file.path] = entry
                guard var item = entry.candidate else { continue }
                if let summary = summaries[item.sessionID] {
                    item.projectPath = summary.project
                    if !summary.title.isEmpty { item.title = summary.title }
                }
                // A client can copy or resume a transcript written by its sibling.
                // Collapse only proven mirrors. Different histories stay independent.
                if let index = positions[item.selectionID] {
                    let other = candidates[index]
                    if !item.nativeID || !other.nativeID {
                        candidates[index].ambiguous = true
                    } else if !other.ambiguous, let combined = joinCodexPages(item, other) {
                        candidates[index] = combined
                    } else if item.starts(with: other), !other.ambiguous {
                        if item.messageCount > other.messageCount { candidates[index] = item }
                    } else if !other.starts(with: item) {
                        candidates[index].ambiguous = true
                    }
                    continue
                }
                if item.nativeID, let index = candidates.firstIndex(where: {
                    $0.source.driver == item.source.driver && $0.nativeID && $0.sessionID == item.sessionID &&
                        ($0.starts(with: item) || item.starts(with: $0))
                }) {
                    if item.messageCount > candidates[index].messageCount { candidates[index] = item }
                    positions[item.selectionID] = index
                    continue
                }
                guard counts[item.source, default: 0] < limit else { continue }
                positions[item.selectionID] = candidates.count
                counts[item.source, default: 0] += 1
                candidates.append(item)
            }
        }
        candidates += scanDevin(home: canonicalHome, limit: limit, cache: cache, next: &next)
        if Task.isCancelled { return [] }
        for index in candidates.indices {
            candidates[index].title = HistoryActivity.safePreview(candidates[index].title)
        }
        cache = next
        return candidates.sorted { ($0.updatedAt, $0.selectionID) > ($1.updatedAt, $1.selectionID) }
    }

    // Read bounded blocks. A valid final object need not have a newline. An
    // unfinished final write is retried on the next scan, never hashed as text.
    static func transcriptLines(_ path: String, prefixPage: CodexPrefixPage? = nil, visit: (Data, Bool) -> Void) throws {
        if let page = prefixPage {
            var count = 0
            var bytes = 0
            try transcriptLines(page.path) { line, terminated in
                guard count < page.boundary.lines, terminated else { return }
                count += 1
                bytes += line.count + 1
                visit(line, true)
            }
            guard count == page.boundary.lines, bytes == page.boundary.bytes else {
                throw DomainError(VPErrorCode.commandConflict)
            }
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw DomainError(VPErrorCode.invalidArgument) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw DomainError(VPErrorCode.invalidArgument) }
        var carry = Data()
        try readTranscript(file, compressed: path.hasSuffix(".jsonl.zst")) { block in
            try Task.checkCancellation()
            block.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                var offset = 0
                while let newline = memchr(base + offset, 10, bytes.count - offset) {
                    let end = base.distance(to: newline)
                    let slice = block[offset..<end]
                    if carry.isEmpty {
                        if !slice.isEmpty { visit(slice, true) }
                    } else {
                        carry.append(slice)
                        visit(carry, true)
                        carry = Data()
                    }
                    offset = end + 1
                }
                carry.append(block[offset...])
            }
            guard carry.count <= 64 << 20 else { throw DomainError(VPErrorCode.invalidArgument) }
        }
        if !carry.isEmpty { visit(carry, false) }
    }

    // Large tool results may contain megabytes of images. Only fast-path
    // known, non-conversation envelopes. Other encodings take the JSON path.
    private static let typeMarker = Data("\"type\":\"".utf8)
    private static let nonConversation = [
        "GENERIC", "SYSTEM_MESSAGE", "api-request-blob", "api-request-shape", "prompt_snapshot", "token_usage_record",
        "compacted", "world_state", "event_msg\",\"payload\":{\"type\":\"item_completed",
        "event_msg\",\"payload\":{\"type\":\"token_count",
        "response_item\",\"payload\":{\"type\":\"reasoning",
        "response_item\",\"payload\":{\"type\":\"function_call_output",
        "response_item\",\"payload\":{\"type\":\"custom_tool_call_output"
    ].map { Data(($0 + "\"").utf8) }

    static func skipLargeEnvelope(_ line: Data) -> Bool {
        guard line.count > 2048, line.last == 125,
              let marker = line.prefix(512).range(of: typeMarker) else { return false }
        let value = line[marker.upperBound...]
        guard nonConversation.contains(where: { value.starts(with: $0) }) else { return false }
        // Codex can embed screenshots in otherwise opaque tool outputs.
        if value.starts(with: Data("response_item".utf8)), line.range(of: Data("data:image/".utf8)) != nil { return false }
        return true
    }

    private static func parseTranscriptFile(
        at path: String, source: HistorySource, modifiedAt: Date
    ) -> HistorySessionCandidate? {
        switch source {
        case .codexSessions: return parseCodex(path: path, source: source, modifiedAt: modifiedAt)
        case .claudeProjects: return parseClaude(path: path, source: source, modifiedAt: modifiedAt)
        case .piCLI: return parsePi(path: path, modifiedAt: modifiedAt)
        case .antigravityDesktop, .antigravityCLI: return parseAntigravity(path: path, source: source, modified: modifiedAt)
        default: return nil
        }
    }

    static func records(_ path: String, prefixPage: CodexPrefixPage? = nil, incomplete: inout Bool,
                        consume: ([String: Any], String, Int, Data) -> Void) throws {
        var number = 0
        try transcriptLines(path, prefixPage: prefixPage) { line, terminated in
            number += 1
            autoreleasepool {
                guard !skipLargeEnvelope(line), !line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) else { return }
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let kind = object["type"] as? String else {
                    if terminated { incomplete = true }
                    return
                }
                consume(object, kind, number, line)
            }
        }
    }

    static func historyText(_ content: Any?) -> String {
        let parts = content as? [[String: Any]] ?? []
        let text = content as? String ?? parts.compactMap {
            $0["type"] as? String == "text" ? $0["text"] as? String : nil
        }.joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func timestamp(_ object: [String: Any]) -> Date? {
        guard let raw = object["timestamp"] as? String else { return nil }
        return (try? Date(raw, strategy: .iso8601.time(includingFractionalSeconds: true)))
            ?? (try? Date(raw, strategy: .iso8601))
    }

    static func cleanPrompt(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = ["environment_context", "permissions instructions", "app-context", "system-reminder", "local-command-caveat"]
        // Codex can concatenate several context blocks and a real request in one item.
        while true {
            let tag: String
            if text.hasPrefix("# AGENTS.md instructions") {
                guard text.contains("<INSTRUCTIONS>") else { return "" }
                tag = "INSTRUCTIONS"
            } else if let prefix = tags.first(where: { text.hasPrefix("<" + $0 + ">") }) {
                tag = prefix
            } else {
                break
            }
            guard let end = text.range(of: "</" + tag + ">") else { return "" }
            text = String(text[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.hasPrefix("<local-command-stdout>") ||
            text.hasPrefix("<command-name>") || text.hasPrefix("<turn_aborted>") { return "" }
        if text.hasPrefix("# Files mentioned by the user:") || text.hasPrefix("# Context from my IDE setup:"),
           let start = text.range(of: "## My request"), let colon = text[start.upperBound...].firstIndex(of: ":") {
            text = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }
}

/// Isolates the cache from engine transactions and UI callers.
actor HistoryCatalog {
    private var cache = HistoryImporter.Cache()

    func sessions(home: String) -> [HistorySessionCandidate] {
        HistoryImporter.scan(homeDirectory: home, limit: .max, cache: &cache)
    }
}
