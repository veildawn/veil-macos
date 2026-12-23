import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct ProviderHTTPSTests {
    /// Issue a throwaway self-signed certificate. No key material in fixtures
    /// and no changes to the system trust store.
    private func withEndpoint(_ run: (URL, String) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process()
        server.currentDirectoryURL = root
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-c", #"""
        import http.server, ssl, subprocess, signal
        signal.alarm(90)
        subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
            '-subj', '/CN=fixture.example.com', '-days', '1', '-keyout', 'key.pem', '-out', 'cert.pem'],
            check=True, stderr=subprocess.DEVNULL)
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def reply(self, content_type, body):
                if self.headers.get('Authorization') != 'Bearer fixture-key':
                    return self.send_error(401)
                self.send_response(200)
                self.send_header('Content-Type', content_type)
                self.end_headers()
                self.wfile.write(body)
            def do_GET(self):
                if self.path != '/prefix/v1/models': return self.send_error(404)
                self.reply('application/json', b'{"data":[{"id":"demo"}]}')
            def do_POST(self):
                if self.path not in ('/prefix/v1/chat/completions', '/prefix/v1/responses'): return self.send_error(404)
                self.rfile.read(int(self.headers['Content-Length']))
                self.reply('text/event-stream', b'data: {"id":"example","object":"chat.completion.chunk","created":1,"model":"demo","choices":[{"index":0,"delta":{"role":"assistant","content":"Hello"},"finish_reason":null}]}\n\ndata: {"id":"example","object":"chat.completion.chunk","created":1,"model":"demo","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n')
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain('cert.pem', 'key.pem')
        server.socket = context.wrap_socket(server.socket, server_side=True)
        print(server.server_port, flush=True)
        server.serve_forever()
        """#]
        let pipe = Pipe()
        server.standardOutput = pipe
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        let output = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(UInt16(output.trimmingCharacters(in: .whitespacesAndNewlines)))
        try await run(root, "https://127.0.0.1:\(port)/prefix/v1")
    }

    @Test func certificateExceptionIsScopedToOneProvider() async throws {
        try await withEndpoint { _, base in
            let strict = CustomModelProvider(baseURL: base, api: "openai-completions", manualModelIDs: [])
            func verifyRejection() async {
                await #expect(throws: DomainError.self) {
                    try await PiCustomProvider.prepare(id: "veil-strict", config: strict, key: "fixture-key", manualOnly: false)
                }
            }
            await verifyRejection()
            for (api, path) in [("openai-completions", "chat/completions"), ("openai-responses", "responses")] {
                let config = CustomModelProvider(baseURL: base, api: api, manualModelIDs: [], skipCertificateVerification: true)
                let provider = try await PiCustomProvider.prepare(id: "veil-demo", config: config, key: "fixture-key", manualOnly: false)
                #expect(provider.modelIDs == ["demo"])
                var env = [provider.variable: "fixture-key"]
                let relays = try ProviderRelay.start(for: [provider], environment: &env)
                let relay = try #require(relays[provider.id])
                defer { relay.stop() }
                let token = try #require(env[provider.variable])
                #expect(token != "fixture-key")
                var request = URLRequest(url: try #require(URL(string: relay.baseURL + "/" + path)))
                request.httpMethod = "POST"
                request.httpBody = Data("{}".utf8)
                let (_, denied) = try await URLSession.shared.data(for: request)
                #expect((denied as? HTTPURLResponse)?.statusCode == 403)
                request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                let (data, response) = try await URLSession.shared.data(for: request)
                #expect((response as? HTTPURLResponse)?.statusCode == 200)
                #expect(String(decoding: data, as: UTF8.self).hasSuffix("data: [DONE]\n\n"))
            }
            await verifyRejection()
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_PI"] == "1"))
    func piChat() async throws {
        try await chat(using: PiDriver(), model: "veil-demo/demo")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_DSH"] == "1"))
    func dshChat() async throws {
        try await chat(using: DSHDriver(), model: #"["veil-demo","demo"]"#)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_LOCAL_OPENCODE"] == "1"))
    func openCodeChat() async throws {
        try await chat(using: OpenCodeDriver(), model: "veil-demo/demo")
    }

    private func chat(using driver: any ProviderDriver, model: String) async throws {
        try await withEndpoint { root, base in
            let config = CustomModelProvider(baseURL: base, api: "openai-completions", manualModelIDs: [], skipCertificateVerification: true)
            let provider = try await PiCustomProvider.prepare(id: "veil-demo", config: config, key: "fixture-key", manualOnly: false)
            let id = InstanceID.make()
            var env = ["HOME": root.path, "TMPDIR": root.path, "VEIL_AGENT_INSTANCE": id.rawValue,
                       "PI_CODING_AGENT_DIR": root.path + "/.pi/agent", "PI_OFFLINE": "1", "DSH_HOME": root.path + "/.dsh",
                       "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "", provider.variable: "fixture-key"]
            try PiCustomProvider.inject([provider], into: &env)
            let selection = ModelSelection(instance: id, model: model)
            let session = try await driver.openSession(SessionRequest(
                threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: root.path,
                selection: selection, runtimeMode: .supervised, environment: env))
            do {
                try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "test")],
                                                      selection: selection, runtimeMode: .supervised))
                var text = ""
                loop: for await event in session.events {
                    switch event.event {
                    case let .textDelta(_, .assistantMessage, chunk): text += chunk
                    case .turnCompleted: break loop
                    default: break
                    }
                }
                #expect(text == "Hello")
            } catch {
                await session.close()
                throw error
            }
            await session.close()
        }
    }
}
