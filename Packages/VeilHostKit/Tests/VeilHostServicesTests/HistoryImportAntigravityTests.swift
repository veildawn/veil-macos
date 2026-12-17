import Foundation
import GRDB
import Testing
import VeilProtocol
@testable import VeilHostServices

@Suite("Antigravity local transcripts")
struct HistoryImportAntigravityTests {
    private let request = #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\nReview this\n</USER_REQUEST>\n<ADDITIONAL_METADATA>private</ADDITIONAL_METADATA>"}"#
    private let reply = #"{"type":"PLANNER_RESPONSE","source":"MODEL","thinking":"internal","content":"Reviewed."}"#

    @Test func readsFullTextAndRefreshesMetadataWithoutReimportingMirrors() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let root = home.appendingPathComponent(".gemini/antigravity")
        let id = UUID().uuidString
        let child = UUID().uuidString
        for session in [id, child] {
            let logs = root.appendingPathComponent("brain/\(session)/.system_generated/logs")
            try fm.createDirectory(at: logs, withIntermediateDirectories: true)
            try Data(request.utf8).write(to: logs.appendingPathComponent("transcript.jsonl"))
            let transcript = [request, #"{"type":"SYSTEM_MESSAGE","content":"system"}"#,
                              #"{"type":"GENERIC","content":"tool"}"#,
                              #"{"type":"PLANNER_RESPONSE","source":"MODEL","thinking":"internal","tool_calls":[]}"#,
                              reply].joined(separator: "\n")
            try Data(transcript.utf8).write(to: logs.appendingPathComponent("transcript_full.jsonl"))
        }
        let queue = try DatabaseQueue(path: root.appendingPathComponent("conversation_summaries.db").path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, workspace_uris TEXT,
                                                      nesting_depth INTEGER, parent_conversation_id TEXT);
                INSERT INTO conversation_summaries VALUES (?, 'Demo', '["file:///work/My%20Project"]', 0, '');
                INSERT INTO conversation_summaries VALUES (?, 'Child', '[]', 1, ?);
                """, arguments: [id, child, id])
        }
        var cache = HistoryImporter.Cache()
        let items = HistoryImporter.scan(homeDirectory: home.path, limit: 20, cache: &cache)
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item.source == .antigravityDesktop && item.sessionID == id && item.nativeID)
        #expect(item.title == "Demo" && item.projectPath == "/work/My Project")
        #expect(item.messages.map(\.text) == ["Review this", "Reviewed."])
        #expect(!item.incomplete)
        try queue.write { db in try db.execute(sql: "UPDATE conversation_summaries SET title = 'Revised'") }
        #expect(HistoryImporter.scan(homeDirectory: home.path, limit: 20, cache: &cache).first?.title == "Revised")
    }

    @Test func cliWithoutIndexOnlyReadsKnownLogsAndRejectsSymlinks() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let brain = home.appendingPathComponent(".gemini/antigravity-cli/brain")
        let logs = brain.appendingPathComponent(UUID().uuidString + "/.system_generated/logs")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data(request.utf8).write(to: logs.appendingPathComponent("transcript.jsonl"))
        let decoy = logs.appendingPathComponent("other.jsonl")
        try Data((request + "\n" + reply).utf8).write(to: decoy)
        try fm.createSymbolicLink(at: logs.appendingPathComponent("transcript_full.jsonl"), withDestinationURL: decoy)
        let items = HistoryImporter.scan(homeDirectory: home.path)
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item.source == .antigravityCLI && item.source.driver == "antigravity")
        #expect(item.title == "Review this" && item.messageCount == 1)
    }
}
