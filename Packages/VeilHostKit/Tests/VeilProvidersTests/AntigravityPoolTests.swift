import Foundation
import os
import Testing
import VeilEngine
@testable import VeilProviders

private final class TestAntigravityPooledServer: PooledServer, Sendable {
    private let closed = OSAllocatedUnfairLock(initialState: false)
    var isClosed: Bool { closed.withLock { $0 } }
    func scheduleIdleShutdownIfEmpty() {}
    func shutdownNow() async { closed.withLock { $0 = true } }
}

@Suite struct AntigravityPoolTests {
    private func request(_ name: String) -> SessionRequest {
        let instance = InstanceID("pin_agy")
        var input = SessionRequest(threadID: ThreadID("thr_\(name)"), sessionID: SessionID("ses_\(name)"),
                              instanceID: instance, workspacePath: "/work/\(name)",
                              selection: ModelSelection(instance: instance, model: "default"),
                              runtimeMode: .supervised, environment: [:])
        input.mcp = McpEndpoint(url: "https://example.com/mcp", token: "token-\(name)")
        return input
    }

    @Test func routesConcurrentSessionsAndRejectsAmbiguousPermissions() async throws {
        let fake = FakeCodexServer()
        defer { fake.finish() }
        let rpc = JSONRPCConnection(input: fake.toClient, writer: { line in
            guard let message = try? JSONValue.parse(line.dropLast()), let id = message["id"] else { return true }
            fake.received.withLock { frames in
                frames.append(message)
                guard let method = message["method"]?.string else { return }
                if method == "session/new" {
                    let sid: JSONValue = message["params"]?["cwd"] == "/work/a" ? "a" : "b"
                    fake.send(["method": "session/update", "params": ["sessionId": sid,
                        "update": ["sessionUpdate": "current_mode_update", "currentModeId": sid]]])
                    fake.send(["id": id, "result": ["sessionId": sid]])
                } else {
                    fake.send(["id": id, "result": .object([:])])
                }
            }
            return true
        })
        let server = AntigravityServer(rpc: rpc, profile: .antigravity, initialize: [
            "agentInfo": ["version": "1.6.1"],
            "agentCapabilities": ["mcpCapabilities": ["http": true], "sessionCapabilities": ["close": .object([:]), "resume": .object([:])]],
        ])
        let first = request("a"), second = request("b")
        async let openingA = server.open(first)
        async let openingB = server.open(second)
        let (a, b) = try await (openingA, openingB)
        _ = try await rpc.request("barrier", orderedReply: true)
        #expect(a.state.withLock { $0.legacyModeCurrent } == "a")
        #expect(b.state.withLock { $0.legacyModeCurrent } == "b")
        let opens = fake.received.withLock { $0.filter { $0["method"] == "session/new" } }
        #expect(opens.count == 2)
        for frame in opens {
            let name = frame["params"]?["cwd"] == "/work/a" ? "a" : "b"
            let headers = frame["params"]?["mcpServers"]?.array?.first?["headers"]?.array
            #expect(headers?.first?["value"]?.string == "Bearer token-\(name)")
        }
        var duplicate = first
        duplicate.resumeNativeSessionID = "a"
        await #expect(throws: ProviderFailure.self) { try await server.open(duplicate) }
        #expect(!fake.received.withLock { $0.contains { $0["method"] == "session/resume" } })

        a.state.withLock { $0.turn = "turn-a" }
        b.state.withLock { $0.turn = "turn-b" }
        fake.send(["id": "p1", "method": "session/request_permission", "params": [
            "sessionId": "a", "toolCall": ["title": "Run", "kind": "execute", "toolCallId": "tool-a"],
            "options": [["optionId": "yes", "kind": "allow_once", "name": "Allow"]]]])
        fake.send(["id": "unknown", "method": "session/request_permission", "params": .object([:])])
        _ = try await rpc.request("barrier", orderedReply: true)
        #expect(a.state.withLock { $0.pending["p1"] != nil })
        #expect(b.state.withLock { $0.pending.isEmpty })
        await a.close()
        fake.send(["method": "session/update", "params": ["sessionId": "b",
            "update": ["sessionUpdate": "current_mode_update", "currentModeId": "plan"]]])
        _ = try await rpc.request("barrier", orderedReply: true)
        let frames = fake.received.withLock { $0 }
        for id: JSONValue in ["p1", "unknown"] {
            #expect(frames.contains { $0["id"] == id && $0["result"]?["outcome"]?["outcome"] == "cancelled" })
        }
        #expect(frames.filter { $0["method"] == "session/close" }.map { $0["params"]?["sessionId"] } == ["a"])
        #expect(b.state.withLock { $0.legacyModeCurrent } == "plan")
        fake.finish()
        for await _ in b.events {}
        #expect(b.state.withLock { $0.closed })
        #expect(server.isClosed)
    }

