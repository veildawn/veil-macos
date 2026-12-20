import Foundation
import Testing
@testable import VeilEngine
@testable import VeilHostServices

@Suite struct HandoffReaderTests {
    @Test func commandFloodCannotDisplaceCorrectionsOrCrossTheForkCutoff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try EngineStore(path: directory.appendingPathComponent("host.sqlite").path)
        let source = ThreadID.make()
        let cutoff = UInt64(HandoffReader.window + 5)
        try await store.pool.write { db in
            for ordinal in 1...cutoff {
                let message = ordinal <= 2 || ordinal == cutoff
                let text = message ? "request-\(ordinal)" : ""
                let item = ItemRecord(id: .make(), threadID: source, ordinal: ordinal, kind: message ? .userMessage : .command,
                                      status: .completed, command: message ? nil : CommandDetails(command: "echo ok", exitCode: 0),
                                      textLength: text.utf8.count, createdAt: Date(), updatedAt: Date())
                try EngineStore.project(.item(item), into: db)
                if message {
                    try EngineStore.project(.text(.init(itemID: item.id, threadID: source, text: text, replace: false)), into: db)
                }
            }
        }
        let instance = InstanceID.make()
        let effect = StartTurnEffect(threadID: .make(), turnID: .make(), sessionID: .make(), instanceID: instance, driver: "beta",
                                     selection: .init(instance: instance), runtimeMode: .fullAccess, workspacePath: "/workspace", input: [])
        let spec = HandoffSpec(itemID: .make(), afterOrdinal: 0, beforeOrdinal: cutoff, fromDriver: "alpha",
                               toDriver: "beta", resumed: false, sourceThreadID: source)
        let material = try await HandoffReader(store: store).material(for: effect, spec)
        let result = Handoff.compose(material)
        #expect(result.text.contains("## Original request\nrequest-1"))
        #expect(result.text.contains("User: request-2"))
        #expect(!result.text.contains("request-\(cutoff)"))
        #expect(result.manifest["windowed"] == "1")
        #expect(result.manifest["commands"] == "12")
    }
}
