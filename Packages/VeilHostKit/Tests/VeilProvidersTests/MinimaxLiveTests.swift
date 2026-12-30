import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

/// VEIL_LIVE_MCODE=1 swift test --filter MinimaxLiveTests
/// Real mcode ACP, filesystem, shell and session store. Only the model HTTP
/// endpoint is simulated, so this never needs a user login or paid requests.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VEIL_LIVE_MCODE"] == "1"))
struct MinimaxLiveTests {
    private let driver = ACPDriver(.minimax)
    private let instance = InstanceID.make()

    @Test func toolsQuestionsAndResume() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let data = root.appendingPathComponent("home/.minimax")
        let work = root.appendingPathComponent("中文 目录")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let env = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                   "HOME": data.deletingLastPathComponent().path, "TMPDIR": root.path,
                   "VEIL_AGENT_INSTANCE": instance.rawValue, "MINIMAX_DATA_DIR": data.path,
                   "MAVIS_DATA_DIR": data.path, "MCODE_DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "1"]
        let probe = await driver.probe(ProbeContext(instanceID: instance, environment: env))
        try #require(probe.state == .ready)
        let context = HarvestContext(instanceID: instance, environment: env, workspacePath: work.path)
        let signedOut = await driver.harvestCatalog(context)
        #expect(signedOut.error?.code == VPErrorCode.providerNotLoggedIn)