    @Test func poolsPerWorkspaceEvenWithoutStdioMCP() async throws {
        var first = request("a")
        first.environment = ["HOME": "/isolated/home"]
        var sibling = request("a-sibling")
        sibling.workspacePath = first.workspacePath
        sibling.environment = first.environment
        var other = request("b")
        other.environment = first.environment

        let firstSettings = AntigravityServer.launchSettings(for: first)
        let siblingSettings = AntigravityServer.launchSettings(for: sibling)
        let otherSettings = AntigravityServer.launchSettings(for: other)
        #expect(!first.hasStdioMCP)
        #expect(firstSettings.workspace == "/work/a")
        #expect(firstSettings.directory == "/work/a")
        #expect(otherSettings.workspace == "/work/b")
        #expect(otherSettings.directory == "/work/b")

        let pool = AppServerPool<TestAntigravityPooledServer>()
        let instanceID = first.instanceID
        do {
            let serverA = try await pool.server(instance: instanceID, stamp: "agy@1", revision: 1, settings: firstSettings) {
                TestAntigravityPooledServer()
            }
            let serverASibling = try await pool.server(instance: sibling.instanceID, stamp: "agy@1", revision: 1, settings: siblingSettings) {
                TestAntigravityPooledServer()
            }
            let serverB = try await pool.server(instance: other.instanceID, stamp: "agy@1", revision: 1, settings: otherSettings) {
                TestAntigravityPooledServer()
            }
            #expect(serverA === serverASibling)
            #expect(serverA !== serverB)
            sibling.fileAccess = .readOnly(workspace: first.workspacePath, instance: "/isolated", temporary: "/isolated/tmp")
            let restricted = try await pool.server(instance: sibling.instanceID, stamp: "agy@1", revision: 1,
                                                   settings: AntigravityServer.launchSettings(for: sibling)) {
                TestAntigravityPooledServer()
            }
            #expect(serverA !== restricted)
        } catch {
            await pool.close(instance: instanceID)
            throw error
        }
        await pool.close(instance: instanceID)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_AGY"] != nil))
    func realAgentPoolsPerWorkspaceAndIsolatesDifferentWorkspaces() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["VEIL_TEST_AGY"])
        let driver = ACPDriver(.antigravity)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for dir in ["a", "b", ".gemini", "tmp"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        func isolated(_ name: String, workspace: String? = nil) -> SessionRequest {
            var input = request(name)
            input.mcp = nil
            input.workspacePath = root.appendingPathComponent(workspace ?? name).path
            input.executablePath = path
            input.environment = [
                "HOME": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": root.path + "/tmp",
                "ANTIGRAVITY_GEMINI_DIR": root.path + "/.gemini", "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1",
                "AGY_CLI_DISABLE_AUTO_UPDATE": "true", "GEMINI_API_KEY": "test-placeholder",
                "HTTPS_PROXY": "http://127.0.0.1:1", "HTTP_PROXY": "http://127.0.0.1:1",
                "VEIL_THREAD_ID": input.threadID.rawValue,
            ]
            return input
        }
        let first = isolated("a"), firstSibling = isolated("a-sibling", workspace: "a"), second = isolated("b")
        do {
            async let openingA = driver.openSession(first)
            async let openingA2 = driver.openSession(firstSibling)
            async let openingB = driver.openSession(second)
            let sessions = try await (openingA, openingA2, openingB)
            let a = try #require(sessions.0 as? ACPSession)
            let a2 = try #require(sessions.1 as? ACPSession)
            let b = try #require(sessions.2 as? ACPSession)
            #expect(a.rpc === a2.rpc)
            #expect(a.sessionID != a2.sessionID)
            #expect(a.rpc !== b.rpc)
            try await a.setRuntimeMode(.autoAcceptEdits)
            #expect(a2.state.withLock { $0.legacyModeCurrent } == "default")
            await a.close()
            try await a2.setRuntimeMode(.autoAcceptEdits)
            await a2.close()
            await b.close()

            // A stdio child inherits the server cwd. Only same-workspace
            // sessions share a server, even if the command and environment match.
            var local = first
            local.externalMCP = [.init(name: "example", transport: .stdio(command: "/usr/bin/false", arguments: [], environment: [:]))]
            let localSession = try await driver.openSession(local)
            let left = try #require(localSession as? ACPSession)
            #expect(left.rpc === a.rpc)
            var another = second
            another.externalMCP = local.externalMCP
            let otherSession = try await driver.openSession(another)
            let right = try #require(otherSession as? ACPSession)
            #expect(left.rpc !== right.rpc)
            another.workspacePath = local.workspacePath
            let sameSession = try await driver.openSession(another)
            let same = try #require(sameSession as? ACPSession)
            #expect(left.rpc === same.rpc)
            await same.close()
            await right.close()
            await left.close()
        } catch {
            await driver.closeInstance(first.instanceID)
            throw error
        }
        await driver.closeInstance(first.instanceID)
    }
}
