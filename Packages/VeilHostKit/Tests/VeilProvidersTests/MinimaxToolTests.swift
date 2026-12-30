import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

/// Tool frames from mcode 0.9.3, shortened and combined as ACPSession.merge does.
@Suite struct MinimaxToolTests {
    private func item(_ call: JSONValue) throws -> AgentItem {
        let profile = ACPProfile.minimax
        let frame = profile.extensions.tools.presentation?(call, nil) ?? call
        return try #require(ACPMapping.item(frame, workspace: "/work", profile: profile))
    }

    @Test func commandResultUsesNativeOutputAndExitCode() throws {
        let success = try item([
            "toolCallId": "ok", "kind": "execute", "name": "bash", "status": "completed",
            "rawInput": ["command": "printf 'exited with code 7'"],
            "rawOutput": ["content": [["type": "text", "text": "exited with code 7"]],
                          "details": ["execution": ["exitCode": 0], "processOutput": ["stdout": "exited with code 7", "stderr": ""]]],
        ])
        #expect(success.status == .completed)
        #expect(success.command?.exitCode == 0)
        #expect(success.commandFullOutput == "exited with code 7")
        let failure = try item([
            "toolCallId": "bad", "kind": "execute", "name": "bash", "status": "failed",
            "rawOutput": ["content": [["type": "text", "text": "outerr\n\nCommand exited with code 7"]],
                          "details": ["processOutput": ["stdout": "out", "stderr": "err", "exitCode": 7]]],
        ])
        #expect(failure.status == .failed)
        #expect(failure.command?.exitCode == 7)
        #expect(failure.commandFullOutput == "out\nerr")
        #expect(failure.command?.outputBytes == 7)
    }

    @Test func emptyAndInterruptedCommandsPreserveStatus() throws {
        let empty = try item([
            "toolCallId": "quiet", "kind": "execute", "name": "bash", "status": "failed",
            "rawOutput": ["content": [["type": "text", "text": "(no output)"]],
                          "details": ["processOutput": ["stdout": "", "stderr": "", "exitCode": 7], "output": ["rawBytes": 0]]],
        ])
        #expect(empty.command?.exitCode == 7)
        #expect(empty.commandFullOutput == nil)
        let cancelled = try item([
            "toolCallId": "stop", "kind": "execute", "name": "bash", "status": "failed",
            "rawOutput": ["details": ["processOutput": ["stdout": "partial", "interrupted": true]]],
        ])
        #expect(cancelled.status == .interrupted)
        #expect(cancelled.commandFullOutput == "partial")
        let plain = try item(["toolCallId": "plain", "kind": "execute", "name": "bash", "status": "completed", "rawOutput": "plain"])
        #expect(plain.commandFullOutput == "plain")
    }

    @Test func truncationKeepsBothStreamsAndOmitsTheInternalLogHint() throws {
        let preview = "first\n\n[... output omitted ...]\n\nlast\nSTDERR"
        let command = try item([
            "toolCallId": "big", "kind": "execute", "name": "bash", "status": "failed",
            "rawOutput": ["content": [["type": "text", "text": .string(preview + "\n\n[Full output: task_output with task_id=bg_id]")]],
                          "details": ["truncation": ["content": .string(preview), "truncated": true],
                                      "processOutput": ["exitCode": 7, "stdout": "", "stdoutTruncated": true, "stderr": "STDERR"]]],
        ])
        #expect(command.commandFullOutput == preview)
        #expect(command.command?.exitCode == 7)
    }

    @Test func waitingMessageIsNotAQuestionnaireResult() throws {
        let ask = try item([
            "toolCallId": "ask", "title": "ask_user", "kind": "other", "status": "completed",
            "rawInput": ["mode": "questionnaire"],
            "rawOutput": ["content": [["type": "text", "text": "Stop this turn until the user replies."]],
                          "details": ["waiting_for_user": true]],
        ])
        #expect(ask.toolCall?.tool == "ask_user")
        #expect(ask.toolCall?.resultSummary == nil)
    }

    @Test func mcpResultShowsOneCopyOfTheResponse() throws {
        let content: JSONValue = [["type": "text", "text": "{\"jobs\":[],\"ok\":true}"]]
        let result = try item([
            "toolCallId": "jobs", "kind": "other", "name": "mcp__veil__veil_wait_list", "status": "completed",
            "rawInput": [:], "rawOutput": ["content": content, "details": ["mcp": ["content": content, "isError": false],
                                                                           "server": "veil", "tool": "veil_wait_list"]],
        ])
        #expect(result.toolCall?.server == "veil")
        #expect(result.toolCall?.tool == "veil_wait_list")
        #expect(result.toolCall?.resultSummary == "{\"jobs\":[],\"ok\":true}")
    }

