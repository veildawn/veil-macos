import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilHostServices

@Suite struct HistoryTranscriptTests {
    private func scan(_ folder: String, _ lines: [String]) throws -> HistorySessionCandidate {
        let home = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(folder + "/sample.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(lines.joined(separator: "\n").utf8).write(to: file)
        return try #require(HistoryImporter.scan(homeDirectory: home.path).first)
    }

    @Test func piFollowsActiveBranchThroughNonMessageEntries() throws {
        let item = try scan(".pi/agent/sessions/work", [
            #"{"type":"session","id":"sample","version":3,"cwd":"/work/demo"}"#,
            #"{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"<file name=\"/work/example\">\nLong context\n</file>\nCheck build"}}"#,
            #"{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","content":"abandoned"}}"#,
            #"{"type":"model_change","id":"c","parentId":"a"}"#,
            #"{"type":"message","id":"d","parentId":"c","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hidden"},{"type":"text","text":"Checking"},{"type":"toolCall","name":"bash","arguments":{"command":"make build"}}]}}"#,
            #"{"type":"message","id":"e","parentId":"d","message":{"role":"toolResult","content":"private output"}}"#,
            #"{"type":"message","id":"f","parentId":"e","timestamp":"2026-01-01T00:00:01Z","message":{"role":"assistant","content":"Done"}}"#
        ])
        #expect(!item.incomplete)
        #expect(item.source == .piCLI)
        #expect(item.source.driver == "pi")
        #expect(item.title == "Check build")
        #expect(item.messages.map(\.speaker) == [.user, .progress, .command, .assistant])
        #expect(item.messages.dropFirst().map(\.text) == ["Checking", "make build", "Done"])
        #expect(item.messages.last?.recordedAt == Date(timeIntervalSince1970: 1_767_225_601))
    }

    @Test func piLinearAndDamagedTrees() throws {
        let prompt = #"{"type":"message","id":"a","message":{"role":"user","content":"Read"}}"#
        let linear = try scan(".pi/agent/sessions", [
            #"{"type":"session","id":"sample","version":1,"cwd":"/work/demo"}"#, prompt,
            #"{"type":"session_info","name":"Title"}"#,
            #"{"type":"message","message":{"role":"assistant","content":"OK"}}"#
        ])
        #expect(linear.messages.map(\.text) == ["Read", "OK"])
        #expect(linear.title == "Title")
        let broken = try scan(".pi/agent/sessions", [
            #"{"type":"session","id":"sample","version":3,"cwd":"/work/demo"}"#, prompt, prompt
        ])
        #expect(broken.incomplete)
    }

    @Test func claudeKeepsQueuedPromptsAndSlashCommands() throws {
        let item = try scan(".claude/projects/demo", [
            #"{"type":"user","message":{"content":"<command-name>/review</command-name><command-message>review</command-message><command-args>file</command-args>"}}"#,
            #"{"type":"user","message":{"content":"[Request interrupted by user]"}}"#,
            #"{"type":"user","message":{"content":"<bash-stderr>hidden</bash-stderr>"}}"#,
            #"{"type":"user","isCompactSummary":true,"message":{"content":"summary"}}"#,
            #"{"type":"attachment","attachment":{"type":"queued_command","commandMode":"prompt","isMeta":true,"prompt":"hidden"}}"#,
            #"{"type":"attachment","attachment":{"type":"queued_command","commandMode":"prompt","prompt":[{"type":"text","text":"Check tests"}]}}"#,
            #"{"type":"assistant","message":{"content":"OK"}}"#
        ])
        #expect(item.messages.map(\.text) == ["/review file", "Check tests", "OK"])
    }

    @Test func traeRolloutsKeepTheirOwnDriverAndExcludeDeveloperContext() throws {
        let item = try scan(".trae/cli/sessions/2026/12/28", [
            #"{"type":"session_meta","payload":{"id":"trae-local","source":"cli","cwd":"/work/project"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"private instructions"}]}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<system-reminder>Today</system-reminder>"}]}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"internal context"},{"type":"input_text","text":"Review this change"}],"internal_chat_message_metadata_passthrough":{"content_item_metadata":[{"provenance":{"type":"harness"}},{"provenance":{"type":"user"}}]}}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Looks good"}]}}"#
        ])
        #expect(item.source == .traeCLI)
        #expect(item.source.driver == "trae")
        #expect(item.sessionID == "trae-local")
        #expect(item.messages.map(\.text) == ["Review this change", "Looks good"])
    }

    @Test func titlesDoNotEchoCredentialsFromTheFirstPrompt() throws {
        let item = try scan(".codex/sessions", [
            #"{"type":"event_msg","payload":{"type":"user_message","message":"Demo 密码 sample-value"}}"#
        ])
        #expect(item.title == "Demo 密码 [redacted]")
        #expect(item.messages.first?.text == "Demo 密码 sample-value")
        #expect(HistoryActivity.safePreview("Password: example-value") == "Password: [redacted]")
    }

    @Test func codexRemovesOnlyLeadingContextBlocks() {
        let setup = "# AGENTS.md instructions for /work/demo\n<INSTRUCTIONS>Project rules</INSTRUCTIONS>"
        let env = "<environment_context>Workspace</environment_context>"
        let context = "<app-context>App</app-context>\n" + setup + "\n" + env
        #expect(HistoryImporter.cleanPrompt(context).isEmpty)
        #expect(HistoryImporter.cleanPrompt(context + "\nReview changes") == "Review changes")
        #expect(HistoryImporter.cleanPrompt("Example\n" + setup) == "Example\n" + setup)
        let images = "# Files mentioned by the user:\n- example.png\n## My request for Codex:\nDescribe [Image #1]"
        #expect(HistoryImporter.cleanPrompt(context + "\n" + images) == "Describe [Image #1]")
    }

    @Test func codexOnlyDescribesAnOpenExecCall() throws {
        let exec = #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"opaque"}}"#
        let completed = #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","command":["sh","-lc","make test"]}}}"#
        let output = #"{"type":"response_item","payload":{"type":"custom_tool_call_output","output":"ignored"}}"#
        let item = try scan(".codex/sessions", [
            #"{"type":"event_msg","timestamp":"2026-01-01T00:00:00.500Z","payload":{"type":"user_message","message":"Run tests"}}"#,
            exec, completed, output, exec, output, completed
        ])
        #expect(item.messages.map(\.speaker) == [.user, .command, .tool("exec")])
        #expect(item.messages.map(\.text) == ["Run tests", "make test", ""])
        #expect(item.messages.first?.recordedAt == Date(timeIntervalSince1970: 1_767_225_600.5))
    }
}
