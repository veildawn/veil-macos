import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

/// Opt in with CLI executable paths. Both agents use a throwaway home,
/// dummy credentials and a loopback model that holds its first response.
@Suite struct NativeSteeringTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_KIMI"] != nil))
    func kimi() async throws { try await exercise(kimi: true) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_KIMI"] != nil))
    func kimiReadOnlyRole() async throws { try await exercise(kimi: true, readOnly: true) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_DSH"] != nil))
    func dsh() async throws { try await exercise(kimi: false) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_DSH"] != nil))
    func dshImage() async throws { try await exercise(kimi: false, vision: true) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_KIMI"] != nil &&
                       ProcessInfo.processInfo.environment["VEIL_TEST_VIDEO"] != nil))
    func kimiVideo() async throws { try await exercise(kimi: true, video: true) }

    private func exercise(kimi: Bool, vision: Bool = false, video: Bool = false, readOnly: Bool = false) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        server.currentDirectoryURL = root
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.standardOutput = pipe
        server.arguments = ["-c", #"""
        import http.server, json, signal, time, pathlib, re
        signal.alarm(60)
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_POST(self):
                body = self.rfile.read(int(self.headers['Content-Length']))
                if b'first-example' not in body: return self.send_error(404)
                if b'third-example' in body: pathlib.Path('resumed').touch()
                if b'second-example' in body:
                    pathlib.Path('received').touch()
                    if body.count(b'second-example') == body.count(b'additional-example') == 1:
                        if body.index(b'second-example') < body.index(b'additional-example'):
                            pathlib.Path('both').touch()
                    if b'data:image/png;base64,' in body: pathlib.Path('vision').touch()
                    # Kimi stages a video in its session media directory. The
                    # model receives a video tag and reads the clip on demand.
                    if pathlib.Path('example.mp4').exists():
                        parts = [p for msg in json.loads(body)['messages'] for p in msg.get('content', []) if isinstance(p, dict)]
                        for part in parts:
                            match = re.search(r'<video [^>]*path="([^"]+)"', part.get('text', ''))
                            if not match: continue
                            clip = pathlib.Path(match[1])
                            if clip.parent.name == 'media' and clip.read_bytes() == pathlib.Path('example.mp4').read_bytes():
                                pathlib.Path('video').touch()
                    if b'sample.png' in body: pathlib.Path('reference').touch()
                else:
                    pathlib.Path('waiting').touch()
                    for _ in range(500):
                        if pathlib.Path('release').exists(): break
                        time.sleep(.02)
                self.send_response(200)
                self.send_header('Content-Type','text/event-stream')
                self.end_headers()
                try:
                    for delta,reason in [({'role':'assistant','content':'OK'},None),({'content':' next'},None),({},'stop')]:
                        row = dict(id='chatcmpl-test',object='chat.completion.chunk',created=1,model='test',
                                   choices=[dict(index=0,delta=delta,finish_reason=reason)])
                        self.wfile.write(('data: '+json.dumps(row)+'\n\n').encode())
                    self.wfile.write(b'data: [DONE]\n\n')
                except OSError: pass
        server = http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
        print(server.server_port,flush=True)
        server.serve_forever()
        """#]
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let url = "http://127.0.0.1:\(port)/v1"
        let instance = InstanceID.make()
        let selection = ModelSelection(instance: instance)
        let path = try #require(ProcessInfo.processInfo.environment[kimi ? "VEIL_TEST_KIMI" : "VEIL_TEST_DSH"])
        var env = ["VEIL_AGENT_INSTANCE": instance.rawValue, "HOME": root.path, "PATH": "/usr/bin:/bin:/opt/homebrew/bin", "TMPDIR": root.path,
                   "DSH_HOME": root.path + "/.dsh", "KIMI_CODE_HOME": root.path + "/.kimi-code",
                   "KIMI_CODE_NO_AUTO_UPDATE": "1", "KIMI_CODE_MODEL_CATALOG_REFRESH_ON_START": "false"]
        if kimi {
            let home = root.appendingPathComponent(".kimi-code")
            try fm.createDirectory(at: home, withIntermediateDirectories: true)
            try """
            default_model="test"
            default_provider="mock"
            [providers.mock]
            type="openai"
            base_url="\(url)"
            api_key="example"
            [models.test]
            provider="mock"
            model="test"
            max_context_size=65536
            \(video ? #"capabilities=["image_in","video_in"]"# : "")
            """.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        } else {
            let provider = try await PiCustomProvider.prepare(id: "veil-test", config: .init(
                baseURL: url, api: "openai-completions", manualModelIDs: ["test"]), key: "example", manualOnly: true)
                .declaring([.init(id: "test", imageInput: vision)])
            env[provider.variable] = "example"
            try PiCustomProvider.inject([provider], into: &env)
        }
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: root.path,
                                     selection: selection, runtimeMode: .supervised, environment: env, executablePath: path)
        if readOnly {
            let project = root.appendingPathComponent("project")
            try fm.createDirectory(at: project, withIntermediateDirectories: false)
            request.workspacePath = project.path
            request.fileAccess = try SessionFileAccess(workspace: project.path, instanceRoot: root, socketDirectory: nil)
        }
        if kimi {
            request.externalMCP = [.init(name: "example", transport: .http(url: url + "/mcp", headers: [:]))]
        }
        let driver: any ProviderDriver = kimi ? ACPDriver(.kimi) : DSHDriver()
        let session = try await driver.openSession(request)
        do {
            try await session.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: "first-example")],
                                              selection: selection, runtimeMode: .supervised))
            for _ in 0..<500 {
                if fm.fileExists(atPath: root.path + "/waiting") { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(fm.fileExists(atPath: root.path + "/waiting"))
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKklEQVR4nGP4ryBAU8QwasGoBaMWjFowasGoBaMWjFowasGoBaMWDBULADb3vD3ByPOFAAAAAElFTkSuQmCC"))
            let file = root.appendingPathComponent("sample.png")
            try png.write(to: file)
            let attachment = AttachmentRef(blobID: "", fileName: "sample.png", mediaType: "image/png", byteSize: UInt64(png.count), path: file.path)
            var files = kimi ? [] : [attachment]
            if video {
                let src = try #require(ProcessInfo.processInfo.environment["VEIL_TEST_VIDEO"])
                let movie = root.appendingPathComponent("example.mp4")
                try fm.copyItem(atPath: src, toPath: movie.path)
                files.append(.init(blobID: "", fileName: "example.mp4", mediaType: "video/mp4", byteSize: 0, path: movie.path))
            }
            try await session.steer(.init(itemID: .make(), text: "second-example", attachments: files))
            // DSH keeps both steers pending until the model finishes its first step.
            if !kimi { try await session.steer(.init(itemID: .make(), text: "additional-example")) }
            try Data().write(to: root.appendingPathComponent("release"))
            let events = await throughCompletion(session)
            #expect(events.last == .turnCompleted(.completed))
            #expect(events.filter { if case .turnStarted = $0 { return true }; return false }.count == 1)
            #expect(fm.fileExists(atPath: root.path + "/received"))
            if video { #expect(fm.fileExists(atPath: root.path + "/video")) }
            if !kimi {
                #expect(fm.fileExists(atPath: root.path + "/both"))
                #expect(fm.fileExists(atPath: root.path + (vision ? "/vision" : "/reference")))
            }
            if kimi {
                #expect(events.contains { if case .textDelta(_, .assistantMessage, " next") = $0 { return true }; return false })
                guard case let .sessionReady(id) = events.first else {
                    await session.close()
                    Issue.record("No native session")
                    return
                }
                request.resumeNativeSessionID = id
            }
        } catch {
            await session.close()
            throw error
        }
        await session.close()
        if kimi {
            let resumed = try await driver.openSession(request)
            do {
                try await resumed.startTurn(.init(turnID: .make(), input: [.init(itemID: .make(), text: "third-example")],
                                                  selection: selection, runtimeMode: .supervised))
                let events = await throughCompletion(resumed)
                #expect(events.last == .turnCompleted(.completed))
                #expect(fm.fileExists(atPath: root.path + "/resumed"))
            } catch {
                await resumed.close()
                throw error
            }
            await resumed.close()
        }
    }

    private func throughCompletion(_ session: any ProviderSession) async -> [AgentEvent] {
        await withTaskGroup(of: [AgentEvent].self) { group in
            group.addTask {
                var result: [AgentEvent] = []
                for await event in session.events {
                    result.append(event.event)
                    if case .turnCompleted = event.event { break }
                }
                return result
            }
            group.addTask { try? await Task.sleep(for: .seconds(12)); return [] }
            defer { group.cancelAll() }
            return await group.next() ?? []
        }
    }
}
