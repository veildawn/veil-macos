import Foundation
import Testing
@testable import VeilEngine
@testable import VeilHostServices

@Suite struct HandoffReaderTests {
    @Test(arguments: ["Try again", "Continue instead"])
    func rejectedStartIsNotDuplicatedWhenResendingTheSamePrompt(next: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try EngineStore(path: directory.appendingPathComponent("host.sqlite").path)
        let thread = ThreadID.make(), turn = TurnID.make(), id = ItemID.make()
        let selection = ModelSelection(instance: .make())
        try await store.pool.write { db in
            for index in 1...3 {
                let text = index == 3 ? next : "Try again"
                let turnID = index == 3 ? turn : .make()
                let item = ItemRecord(id: index == 3 ? id : .make(), threadID: thread, turnID: turnID,
                                      ordinal: UInt64(index), kind: .userMessage, status: .completed, textLength: text.utf8.count,
                                      createdAt: Date(), updatedAt: Date())
                let record = TurnRecord(id: turnID, threadID: thread, ordinal: UInt32(index),
                                        status: index == 3 ? .starting : .failed, selection: selection, isRouted: false,
                                        inputItemIDs: [item.id], providerAccepted: false, queuedAt: Date(), startedAt: Date())
                try EngineStore.project(.turn(record), into: db)
                try EngineStore.project(.item(item), into: db)
                try EngineStore.project(.text(.init(itemID: item.id, threadID: thread, text: text, replace: false)), into: db)
            }
        }
        let effect = StartTurnEffect(threadID: thread, turnID: turn, sessionID: .make(), instanceID: selection.instance,
                                     driver: "beta", selection: selection, runtimeMode: .fullAccess, workspacePath: "/workspace",
                                     input: [TurnInput(itemID: id, text: next)])
        let spec = HandoffSpec(itemID: .make(), afterOrdinal: 0, beforeOrdinal: 4, fromDriver: "alpha",
                               toDriver: "beta", resumed: false, afterTurnOrdinal: 0)
        let material = try await HandoffReader(store: store, dataDirectory: DataDirectory(directory.path)).material(for: effect, spec)
        #expect((material.originalRequest == nil) == (next == "Try again"))
        #expect(Handoff.compose(material).text.contains("Try again") == (next != "Try again"))
    }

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
        let material = try await HandoffReader(store: store, dataDirectory: DataDirectory(directory.path)).material(for: effect, spec)
        let result = Handoff.compose(material)
        #expect(result.text.contains("## Original request\nrequest-1"))
        #expect(result.text.contains("User: request-2"))
        #expect(!result.text.contains("request-\(cutoff)"))
        #expect(result.manifest["windowed"] == "1")
        #expect(result.manifest["commands"] == "12")
    }
}

extension HandoffReaderTests {
    @Test func excludesSecretsApprovalsAndDecisionsOutsideTheGap() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try EngineStore(path: directory.appendingPathComponent("host.sqlite").path)
        let thread = ThreadID.make(), turn = TurnID.make()
        try await store.pool.write { db in
            for (kind, id) in [(RequestKind.question, turn), (.mcpElicitation, turn), (.question, TurnID.make())] {
                let answers = RequestDecision(kind: .answer, answers: [
                    .init(questionID: "color", values: ["Blue"]),
                    .init(questionID: "private", values: ["redacted"]),
                ])
                let request = RequestRecord(id: .make(), threadID: thread, presentThreadID: thread, turnID: id,
                                            nativeID: "card", kind: kind, risk: .low, status: .resolved,
                                            questions: [.init(id: "color", text: "Which color?"),
                                                        .init(id: "private", text: "Private field", secret: true)],
                                            resolution: .init(decision: answers, resolvedAt: Date()), createdAt: Date())
                try EngineStore.project(.request(request), into: db)
            }
        }
        #expect(try store.handoffAnswers(in: thread, turns: [turn]) == [.init(question: "Which color?", answer: "Blue")])
    }
}
