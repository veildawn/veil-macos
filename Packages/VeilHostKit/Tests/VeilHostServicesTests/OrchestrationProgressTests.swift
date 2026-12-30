import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilTransport
@testable import VeilHostServices

@Suite(.serialized) struct OrchestrationProgressTests {
    @Test func firstTurnPolicyCheckLinksAndStableHistoryAcrossTurns() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let command = "swift test --filter RetryTests"
        let report = ReplayScript.Action.tool(id: "goal", name: "veil_goal_report",
            arguments: #"{"verdict":"met","evidence":"Tested the change","remaining":[]}"#)
        let script = ReplayScript(turns: [
            [.plan([.init(text: "Fix", status: .completed), .init(text: "Test", status: .inProgress)]),
             .command(id: "failure", command: command, approval: false, exitCode: 1, output: "Failure"),
             report],
            [.plan([.init(text: "Fix", status: .completed), .init(text: "Test", status: .completed)]),
             .command(id: "pass", command: command, approval: false, exitCode: 0, output: "Pass"),
             report]
        ])
        let host = try await fixture.start(script: script)
        do {
            let (server, app) = InMemoryTransport.pair()
            host.serve(server)
            let client = VPClient(transport: app)
            defer { client.close() }
            _ = try await client.handshake(kind: .macApp, appVersion: "test")
            let list = try await client.call(.providerList)
            let agent = try #require(list.providers.first { $0.driver == "replay" })
            let profile = VPOrchestratorProfile.with { $0.name = "Example"; $0.primary.instanceID = agent.id }
            _ = try await client.call(.orchestratorPut, .with {
                $0.settings.active = profile.name
                $0.settings.presets = [profile]
                $0.settings.defaultMode = .direct
            })
            let request = VPThreadCreateRequest.with {
                $0.selection = profile.primary
                $0.workMode = .orchestrated
                $0.initialMessage.text = "Protect against duplicate retries"
                $0.initialPolicy.requiredCheck = "  " + command + " "
                $0.initialPolicy.parallelism = 2
                $0.initialPolicy.constraints = "Keep the public API"
                $0.initialPolicy.acceptance = "Tests pass"
            }
            let cli = try await fixture.client()
            defer { cli.close() }
            await #expect(throws: Error.self) { try await cli.call(.threadCreate, request) }
            let created = try await client.call(.threadCreate, request)

            func read(_ size: UInt32, before: VPThreadDecisionCursor? = nil) async throws -> VPThreadProgress {
                try await client.call(.threadProgressGet, .with {
                    $0.threadID = created.threadID
                    $0.historyLimit = size
                    if let before { $0.before = before }
                })
            }
            func awaitPhase(_ phase: String) async throws -> VPThreadProgress {
                let limit = ContinuousClock.now.advanced(by: .seconds(8))
                while ContinuousClock.now < limit {
                    let response = try await read(200)
                    if response.phase == phase && !response.active { return response }
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw CancellationError()
            }

            let first = try await awaitPhase("incomplete")
            #expect(first.policy.requiredCheck == command)
            #expect(first.policy.constraints == request.initialPolicy.constraints && first.policy.parallelism == 2)
            #expect(first.activeSteps == [1] && first.finished == 1)
            #expect(first.failedCheckCount == 1 && !first.checkPassed)
            let failed = try #require(first.history.first { $0.action == "checkFailed" })
            #expect(first.failedCheckItemIds == [failed.itemID])
            #expect(first.requiredCheckItemID == failed.itemID && first.requiredCheckStatus == "failed")
            let items = try host.context.store.items(in: ThreadID(created.threadID), before: nil, limit: 50, maxTextBytes: 1024)
            #expect(items.items.first { $0.item.id.rawValue == failed.itemID }?.item.command?.exitCode == 1)
            let compact = try await read(0)
            #expect(compact.history.isEmpty && !compact.hasNextHistory && compact.phase == first.phase)
            let one = try await read(1)
            #expect(one.history.count == 1 && one.hasNextHistory)
            #expect(one.history.first == first.history.first)

            _ = try await client.call(.turnSend, .with {
                $0.threadID = created.threadID
                $0.message.text = "Continue the current goal"
            })
            let finished = try await awaitPhase("verified")
            #expect(finished.objective == first.objective)
            #expect(finished.checkPassed && finished.failedCheckCount == 0 && finished.failedCheckItemIds.isEmpty)
            #expect(finished.activeSteps.isEmpty && finished.finished == 2)
            #expect(finished.requiredCheckStatus == "passed")
            #expect(finished.history.contains { $0.itemID == finished.requiredCheckItemID && $0.action == "checkPassed" })
            let older = try await read(100, before: one.nextHistory)
            #expect(older.history == Array(first.history.dropFirst()))
            #expect(!older.hasNextHistory && older.nodes.isEmpty && !older.hasPolicy)
            var page = try await read(2)
            var events = page.history
            while page.hasNextHistory, events.count < finished.history.count + 3 {
                page = try await read(2, before: page.nextHistory)
                #expect(!page.history.isEmpty && page.history.count <= 2)
                events += page.history
            }
            #expect(events == finished.history && !page.hasNextHistory)
            #expect(events.contains { $0.itemID == failed.itemID && $0.action == "checkFailed" })
            let edit = VPThreadPolicyPut.with {
                $0.threadID = created.threadID
                $0.expected = finished.policy
                $0.policy = finished.policy
                $0.policy.parallelism = 3
            }
            _ = try await client.call(.threadPolicyPut, edit)
            _ = try await client.call(.threadPolicyPut, edit)
            let updated = try await read(200)
            #expect(updated.history.count == finished.history.count + 1 && updated.checkPassed)
            var stale = edit
            stale.policy.constraints = "Overwrite from a stale window"
            do {
                _ = try await client.call(.threadPolicyPut, stale)
                Issue.record("Concurrent changes must be reported")
            } catch let error as VPRemoteError {
                #expect(error.error.code == VPErrorCode.commandConflict)
            }
            let preserved = try await read(0)
            #expect(preserved.policy == edit.policy && preserved.checkPassed)
            stale.expected = preserved.policy
            _ = try await client.call(.threadPolicyPut, stale)
            let invalidated = try await read(0)
            #expect(!invalidated.checkPassed && invalidated.requiredCheckStatus.isEmpty)
            #expect(invalidated.requiredCheckItemID.isEmpty && invalidated.phase == "unverified")
            await #expect(throws: Error.self) {
                try await cli.call(.threadProgressGet, .with { $0.threadID = created.threadID })
            }
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }
}
