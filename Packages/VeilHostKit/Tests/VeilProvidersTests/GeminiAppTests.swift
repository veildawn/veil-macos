import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

private actor DesktopFixture: GeminiTransport {
    var sent: [GeminiTurn] = []
    var models: [GeminiModel] = []
    var stopped: [String] = []
    var reject = false

    func rejectNextSend() { reject = true }

    func send(_ prompt: String, model: GeminiModel, folder: URL?, conversation: String?) throws -> GeminiTurn {
        let turn = GeminiTurn(conversation: conversation ?? "sidebar.conversation.\(sent.count)", prompt: prompt, folder: folder)
        models.append(model)
        sent.append(turn)
        if reject { throw ProviderFailure(VPErrorCode.desktopUnconfirmed) }
        return turn
    }

    func read(_ turn: GeminiTurn) async throws -> GeminiFrame? {
        try await Task.sleep(for: .seconds(30))
        return nil
    }

    func stop(_ turn: GeminiTurn) { stopped.append(turn.conversation) }
}

@Suite struct GeminiAppTests {
    private func request(_ mode: GeminiModel, resume: String? = nil) -> SessionRequest {
        let instance = InstanceID.make()
        return SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance,
                              workspacePath: "/example/work", selection: .init(instance: instance, model: mode.rawValue),
                              runtimeMode: .supervised, resumeNativeSessionID: resume, environment: [:])
    }

    private func turn(_ request: SessionRequest, text: String = "example") -> TurnStart {
        TurnStart(turnID: .make(), input: [.init(itemID: .make(), text: text)],
                  selection: request.selection, runtimeMode: .supervised)
    }

    @Test func desktopHasNoShellSetupOrExternalServers() async {
        let driver = GeminiAppDriver()
        let probe = await driver.probe(.init(instanceID: .make(), environment: [:], executablePath: "/example/missing.app"))
        #expect(probe.state == .notInstalled)
        #expect(probe.capabilities.desktopApplication == true)
        #expect(probe.capabilities.resume)
        #expect(!probe.capabilities.steer)
        #expect(probe.capabilities.mcp == .none)
        #expect(driver.descriptor.isolation == nil)
        #expect(GeminiModel.allCases.map(\.model).filter(\.isDefault).count == 1)
        for mode in GeminiModel.allCases {
            #expect(mode.model.sessionBinding == .shared)
            #expect(!mode.model.supportsExternalMCP)
            #expect(!mode.model.supportsInteractiveApproval)
        }
    }

    @Test func targetRejectsUnknownConversationAndMode() throws {
        var scratch = request(.neon)
        scratch.isScratchWorkspace = true
        #expect(try GeminiTarget(request: scratch).folder == nil)
        #expect(try GeminiTarget(request: request(.neon)).folder?.path == "/example/work")
        #expect(try GeminiTarget(request: request(.helium)).folder?.path == "/example/work")
        #expect(throws: ProviderFailure.self) { try GeminiTarget(request: request(.helium, resume: "some-window")) }
        var invalid = request(.neon)
        invalid.selection.model = "unknown"
        #expect(throws: ProviderFailure.self) { try GeminiTarget(request: invalid) }
    }

    @Test func matchesNativeLabelsAndRejectsChat() throws {
        #expect(GeminiModel.allCases.map(\.rawValue) == ["gemini-helium", "gemini-neon"])
        #expect(try GeminiModel.resolve("gemini-tasks") == .helium)
        #expect(throws: ProviderFailure.self) { try GeminiModel.resolve("gemini-chat") }
        #expect(GeminiModel.helium.matches("氦，选择模型"))
        #expect(GeminiModel.helium.matches("Helium, Choose model"))
        #expect(GeminiModel.neon.matches("更深入的分析、Neon"))
        #expect(!GeminiModel.neon.matches("Neon Pro, Choose model"))
        #expect(!GeminiModel.helium.matches("Neon，选择模型"))
    }

    @Test func sendsTheModelOfEachTurnToTheBoundConversation() async throws {
        let desktop = DesktopFixture()
        var config = request(.helium, resume: "sidebar.conversation.example")
        let session = try GeminiSession(request: config, desktop: desktop)
        try await session.startTurn(turn(config))
        try await session.interrupt()
        config.selection.model = GeminiModel.neon.rawValue
        try await session.startTurn(turn(config))
        #expect(await desktop.models == [.helium, .neon])
        #expect(await desktop.sent.allSatisfy { $0.conversation == "sidebar.conversation.example" })
        await session.close()
    }

    @Test func incrementalOutputAndMarkdownReplacement() {
        var stream = GeminiStream()
        let time = ContinuousClock.now
        let first = stream.update(.init(busy: true, text: "猫", progress: "Reading"), at: time)
        #expect(first == [
            .itemUpdated(AgentItem(nativeID: "progress", kind: .reasoning, text: "Reading")),
            .textDelta(nativeItemID: "reply", kind: .assistantMessage, text: "猫")
        ])
        #expect(stream.update(.init(busy: true, text: "猫🐾"), at: time) == [
            .textDelta(nativeItemID: "reply", kind: .assistantMessage, text: "🐾")
        ])
        #expect(stream.update(.init(busy: false, text: "猫🐾"), at: time).isEmpty)
        #expect(stream.update(.init(busy: true, text: "猫🐾"), at: time + .seconds(1)).isEmpty)
        let final = GeminiFrame(busy: false, text: "🐾 猫")
        #expect(stream.update(final, at: time + .seconds(2)) == [
            .itemUpdated(AgentItem(nativeID: "reply", kind: .assistantMessage, text: "🐾 猫"))
        ])
        #expect(stream.update(final, at: time + .seconds(3)) == [
            .itemCompleted(AgentItem(nativeID: "progress", kind: .reasoning, status: .completed, text: "Reading")),
            .itemCompleted(AgentItem(nativeID: "reply", kind: .assistantMessage, status: .completed, text: "🐾 猫")),
            .turnCompleted(.completed)
        ])
    }

    @Test func lockOrPlaceholderInvalidatesAnIdleSample() {
        var stream = GeminiStream()
        let now = ContinuousClock.now
        let reply = GeminiFrame(busy: false, text: "partial")
        _ = stream.update(reply, at: now)
        stream.suspend()
        #expect(stream.update(reply, at: now + .seconds(20)).isEmpty)
        #expect(stream.update(.init(busy: false), at: now + .seconds(21)).isEmpty)
        #expect(stream.update(reply, at: now + .seconds(22)).isEmpty)
        #expect(stream.update(reply, at: now + .seconds(23)).last == .turnCompleted(.completed))
    }

    @Test func activityAloneIsNotAReply() {
        var stream = GeminiStream()
        let now = ContinuousClock.now
        let frame = GeminiFrame(busy: false, progress: "Reading")
        _ = stream.update(frame, at: now)
        #expect(stream.update(frame, at: now + .seconds(1)).last == .turnCompleted(.failed(DomainError(VPErrorCode.desktopAttention))))
    }

    @Test func noRetryAfterUncertainSend() async throws {
        let desktop = DesktopFixture()
        let config = request(.helium)
        let session = try GeminiSession(request: config, desktop: desktop)
        await desktop.rejectNextSend()
        await #expect(throws: ProviderFailure(VPErrorCode.desktopUnconfirmed)) { try await session.startTurn(turn(config)) }
        #expect(await desktop.sent.count == 1)
        await session.close()
    }

    @Test func restoreAndInterruptOnlyTheBoundConversation() async throws {
        let desktop = DesktopFixture()
        let first = request(.helium, resume: "sidebar.conversation.first")
        var second = request(.neon)
        second.isScratchWorkspace = true
        let a = try GeminiSession(request: first, desktop: desktop)
        let b = try GeminiSession(request: second, desktop: desktop)
        try await a.startTurn(turn(first))
        try await b.startTurn(turn(second))
        await #expect(throws: ProviderFailure.self) { try await a.startTurn(turn(first)) }
        try await a.interrupt()
        try await a.interrupt()
        #expect(await desktop.stopped == ["sidebar.conversation.first"])
        #expect(await desktop.sent.count == 2)
        #expect(await desktop.sent.last?.folder == nil)
        var reader = a.events.makeAsyncIterator()
        #expect(await reader.next()?.event == .sessionReady(nativeSessionID: "sidebar.conversation.first"))
        _ = await reader.next()
        #expect(await reader.next()?.event == .turnCompleted(.interrupted))
        await a.close()
        await b.close()
    }
}