    @Test func readPreviewUnwrapsNumberedSourceOnly() throws {
        func preview(_ text: String) throws -> String? {
            try item(["toolCallId": "r", "kind": "read", "name": "read", "status": "completed",
                      "rawOutput": ["content": [["type": "text", "text": .string(text)]],
                                    "details": ["textFile": ["startLine": 9, "numLines": 2]]]]).toolCall?.resultSummary
        }
        #expect(try preview("     9→  42→保留\n    10→second\n") == "  42→保留\nsecond\n")
        #expect(try preview("     9→首行\r\n    10→\r\n    11→   2→内容\r\n") == "首行\n\n   2→内容\n")
        #expect(try preview("     9→one\n    11→two") == "     9→one\n    11→two")
        let longLine = String(repeating: "v", count: 800)
        #expect(try preview("     9→" + longLine) == longLine)
    }

    @Test func partialReadsKeepSourceAndReplaceContinuationInstructions() throws {
        func preview(_ text: String, _ details: JSONValue) throws -> String? {
            try item(["toolCallId": "r", "kind": "read", "name": "read", "status": "completed",
                      "rawOutput": ["content": [["type": "text", "text": .string(text)]], "details": details]]).toolCall?.resultSummary
        }
        let page: JSONValue = ["textFile": ["startLine": 2, "numLines": 1, "totalLines": 5]]
        #expect(try preview("     2→\r\n\n[3 more lines in file. Use offset=3 to continue.]", page) == "\n…")
        #expect(try preview("     2→[three]\n\nnot a hint", page) == "     2→[three]\n\nnot a hint")
        let limit: JSONValue = ["textFile": ["startLine": 1, "numLines": 709],
                                "desktop_output_truncation": ["truncated": true, "next_offset": 3]]
        #expect(try preview("     1→a\n     2→b\n\n[desktop read output truncated: …]", limit) == "a\nb\n…")
        let empty: JSONValue = ["textFile": ["startLine": 1, "numLines": 0]]
        #expect(try preview("<system-reminder>Warning: the file exists but the contents are empty.</system-reminder>", empty) == "")
    }

    @Test func newWriteAndOverwriteHaveDistinctChanges() throws {
        func write(_ details: JSONValue, _ content: String = "before\n") throws -> FileChangeRecord? {
            try item(["toolCallId": "w", "kind": "edit", "name": "write", "status": "completed",
                      "rawInput": ["path": "/work/note.txt", "content": .string(content)],
                      "rawOutput": ["details": details]]).fileChanges?.first
        }
        let added = try write(["created": true])
        #expect(added == FileChangeRecord(path: "note.txt", kind: .add, additions: 1, deletions: 0).previewing("+before"))
        #expect(try write(["created": true], "")?.additions == 0)
        #expect(try write(["created": true], "\n")?.additions == 1)
        #expect(try write(["created": true], "one\r\n\r\nthree\r\n")?.additions == 3)
        let overwritten = try write(["created": false, "patch": "Index: note.txt\n===\n--- note.txt\n+++ note.txt\n@@ -1,1 +1,1 @@\n-after\n+before\n"])
        #expect(overwritten?.kind == .modify)
        #expect(overwritten?.additions == 1)
        #expect(overwritten?.deletions == 1)
        #expect(overwritten?.preview?.contains("-after\n+before") == true)
        #expect(try write(["created": false])?.additions == nil)
    }

    @Test func patchBeatsNumberedDiffAndCountsAllHunks() throws {
        let edit = try item([
            "toolCallId": "e", "name": "edit", "kind": "edit", "status": "completed",
            "rawInput": ["file_path": "note.txt", "old_string": "before", "new_string": "after", "replace_all": true],
            "content": [["type": "diff", "path": "note.txt", "oldText": "1 before", "newText": "1 after"]],
            "rawOutput": ["details": ["patch": "--- note.txt\n+++ note.txt\n@@ -1 +1 @@\n-before\n+after\n@@ -12 +12 @@\n---before\n+++after\n"]],
        ])
        let change = try #require(edit.fileChanges?.first)
        #expect(change.additions == 2 && change.deletions == 2)
        #expect(change.preview?.contains("-before\n+after") == true)
        #expect(change.preview?.contains("---before\n+++after") == true)
        #expect(change.preview?.contains("1 before") == false)
    }

    @Test func usageIncludesCacheCreationWithoutCountingItAsAHit() {
        let report: JSONValue = ["totalTokens": 512, "inputTokens": 310, "outputTokens": 20,
                                 "cachedReadTokens": 120, "cachedWriteTokens": 62]
        #expect(ACPMapping.usage(report, excludingCache: ACPProfile.minimax.extensions.inputExcludesCachedTokens)
                == Usage(inputTokens: 492, cachedInputTokens: 120, outputTokens: 20))
        #expect(ACPMapping.usage(report)?.inputTokens == 310)
        let max: JSONValue = .int(Int64.max)
        let huge: JSONValue = ["inputTokens": max, "cachedReadTokens": max, "cachedWriteTokens": max]
        #expect(ACPMapping.usage(huge, excludingCache: true)?.inputTokens == UInt64.max)
    }
}
