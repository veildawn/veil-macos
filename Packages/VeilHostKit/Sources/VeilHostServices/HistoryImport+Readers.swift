import Foundation
import VeilProtocol
import VeilWorkspace

extension HistoryImporter {
    /// Stores handle their own snapshots. Transcript formats share traversal,
    /// file identity checks, caching, deduplication and source quotas.
    enum Reader {
        case transcripts(TranscriptReader)
        case store((String, Int, Cache, inout Cache) -> [HistorySessionCandidate])
    }

    struct TranscriptReader {
        let source: HistorySource
        let directory: String
        var discover: (String) -> TranscriptBatch = jsonLines
        let parse: (String, HistorySource, Date) -> HistorySessionCandidate?
        var join: ((HistorySessionCandidate, HistorySessionCandidate) -> HistorySessionCandidate?)?
    }

    struct TranscriptBatch {
        var files: [TranscriptFile] = []
        var enrich: (inout HistorySessionCandidate) -> Void = { _ in }
    }

    struct TranscriptFile {
        static let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let path: String
        let date: Date
        let size: Int

        init?(_ url: URL) {
            guard let values = try? url.resourceValues(forKeys: Self.keys),
                  values.isRegularFile == true, let size = values.fileSize, size > 0,
                  PathTools.canonical(url.path) == url.path else { return nil }
            path = url.path
            date = values.contentModificationDate ?? .distantPast
            self.size = size
        }
    }

    static var readers: [Reader] {
        [
            .transcripts(.init(source: .claudeProjects, directory: ".claude/projects", parse: parseClaude)),
            .transcripts(.init(source: .codexSessions, directory: ".codex/sessions", discover: { jsonLines($0, archives: true) },
                               parse: { parseCodex(path: $0, source: $1, modifiedAt: $2) }, join: joinCodexPages)),
            .transcripts(.init(source: .traeCLI, directory: ".trae/cli/sessions", discover: { jsonLines($0, archives: true) },
                               parse: { parseCodex(path: $0, source: $1, modifiedAt: $2) }, join: joinCodexPages)),
            .transcripts(.init(source: .piCLI, directory: ".pi/agent/sessions",
                               parse: { path, _, date in parsePi(path: path, modifiedAt: date) }))
        ] + antigravityReaders + [.store(scanDevin)]
    }

    private static func jsonLines(_ directory: String) -> TranscriptBatch {
        jsonLines(directory, archives: false)
    }

    private static func jsonLines(_ directory: String, archives: Bool) -> TranscriptBatch {
        var batch = TranscriptBatch()
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: directory), includingPropertiesForKeys: Array(TranscriptFile.keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return batch }
        for case let url as URL in enumerator {
            if Task.isCancelled { break }
            guard url.pathExtension == "jsonl" || (archives && url.lastPathComponent.hasSuffix(".jsonl.zst")),
                  !url.pathComponents.contains("subagents"), !url.lastPathComponent.hasPrefix("agent-"),
                  let file = TranscriptFile(url) else { continue }
            batch.files.append(file)
        }
        return batch
    }
}
