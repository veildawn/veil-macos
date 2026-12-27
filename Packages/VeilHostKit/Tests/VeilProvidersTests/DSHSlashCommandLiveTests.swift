import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

/// Opt-in live check against the real DSH ACP server with a loopback model.
/// VEIL_TEST_DSH=/opt/homebrew/bin/dsh swift test --filter DSHSlashCommandLiveTests
@Suite struct DSHSlashCommandLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_DSH"] != nil))
    func nativeSlashCommandsCompleteAgainstRealDSH() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }

        let server = Process(), pipe = Pipe()
        server.currentDirectoryURL = root
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.standardOutput = pipe
        server.arguments = ["-c", #"""
        import http.server, json, signal
        signal.alarm(120)
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_POST(self):
                self.rfile.read(int(self.headers['Content-Length']))
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.end_headers()
                try:
                    for delta, reason in [({'role': 'assistant', 'content': 'PLAN_REPLY_OK'}, None), ({}, 'stop')]:
                        row = dict(id='chatcmpl-test', object='chat.completion.chunk', created=1, model='test',
                                   choices=[dict(index=0, delta=delta, finish_reason=reason)])
                        self.wfile.write(('data: ' + json.dumps(row) + '\n\n').encode())
                    self.wfile.write(b'data: [DONE]\n\n')
                except OSError:
                    pass
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """#]
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let path = try #require(ProcessInfo.processInfo.environment["VEIL_TEST_DSH"])

        let instance = InstanceID.make()
        var env = ["VEIL_AGENT_INSTANCE": instance.rawValue, "HOME": root.path, "PATH": "/usr/bin:/bin:/opt/homebrew/bin",
                   "TMPDIR": root.path, "DSH_HOME": root.path + "/.dsh"]
        let provider = try await PiCustomProvider.prepare(id: "veil-test", config: .init(
            baseURL: "http://127.0.0.1:\(port)/v1", api: "openai-completions", manualModelIDs: ["test"]),
            key: "example", manualOnly: true)
        env[provider.variable] = "example"
        try PiCustomProvider.inject([provider], into: &env)
        let selection = ModelSelection(instance: instance, model: #"["veil-test","test"]"#)
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: root.path,
                                     selection: selection, runtimeMode: .supervised, environment: env, executablePath: path)
        let session = try await DSHDriver().openSession(request)
        defer { Task { await session.close() } }

        var iterator = session.events.makeAsyncIterator()
        var commands: [SlashCommandInfo] = []
        while commands.isEmpty, let event = await iterator.next() {
            if case let .slashCommandsPublished(list) = event.event { commands = list }
        }
        #expect(Set(commands.map(\.name)).isSuperset(of: ["plan", "goal", "compact"]))

        // /plan <message> enters plan mode AND steers a model turn that must be awaited.
        try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "/plan live-plan-prompt")],
                                              selection: selection, runtimeMode: .supervised))
        var streamed = ""
        var completed: [String] = []
        while true {
            guard let event = await iterator.next() else { Issue.record("Stream ended before turn completed"); return }
            if case let .textDelta(_, .assistantMessage, chunk) = event.event { streamed += chunk }
            if case let .itemCompleted(item) = event.event, item.kind == .assistantMessage, let text = item.text {
                completed.append(text)
            }
            if case let .turnCompleted(outcome) = event.event {
                #expect(outcome == .completed)
                break
            }
        }
        #expect(streamed.contains("PLAN_REPLY_OK") || completed.contains { $0.contains("PLAN_REPLY_OK") })

        // A pure UI/registry command (/goal view) returns its text and settles.
        try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "/goal")],
                                              selection: selection, runtimeMode: .supervised))
        var goalText = ""
        while true {
            guard let event = await iterator.next() else { Issue.record("Stream ended before goal command completed"); return }
            if case let .itemCompleted(item) = event.event, item.kind == .assistantMessage, let text = item.text {
                goalText += text
            }
            if case let .turnCompleted(outcome) = event.event {
                #expect(outcome == .completed)
                break
            }
        }
        #expect(goalText.contains("goal"))
    }
}