        let server = try MockOpenCodeServer { _, path, body in
            if path == "/v1/messages/count_tokens" { return (200, ["input_tokens": 155]) }
            guard path == "/v1/messages", let body else { return (404, .null) }
            if body["messages"]?.array?.last?["content"]?.array?.last?["text"]?.string?.hasSuffix("invalid-key") == true {
                return (401, "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"Invalid API Key\"}}")
            }
            return (200, .string(Self.stream(body)))
        }
        defer { server.stop() }
        try """
        defaultModel: custom_provider:veil/fixture
        dataContribution:
          enabled: false
        custom_provider:
          veil:
            name: Veil
            kind: custom
            enabled: true
            api: anthropic-messages
            options:
              baseURL: \(server.baseURL.absoluteString)
              authMode: api-key
              apiKey: fixture
            models:
              fixture:
                capabilities:
                  support_image: true
        """.write(to: data.appendingPathComponent("config.yaml"), atomically: true, encoding: .utf8)
        let catalog = await driver.harvestCatalog(context)
        let selection = ModelSelection(instance: instance, model: "custom_provider:veil/fixture")
        try #require(catalog.models.contains { $0.id == selection.model && $0.isDefault })
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: work.path,
                                     selection: selection, runtimeMode: .supervised, environment: env)
        let nativeID = try await withSession(request) { session in
            #expect(session.capabilities.steer)
            let write = try await turn("write-note", session, selection)
            #expect(write.items.first?.fileChanges?.first?.kind == .add)
            #expect(try String(contentsOf: work.appendingPathComponent("note.txt"), encoding: .utf8) == "before\n")
            let read = try await turn("read-note", session, selection)
            #expect(read.items.first?.toolCall?.resultSummary == "before\n")
            try "first\r\n\r\n   2→内容\r\nlast\r\n".write(to: work.appendingPathComponent("page.txt"), atomically: true, encoding: .utf8)
            let page = try await turn("read-page", session, selection)
            #expect(page.items.first?.toolCall?.resultSummary == "\n   2→内容\n…")
            let edit = try await turn("edit-note", session, selection)
            #expect(edit.items.first?.fileChanges?.first?.preview?.contains("-before\n+after") == true)
            #expect(try String(contentsOf: work.appendingPathComponent("note.txt"), encoding: .utf8) == "after\n")
            let bash = try await turn("run-command", session, selection)
            #expect(bash.items.first?.command?.exitCode == 0)
            #expect(bash.items.first?.commandFullOutput == "VEIL_OK")
            #expect(bash.delta == "VEIL_OK")
            #expect(bash.usage == Usage(inputTokens: 492, cachedInputTokens: 120, outputTokens: 20))
            let ask = try await turn("ask-color", session, selection)
            #expect(ask.questions == ["Which color?", "Which size?"])
            #expect(ask.items.first?.toolCall?.resultSummary == nil)
            let failed = try await turn("fail-command", session, selection)
            #expect(failed.items.first?.status == .failed)
            #expect(failed.items.first?.command?.exitCode == 7)
            #expect(failed.items.first?.commandFullOutput == "out\nerr")
        }

        var resume = request
        resume.sessionID = .make()
        resume.resumeNativeSessionID = nativeID
        let resumedID = try await withSession(resume) { session in
            let reply = try await turn("after-resume", session, selection)
            #expect(reply.text == "OK")
            let interrupted = try await turn("ask-color", session, selection, expecting: .interrupted)
            #expect(interrupted.questions == ["Which color?"])
            #expect(interrupted.withdrawn == 1)
            let next = try await turn("after-interrupt", session, selection)
            #expect(next.text == "OK")
            let error = DomainError(VPErrorCode.providerTurnFailed, ["driver": "minimax", "reason": "invalid_api_key"])
            _ = try await turn("invalid-key", session, selection, expecting: .failed(error))
        }
        #expect(resumedID == nativeID)
        #expect(server.recordedRequests.contains { request in
            guard let messages = request.body?["messages"]?.array,
                  messages.last?["content"]?.array?.last?["text"]?.string?.hasSuffix("after-resume") == true else { return false }
            return messages.contains { $0["content"]?.array?.last?["text"]?.string?.hasSuffix("write-note") == true }
        })

        resume.sessionID = .make()
        resume.resumeNativeSessionID = "mvs_" + String(repeating: "0", count: 32)
        do {
            let session = try await driver.openSession(resume)
            await session.close()
            Issue.record("mcode unexpectedly resumed a nonexistent session")
        } catch let failure as ProviderFailure {
            #expect(failure.error.code == VPErrorCode.providerSessionLost)
        }
    }

    private func withSession(_ request: SessionRequest, body: (any ProviderSession) async throws -> Void) async throws -> String {
        let session = try await driver.openSession(request)
        let timeout = Task {
            try await Task.sleep(for: .seconds(60))
            await session.close()
        }
        defer { timeout.cancel() }
        do {
            var events = session.events.makeAsyncIterator()
            var nativeID: String?
            if case let .sessionReady(id) = await events.next()?.event { nativeID = id }
            let id = try #require(nativeID, "Missing mcode session id")
            try await body(session)
            await session.close()
            return id
        } catch {
            await session.close()
            throw error
        }
    }

    private struct Result {
        var items = [AgentItem]()
        var questions = [String]()
        var withdrawn = 0
        var text = ""
        var delta = ""
        var usage: Usage?
    }

    private func turn(_ prompt: String, _ session: any ProviderSession, _ selection: ModelSelection,
                      expecting outcome: TurnOutcome = .completed) async throws -> Result {
        var result = Result()
        try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: prompt)],
                                              selection: selection, runtimeMode: .supervised))
        for await event in session.events {
            switch event.event {
            case .itemCompleted(let item): result.items.append(item)
            case .commandOutputDelta(_, let chunk): result.delta += chunk
            case .textDelta(_, .assistantMessage, let chunk): result.text += chunk
            case .usageUpdated(let usage): result.usage = usage
            case .requestWithdrawn: result.withdrawn += 1
            case .requestOpened(let request):
                var decision = RequestDecision(kind: .decline)
                if let question = request.questions.first, let label = question.options.last?.label {
                    result.questions.append(question.text)
                    if outcome == .interrupted {
                        try await session.interrupt()
                        continue
                    }
                    decision = RequestDecision(kind: .answer, answers: [.init(questionID: question.id, values: [label])])
                } else if request.command == "printf VEIL_OK" || request.command == Self.failingCommand || request.paths == ["note.txt"] {
                    decision = RequestDecision(kind: .accept)
                }
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: decision)
            case .turnCompleted(let actual):
                #expect(actual == outcome)
                return result
            default: break
            }
        }
        Issue.record("mcode closed before completing \(prompt)")
        return result
    }

    private static let failingCommand = "printf out; printf err >&2; exit 7"

    private static func stream(_ request: JSONValue) -> String {
        let block = request["messages"]?.array?.last?["content"]?.array?.last
        let name: String, input: JSONValue
        switch block?["text"]?.string?.split(separator: "\n").last {
        case "write-note": name = "write"; input = ["path": "note.txt", "content": "before\n"]
        case "read-note": name = "read"; input = ["path": "note.txt"]
        case "read-page": name = "read"; input = ["path": "page.txt", "offset": 2, "limit": 2]
        case "edit-note": name = "edit"; input = ["file_path": "note.txt", "old_string": "before", "new_string": "after"]
        case "run-command": name = "bash"; input = ["command": "printf VEIL_OK"]
        case "fail-command": name = "bash"; input = ["command": .string(failingCommand)]
        case "ask-color":
            name = "ask_user"
            input = ["mode": "questionnaire", "steps": [
                ["question": "Which color?", "options": [["label": "Blue"], ["label": "Red"]]],
                ["question": "Which size?", "options": [["label": "Large"], ["label": "Small"]]],
            ]]
        default: name = ""; input = [:]
        }
        let id = UUID().uuidString
        let content: JSONValue = name.isEmpty ? ["type": "text", "text": ""]
            : ["type": "tool_use", "id": .string("toolu_" + id), "name": .string(name), "input": [:]]
        let delta: JSONValue = name.isEmpty ? ["type": "text_delta", "text": "OK"]
            : ["type": "input_json_delta", "partial_json": .string(String(decoding: try! input.serialized(), as: UTF8.self))]
        let usage: JSONValue = ["input_tokens": 155, "cache_read_input_tokens": 60, "cache_creation_input_tokens": 31, "output_tokens": 10]
        let frames: [JSONValue] = [
            ["type": "message_start", "message": ["type": "message", "role": "assistant", "id": .string("msg_" + id),
                                                   "model": "fixture", "content": [], "usage": usage, "stop_reason": .null]],
            ["type": "content_block_start", "index": 0, "content_block": content],
            ["type": "content_block_delta", "index": 0, "delta": delta],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": name.isEmpty ? "end_turn" : "tool_use"], "usage": usage],
            ["type": "message_stop"],
        ]
        return frames.map { "event: \($0["type"]!.string!)\ndata: \(String(decoding: try! $0.serialized(), as: UTF8.self))\n\n" }.joined()
    }
}
