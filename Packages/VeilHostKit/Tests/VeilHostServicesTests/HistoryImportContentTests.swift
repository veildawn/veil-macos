import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilHostServices

@Suite struct HistoryImportContentTests {
    private let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

    @Test func adaptersShareImageStorageAndRecheckBytes() throws {
        let home = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let blobs = Blobs(root: home.appendingPathComponent("blobs").path)
        let samples = [
            ".claude/projects/demo/a.jsonl": #"{"type":"user","message":{"content":[{"type":"text","text":"Look"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(png)"}}]}}"#,
            ".codex/sessions/b.jsonl": #"{"type":"response_item","payload":{"role":"user","content":[{"text":"Look"},{"type":"input_image","image_url":"data:image/png;base64,\#(png)"}]}}"#
        ]
        for (path, body) in samples {
            let file = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(body.utf8).write(to: file)
        }
        let items = HistoryImporter.scan(homeDirectory: home.path)
        #expect(items.count == 2)
        #expect(!FileManager.default.fileExists(atPath: blobs.root))
        var ids = Set<String>()
        for item in items {
            #expect(item.transcriptPreview == "[user] Look")
            let rows = try item.materialize(offset: 0, blobs: blobs)
            let image = try #require(rows.first?.attachments.first)
            ids.insert(image.blobID)
            #expect(try Data(contentsOf: URL(fileURLWithPath: #require(image.path))) == Data(base64Encoded: png))
            try Data("{}".utf8).write(to: URL(fileURLWithPath: item.filePath))
            #expect(throws: DomainError.self) { try item.materialize(offset: 0, blobs: blobs) }
        }
        #expect(ids.count == 1)
    }

