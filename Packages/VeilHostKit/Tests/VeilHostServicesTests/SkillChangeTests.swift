import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
@testable import VeilHostServices

/// Keep each production driver's isolation profile and replace only the CLI.
private final class SkillDriver: ProviderDriver {
    let kind: String
    let descriptor: DriverDescriptor
    let events = OSAllocatedUnfairLock(initialState: [String]())
    let writerConflicts = OSAllocatedUnfairLock(initialState: 0)

    init(_ driver: any ProviderDriver) {
        kind = driver.kind
        descriptor = driver.descriptor
    }

    func verifyInstallation(_ context: ProbeContext, isolation: AgentIsolation) async throws {}
    func probe(_ context: ProbeContext) async -> ProbeResult { await ReplayDriver().probe(context) }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        let directory = try #require(descriptor.isolation?.skillDirectory)
        let home = try #require(request.environment["HOME"])
        let native = request.resumeNativeSessionID ?? request.sessionID.rawValue
        if request.resumeNativeSessionID != nil, writerConflicts.withLock({ left in
            guard left > 0 else { return false }
            left -= 1
            return true
        }) {
            events.withLock { $0.append("busy") }
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["message": "session \(native) already has an active writer"])
        }
        events.withLock { $0.append(request.resumeNativeSessionID == nil ? "open" : "resume \(native)") }
        return SkillSession(native: native, file: "\(home)/\(directory)/demo/SKILL.md", events: events)
    }
}

private final class SkillSession: ProviderSession {
    let capabilities = ReplayDriver.capabilities
    let events: AsyncStream<SessionEvent>
    private let output: AsyncStream<SessionEvent>.Continuation
    private let log: OSAllocatedUnfairLock<[String]>
    private let file: String
    private let loaded: OSAllocatedUnfairLock<Bool>

    init(native: String, file: String, events: OSAllocatedUnfairLock<[String]>) {
        self.file = file
        log = events
        loaded = OSAllocatedUnfairLock(initialState: FileManager.default.fileExists(atPath: file))
        (self.events, output) = AsyncStream.makeStream()
        output.yield(SessionEvent(.sessionReady(nativeSessionID: native)))
    }

    func reloadSkills() async throws {
        log.withLock { $0.append("reload") }
        loaded.withLock { $0 = FileManager.default.fileExists(atPath: file) }
    }

    func startTurn(_ turn: TurnStart) async throws {
        let enabled = loaded.withLock { $0 }
        #expect(FileManager.default.fileExists(atPath: file) == enabled)
        log.withLock { $0.append("\(turn.input.map(\.text).joined()) \(enabled)") }
        output.yield(SessionEvent(.turnCompleted(.completed)))
    }

    func close() async {
        log.withLock { $0.append("close") }
        output.finish()
    }
    func steer(_ input: TurnInput) async throws {}
    func interrupt() async throws {}
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {}
}

struct SkillChangeTests {
    @Test(arguments: DriverRegistry.builtInDrivers().map(\.kind))
    func editsOnlyRefreshAffectedConversations(kind: String) async throws {
        let driver = SkillDriver(try #require(DriverRegistry.builtInDrivers().first { $0.kind == kind }))
        let drivers = DriverRegistry([driver])
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let package = root.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "---\nname: demo\ndescription: test\n---\nhello".write(to: package.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let env = AgentEnvironment(data: root, base: { ["PATH": "/bin:/usr/bin"] })
        let library = try AgentLibrary(store: store, environment: env, drivers: drivers, apiKeys: InMemorySecretVault())
        let profile = try #require(driver.descriptor.isolation)
        var record = InstanceRecord(id: .make(), driver: kind, authMode: .vendorCLI, state: .ready,
                                    capabilities: ReplayDriver.capabilities, models: [], version: profile.version)
        record.executablePath = "/usr/bin/false"
        defer { env.remove(record.id) }
        let pump = EventPump { _ in }
        let manager = SessionManager(drivers: drivers, pump: pump, library: library, instance: { [record] _ in record },
                                     observer: TeamNoopObserver(), traceDirectory: nil)
        let project = ProjectID.make()
        let sibling = StartTurnEffect(threadID: .make(), turnID: .make(), sessionID: .make(), instanceID: record.id,
                                      driver: kind, selection: .init(instance: record.id), runtimeMode: .supervised,
                                      workspacePath: root.path, input: [.init(itemID: .make(), text: "sibling")], projectID: .make())
        #expect(await manager.startTurn(sibling).outcome == .delivered)
        driver.events.withLock { $0.removeAll() }
        var turn = StartTurnEffect(threadID: .make(), turnID: .make(), sessionID: .make(), instanceID: record.id,
                                   driver: kind, selection: .init(instance: record.id), runtimeMode: .supervised,
                                   workspacePath: root.path, input: [.init(itemID: .make(), text: "first")], projectID: project)
        #expect(await manager.startTurn(turn).outcome == .delivered)
        let native = turn.sessionID.rawValue
        turn.resumeNativeSessionID = native
        let saved = try await library.change(.skillPut, request: .with { $0.importPath = package.path }, records: [record], command: "import")
        let skill = try #require(saved.skills.first)
        func setEnabled(_ enabled: Bool, revision: UInt64) async throws -> UInt64 {
            try await library.change(.skillPut, request: .with {
                $0.revision = revision; $0.id = skill.id; $0.skill = skill
                $0.skill.projectOverrides[project.rawValue] = enabled
            }, records: [record], command: "edit-\(revision)").revision
        }
        // The import is disabled for this project before its next turn.
        let off = try await setEnabled(false, revision: saved.revision)
        turn.turnID = .make()
        turn.input = [.init(itemID: .make(), text: "unchanged")]
        #expect(await manager.startTurn(turn).outcome == .delivered)
        #expect(driver.events.withLock { $0 } == ["open", "first false", "unchanged false"])

        let on = try await setEnabled(true, revision: off)
        turn.turnID = .make()
        turn.input = [.init(itemID: .make(), text: "enabled")]
        #expect(await manager.startTurn(turn).outcome == .delivered)
        _ = try await setEnabled(false, revision: on)
        turn.turnID = .make()
        turn.input = [.init(itemID: .make(), text: "disabled")]
        #expect(await manager.startTurn(turn).outcome == .delivered)
        let refresh = profile.supportsSkillReload ? ["reload"] : ["close", "resume \(native)"]
        let expected = ["open", "first false", "unchanged false"] + refresh + ["enabled true"] + refresh + ["disabled false"]
        #expect(driver.events.withLock { $0 } == expected)

        if !profile.supportsSkillReload {
            // Retry the native open only. Persistent writer conflicts must
            // return to the engine for its one-time handoff before delivery.
            let current = await library.list([record])
            let next = try await setEnabled(true, revision: current.revision)
            driver.writerConflicts.withLock { $0 = 1 }
            turn.turnID = .make()
            turn.input = [.init(itemID: .make(), text: "again")]
            #expect(await manager.startTurn(turn).outcome == .delivered)
            #expect(driver.events.withLock { Array($0.suffix(4)) } == ["close", "busy", "resume \(native)", "again true"])
            _ = try await setEnabled(false, revision: next)
            driver.writerConflicts.withLock { $0 = 2 }
            turn.turnID = .make()
            turn.input = [.init(itemID: .make(), text: "blocked")]
            #expect(await manager.startTurn(turn).outcome == .resumeRefused)
            #expect(driver.events.withLock { Array($0.suffix(3)) } == ["close", "busy", "busy"])
        }
        #expect(await manager.isLive(sibling.sessionID))
        await manager.closeAll()
        await pump.stop()
    }
}