    @Test func compressedFileRequiresCompleteFrames() throws {
        let home = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".codex/sessions/session.jsonl.zst")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A single Zstandard frame containing a user_message with "Hello".
        let frame = try #require(Data(base64Encoded: "KLUv/QRYDQIAdAN7InR5cGUiOiJldmVudF9tc2ciLCJwYXlsb2FkIjp1c2VyX21lc3NhZ2UiLCI6IkhlbGxvIn19AgAtpBoKlQf6IqIq"))
        try frame.write(to: file)
        let item = try #require(HistoryImporter.scan(homeDirectory: home.path).first)
        #expect(item.sessionID == "session" && item.title == "Hello")
        try frame.dropLast().write(to: file)
        #expect(HistoryImporter.scan(homeDirectory: home.path).isEmpty)
    }

    @Test func codexProducesSharedContentAndPreservesExamples() throws {
        func parse(_ text: String, user: Bool = false) -> ImportedMessage? {
            CodexHistory.normalize(text, user: user, progress: false)
        }
        #expect(parse("<codex_internal_context source=\"goal\">hidden</codex_internal_context>", user: true) == nil)
        let reply = #"<send_user_message_question_reply>[{"question":"Which?","answer":"B"}]</send_user_message_question_reply>"#
        #expect(parse(reply, user: true)?.answers == [.init(question: "Which?", answer: "B")])
        #expect(parse("<proposed_plan>Test</proposed_plan>")?.text == HistoryContent.card(.plan, "Test"))
        let browser = #"::browser-complete{title="Opened"}"#
        #expect(parse(browser)?.speaker == .progress)
        let example = "Example\n```text\n\(browser)\n```"
        #expect(parse(example)?.text == example)
        let review = #"::code-comment{title="Review" body="Check it" file="/work/a.swift" start=8}"#
        #expect(parse("Intro\n" + review)?.text.contains("a.swift:8") == true)
        let viz = "\u{e200}visualize\u{e202}{\"path\":\"/work/demo.html\"}\u{e201}"
        #expect(parse(viz)?.text == HistoryContent.file("/work/demo.html"))
    }

    @Test func claudeMatchesOnlyKnownToolRepliesAndKeepsScreenshots() throws {
        let home = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".claude/projects/demo/a.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let transcript = #"""
        {"type":"user","message":{"content":"<system-reminder>hidden</system-reminder>Review"}}
        {"type":"assistant","message":{"content":[{"type":"tool_use","id":"q","name":"AskUserQuestion","input":{"questions":[{"question":"Which?","options":[{"label":"A"}]}]}}]}}
        {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"other","content":"hidden"}]},"toolUseResult":{"answers":{"Which?":"wrong"}}}
        {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"q","content":"hidden"}]},"toolUseResult":{"answers":{"Which?":"A"}}}
        {"type":"assistant","message":{"content":[{"type":"tool_use","id":"p","name":"ExitPlanMode","input":{}}]}}
        {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"p","content":"hidden"}]},"toolUseResult":{"plan":"Check"}}
        {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"img","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(png)"}}]}]}}
        """#
        try Data(transcript.utf8).write(to: file)
        let item = try #require(HistoryImporter.scan(homeDirectory: home.path).first)
        let rows = try item.materialize(offset: 0, blobs: Blobs(root: home.appendingPathComponent("blobs").path))
        #expect(rows.count == 5)
        #expect(rows.first?.text == "Review")
        #expect(rows.flatMap(\.answers) == [.init(question: "Which?", answer: "A")])
        #expect(rows.contains { $0.text == HistoryContent.card(.plan, "Check") })
        #expect(rows.last?.attachments.first?.mediaType == "image/png")
        #expect(!item.transcriptPreview.contains("hidden"))
    }

    @Test func antigravityRecoversLocalMediaFromFileURIsOnlyInTheSameSession() throws {
        let home = URL.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let id = UUID().uuidString
        let logs = home.appendingPathComponent(".gemini/antigravity/brain/\(id)/.system_generated/logs")
        let media = logs.appendingPathComponent("media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data(base64Encoded: png)?.write(to: media.appendingPathComponent("a.png"))
        let transcript = #"""
        {"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>Show</USER_REQUEST>"}
        {"type":"GENERIC","media":[{"uri":"file:///old/\#(id)/.system_generated/logs/media/a.png"},{"uri":"file:///old/other/.system_generated/logs/media/a.png"},{"uri":"file://example.org/\#(id)/.system_generated/logs/media/a.png"}]}
        """#
        try Data(transcript.utf8).write(to: logs.appendingPathComponent("transcript_full.jsonl"))
        let item = try #require(HistoryImporter.scan(homeDirectory: home.path).first)
        let rows = try item.materialize(offset: 0, blobs: Blobs(root: home.appendingPathComponent("blobs").path))
        #expect(rows.last?.attachments.count == 1)
    }
}

extension HistoryImportContentTests {
    @Test func codexPagesValidateBoundariesAndReplaceTheOldTail() throws {
        let home = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let prefix = #"""
        {"type":"session_meta","payload":{"id":"demo","history_mode":"paginated"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"第一段"}}
        {"type":"response_item","payload":{"type":"custom_tool_call_output","output":[{"type":"input_image","image_url":"data:image/png;base64,\#(png)"}]}}
        """# + "\n"
        let tail = #"{"type":"event_msg","payload":{"type":"user_message","message":"obsolete"}}"#
        try Data((prefix + tail).utf8).write(to: folder.appendingPathComponent("a.jsonl"))
        func scan(bytes: Int) throws -> HistorySessionCandidate {
            let next = #"""
            {"type":"session_meta","payload":{"id":"demo","history_mode":"paginated","history_base":{"thread_id":"demo","end_ordinal_exclusive":3,"end_byte_offset":\#(bytes)}}}
            {"type":"event_msg","payload":{"type":"user_message","message":"Next"}}
            """#
            try Data(next.utf8).write(to: folder.appendingPathComponent("b.jsonl"))
            return try #require(HistoryImporter.scan(homeDirectory: home.path).first)
        }
        let item = try scan(bytes: prefix.utf8.count)
        #expect(!item.ambiguous)
        let rows = try item.materialize(offset: 0, blobs: Blobs(root: home.appendingPathComponent("blobs").path))
        #expect(rows.map(\.text) == ["第一段", "", "Next"])
        #expect(rows.flatMap(\.attachments).count == 1)
        #expect(try scan(bytes: prefix.utf8.count + 1).ambiguous)
    }
}
