import CryptoKit
import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct MinimaxProviderTests {
    private final class RequestRecorder: @unchecked Sendable {
        private let state: OSAllocatedUnfairLock<[(method: String, url: String)]>

        init() { state = .init(initialState: []) }

        func record(_ request: URLRequest) {
            let entry = (request.httpMethod ?? "", request.url?.absoluteString ?? "")
            state.withLock { $0.append(entry) }
        }

        func snapshot() -> [(method: String, url: String)] { state.withLock { $0 } }
    }

    private func fixture() throws -> (home: URL, data: URL, env: [String: String]) {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("veil-minimax-test-\(UUID().uuidString)")
        let home = base.appendingPathComponent("home")
        try fm.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = home.appendingPathComponent(".minimax")
        let env = [
            "HOME": home.path,
            "VEIL_AGENT_INSTANCE": "pin_test_minimax",
            "MINIMAX_DATA_DIR": data.path,
            "MAVIS_DATA_DIR": data.path,
        ]
        return (home, data, env)
    }

    private func writeJSON(_ url: URL, _ value: JSONValue) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try value.serialized().write(to: url, options: [.atomic])
    }

    private func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func encodeURIComponent(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    @Test func steerErrorMappingNeverResendsPostDeliveryAdmissions() {
        let postDelivery = [
            "Steering cannot activate a new Turn for an ACP prompt.",
            "The steer result did not match the active ACP prompt Turn.",
        ]
        for message in postDelivery {
            let err = ACPSession.minimaxSteerError(.init(code: -32602, message: message, data: nil))
            #expect(SteeringError.deliveryIsUncertain(err))
            #expect(!(err is ProviderFailure))
        }

        let preDelivery = ACPSession.minimaxSteerError(.init(
            code: -32602, message: "Steering requires an admitted, active ACP prompt Turn for this Session.", data: nil))
        #expect(!SteeringError.deliveryIsUncertain(preDelivery))
        #expect((preDelivery as? ProviderFailure)?.error.code == VPErrorCode.threadNotRunning)

        let busy = ACPSession.minimaxSteerError(.init(
            code: -32603, message: "Session already has an active Turn",
            data: ["code": "local_session_busy"]))
        #expect((busy as? ProviderFailure)?.error.code == VPErrorCode.threadNotRunning)
        #expect(!SteeringError.deliveryIsUncertain(busy))
    }

    @Test func questionnaireLabelsRoundTripThroughSharedMapping() throws {
        let longName = "Label — " + String(repeating: "长", count: 300)
        let options: [JSONValue] = [
            ["optionId": "questionnaire:q1:a", "name": "  Option A  ", "kind": "allow_once"],
            ["optionId": "questionnaire:q1:b", "name": .string(longName), "kind": "allow_once"],
            ["optionId": "questionnaire:q1:cancel", "name": "Cancel", "kind": "reject_once"],
        ]
        let params: JSONValue = [
            "toolCall": ["toolCallId": "tc-q1", "title": "Pick one"],
            "options": .array(options),
        ]
        let request = try #require(ACPMinimaxSupport.userInputRequest(native: "req-1", params: params))
        #expect(request.kind == .question)
        let question = try #require(request.questions.first)
        #expect(question.options.count == 2)

        let expectedIDs = ["questionnaire:q1:a", "questionnaire:q1:b"]
        for (index, option) in question.options.enumerated() {
            let decision = RequestDecision(kind: .answer, answers: [.init(questionID: question.id, values: [option.label])])
            let response = ACPMinimaxSupport.userInputResponse(options: options, decision: decision)
            #expect(response["outcome"]?["outcome"]?.string == "selected")
            #expect(response["outcome"]?["optionId"]?.string == expectedIDs[index])
        }

        let decline = ACPMinimaxSupport.userInputResponse(
            options: options, decision: RequestDecision(kind: .decline))
        #expect(decline["outcome"]?["optionId"]?.string == "questionnaire:q1:cancel")

        let ordinary: JSONValue = [
            "toolCall": ["toolCallId": "tc-tool", "title": "Run bash"],
            "options": [["optionId": "allow-once", "name": "Allow once", "kind": "allow_once"]],
        ]
        #expect(ACPMinimaxSupport.userInputRequest(native: "req-2", params: ordinary) == nil)
    }

    @Test func readModelMetadataMapsEffortsAndForcedOff() {
        var model = ModelInfo(id: "m1")
        let entry: JSONValue = [
            "_meta": [
                "minimax-code/model": [
                    "variant": "high",
                    "thinking": [
                        "mode": "adaptive",
                        "effortOptions": .array(["low", "high", "high"]),
                        "defaultEffort": "low",
                    ],
                ],
            ],
        ]
        ACPMinimaxSupport.readModelMetadata(entry: entry, model: &model)
        #expect(model.efforts == ["low", "high"])
        #expect(model.defaultEffort == "low")
        #expect(model.effortOptionsKnown)

        var forced = ModelInfo(id: "m2")
        let forcedEntry: JSONValue = [
            "_meta": ["minimax-code/model": ["thinking": ["mode": "forced_off", "effortOptions": ["high"]]]],
        ]
        ACPMinimaxSupport.readModelMetadata(entry: forcedEntry, model: &forced)
        #expect(forced.efforts.isEmpty)
        #expect(forced.defaultEffort == nil)
        #expect(forced.effortOptionsKnown)
    }

    private func backgroundLaunch(callID: String, taskID: String, sid: String) -> JSONValue {
        [
            "toolCallId": .string(callID), "name": "task", "status": "completed",
            "rawInput": ["description": "Explore repo", "agent_name": "explore", "run_in_background": true],
            "rawOutput": [
                "text": .string("<task_background task_id=\"\(taskID)\" session_id=\"\(sid)\">\nStarted background task \(taskID).\n</task_background>"),
                "details": ["status": "started", "task_id": .string(taskID), "sub_session_id": .string(sid)],
            ],
        ]
    }

    @Test func backgroundTaskStaysRunningThroughAckAndCompletesOnSnapshot() throws {
        var children = MinimaxChildren()
        let launch = children.toolCall(call: backgroundLaunch(callID: "tc-bg", taskID: "task-1", sid: "sub-1"),
                                       turn: "turn-1", activeTurn: "turn-1")
        #expect(launch.handled)
        #expect(launch.changes.first?.item.status == .inProgress)
        #expect(launch.changes.first?.turn == "turn-1")

        // A task_output read without a task status in rawOutput must not inherit the ACP call's "completed" status.
        let partialOutput: JSONValue = [
            "toolCallId": "tc-out-1", "name": "task_output", "status": "completed",
            "rawInput": ["task_id": "task-1"],
            "rawOutput": ["text": "partial output so far"],
        ]
        let partial = children.toolCall(call: partialOutput, turn: "turn-1", activeTurn: "turn-1")
        #expect(partial.handled)
        #expect(partial.changes.isEmpty)

        let snapshot: JSONValue = [
            "sessionId": "root-session",
            "snapshot": ["members": [["sessionId": "sub-1", "status": "completed", "task": "Explore repo"]]],
        ]
        let completed = children.receiveDelegationUpdate(snapshot, activeTurn: "turn-1")
        #expect(completed.last?.item.status == .completed)
    }

    @Test func sessionRoutesLateCompletionOnlyForKnownChild() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1],
            "session/new": ["sessionId": "s", "configOptions": [
                ["id": "mode", "type": "select", "category": "_permission", "currentValue": "default"],
            ]],
        ])
        defer { server.finish() }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let selection = ModelSelection(instance: .make())
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: selection.instance, workspacePath: "/w",
                                     selection: selection, runtimeMode: .supervised, resumeNativeSessionID: nil, environment: [:])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .minimax, request: request)
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .supervised))
        let requests = await server.waitForRequests(3)
        let prompt = try #require(requests.first { $0["method"] == "session/prompt" })
        func update(_ frame: JSONValue) {
            session.handle(.notification(method: "session/update", params: ["sessionId": "s", "update": frame]))
        }
        var launch = try #require(backgroundLaunch(callID: "launch", taskID: "task-1", sid: "sub-1").object)
        launch["sessionUpdate"] = "tool_call"
        update(.object(launch))
        server.reply(to: prompt, result: ["stopReason": "end_turn"])
        var events = session.events.makeAsyncIterator()
        var started: SessionEvent?
        while let event = await events.next() {
            if case .itemStarted = event.event { started = event }
            if case .turnCompleted = event.event { break }
        }
        let first = try #require(started)
        update(["sessionUpdate": "tool_call_update", "toolCallId": "unknown", "status": "completed"])
        update(["sessionUpdate": "tool_call_update", "toolCallId": "launch", "status": "completed",
                "rawOutput": ["details": ["status": "succeeded", "final_text": "Done"]]])
        await session.close()
        var late: [SessionEvent] = []
        while let event = await events.next() { late.append(event) }
        #expect(late.count == 1)
        let last = try #require(late.first)
        #expect(last.nativeTurnID == first.nativeTurnID)
        guard case let .itemStarted(original) = first.event, case let .itemCompleted(item) = last.event else {
            Issue.record("Expected one completion for the original child")
            return
        }
        #expect(item.nativeID == original.nativeID)
        #expect(item.status == .completed)
        #expect(item.toolCall?.resultSummary == "Done")
    }

    @Test func appendedChildFinishesOnSnapshotAfterAcceptance() throws {
        var children = MinimaxChildren()
        let launch = backgroundLaunch(callID: "c", taskID: "t", sid: "sub")
        let first = children.toolCall(call: launch, turn: "one", activeTurn: "one")
        let snapshot: JSONValue = ["snapshot": ["members": [["sessionId": "sub", "status": "completed"]]]]
        #expect(children.receiveDelegationUpdate(snapshot, activeTurn: "one").first?.item.status == .completed)
        let pending: JSONValue = ["toolCallId": "a", "name": "task_append", "status": "in_progress",
                                  "rawInput": ["task_id": "t", "content": "Continue"]]
        #expect(children.toolCall(call: pending, turn: "two", activeTurn: "two").changes.isEmpty)
        let accepted: JSONValue = ["toolCallId": "a", "status": "completed",
                                   "rawOutput": ["details": ["accepted": true, "task_id": "t2", "sub_session_id": "sub"]]]
        let resumed = children.toolCall(call: accepted, turn: "two", activeTurn: "two")
        #expect(resumed.changes.first?.item.status == .inProgress)
        let finished = try #require(children.receiveDelegationUpdate(snapshot, activeTurn: nil).first)
        #expect(finished.turn == "two")
        #expect(finished.item.status == .completed)
        #expect(finished.item.nativeID == first.changes.first?.item.nativeID)
        #expect(children.receiveDelegationUpdate(snapshot, activeTurn: nil).isEmpty)
        let rejected: JSONValue = ["toolCallId": "b", "name": "task_append", "status": "completed",
                                   "rawInput": ["task_id": "t2"], "rawOutput": ["details": ["accepted": false]]]
        let refusal = children.toolCall(call: rejected, turn: "three", activeTurn: "three")
        #expect(refusal.handled && refusal.changes.isEmpty)
    }

    @Test func staleRunningTaskFromOldTurnDoesNotStealNewSnapshotMember() throws {
        var children = MinimaxChildren()
        let oldLaunch: JSONValue = [
            "toolCallId": "tc-old", "name": "task", "status": "in_progress",
            "rawInput": ["description": "Same task", "agent_name": "a"],
        ]
        let oldResult = children.toolCall(call: oldLaunch, turn: "turn-old", activeTurn: "turn-old")
        #expect(oldResult.handled)
        #expect(!oldResult.changes.isEmpty)

        let member: JSONValue = ["sessionId": "sub-new", "status": "running", "task": "Same task"]
        let snapshot: JSONValue = ["sessionId": "root", "snapshot": ["members": .array([member])]]

        let first = children.receiveDelegationUpdate(snapshot, activeTurn: "turn-new")
        #expect(first.isEmpty)
        let second = children.receiveDelegationUpdate(snapshot, activeTurn: "turn-new")
        #expect(second.contains { $0.turn == "turn-new" && $0.item.status == .inProgress })
        #expect(second.allSatisfy { $0.turn != "turn-old" })
    }

    @Test func prepareAPIKeyProbesBothRegionsAndSavesPreferredRegion() async throws {
        let fx = try fixture()
        defer { try? FileManager.default.removeItem(at: fx.home.deletingLastPathComponent()) }
        let recorder = RequestRecorder()

        try await MinimaxAccountUsage.prepareAPIKey(
            "sk-example",
            context: ProbeContext(instanceID: InstanceID("pin_test_minimax"), environment: fx.env),
            httpFetch: { request in
                recorder.record(request)
                let host = request.url?.host ?? ""
                if host == "api.minimaxi.com" { return (401, Data()) }
                if host == "api.minimax.io" { return (200, Data(#"{"data":[{"id":"example-model"}]}"#.utf8)) }
                Issue.record("unexpected host \(host)")
                return (500, Data())
            })
        #expect(MinimaxAccountUsage.preferredRegionCode(environment: fx.env) == "en")
        var keyEnv = fx.env
        keyEnv["MCODE_PROVIDER_API_KEY"] = "sk-example"
        #expect(MinimaxAccountUsage.resolveAPIKeyAuthMethod(
            environment: keyEnv, methods: ["minimax-code-api-key", "minimax-code-api-key-global"]) == "minimax-code-api-key-global")
        let urls = recorder.snapshot().compactMap { $0.url }.sorted()
        #expect(urls.contains("https://api.minimaxi.com/anthropic/v1/models"))
        #expect(urls.contains("https://api.minimax.io/anthropic/v1/models"))

        do {
            try await MinimaxAccountUsage.prepareAPIKey(
                "bad-key",
                context: ProbeContext(instanceID: InstanceID("pin_test_minimax"), environment: fx.env),
                httpFetch: { _ in (401, Data()) })
            Issue.record("Expected invalid API key to be rejected")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.invalidArgument)
        }
    }

    @Test func keyRemovalRefusesAmbiguousOrLinkedConfiguration() throws {
        let fx = try fixture()
        defer { try? FileManager.default.removeItem(at: fx.home.deletingLastPathComponent()) }
        let context = ProbeContext(instanceID: InstanceID("pin_test_minimax"), environment: fx.env)
        try FileManager.default.createDirectory(at: fx.data, withIntermediateDirectories: true)
        let file = fx.data.appendingPathComponent("config.yaml")
        let other = fx.home.appendingPathComponent("other.yaml")
        let source = "minimax_api: {apiKey: sk-example}"
        try source.write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: ProviderFailure.self) { try ACPMinimaxSupport.removeStoredAPIKey(context) }
        #expect(try String(contentsOf: file, encoding: .utf8) == source)
        try FileManager.default.moveItem(at: file, to: other)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        #expect(throws: ProviderFailure.self) { try ACPMinimaxSupport.removeStoredAPIKey(context) }
        #expect(try String(contentsOf: other, encoding: .utf8) == source)
    }

    @Test func invalidModelResponsesCannotChangeRegion() async throws {
        let fx = try fixture()
        defer { try? FileManager.default.removeItem(at: fx.home.deletingLastPathComponent()) }
        let context = ProbeContext(instanceID: InstanceID("pin_test_minimax"), environment: fx.env)
        try MinimaxAccountUsage.savePreferredRegion("en", environment: fx.env)
        for body in ["<html>Login</html>", "{}", "null", #"{"data":[{}]}"#, #"{"error":{},"data":[{"id":"m"}]}"#] {
            do {
                try await MinimaxAccountUsage.prepareAPIKey("sk-example", context: context, httpFetch: { request in
                    request.url?.host == "api.minimax.io" ? (401, Data()) : (200, Data(body.utf8))
                })
                Issue.record("Malformed model response accepted")
            } catch let error as DomainError {
                #expect(error.code == (body.contains("error") ? VPErrorCode.invalidArgument : VPErrorCode.providerUsageNetwork))
            }
            #expect(MinimaxAccountUsage.preferredRegionCode(environment: fx.env) == "en")
        }
    }

    @Test func oauthRequiresCurrentRegionalLoginAndExactCredential() async throws {
        let fx = try fixture()
        defer { try? FileManager.default.removeItem(at: fx.home.deletingLastPathComponent()) }
        let context = ProbeContext(instanceID: InstanceID("pin_test_minimax"), environment: fx.env)
        let oauth = try installOAuthFixture(data: fx.data)
        func expectSignedOut() async throws {
            do {
                _ = try await MinimaxAccountUsage.fetch(context, httpFetch: { _ in
                    Issue.record("Unexpected quota request with unverified credentials")
                    return (401, Data())
                })
                Issue.record("Expected signed-out account")
            } catch let failure as ProviderFailure {
                #expect(failure.error.code == VPErrorCode.providerNotLoggedIn)
            }
        }
        try MinimaxAccountUsage.savePreferredRegion("en", environment: fx.env)
        try await expectSignedOut()
        try MinimaxAccountUsage.savePreferredRegion("cn", environment: fx.env)
        let state = try #require(try JSONValue.parse(oauth.beforeState).object)
        for (field, value) in [("status", JSONValue.string("anonymous")), ("generation", 4), ("region", "en")] {
            var changed = state
            changed[field] = value
            try writeJSON(oauth.authState, .object(changed))
            try await expectSignedOut()
        }
        try oauth.beforeState.write(to: oauth.authState)
        try writeJSON(oauth.authJSON, ["schemaVersion": 1, "records": [
            "other": ["clientId": "mcode-public", "generation": 3, "accessToken": "decoy"]]])
        try await expectSignedOut()
    }

    /// Writes a realistic mcode split credential fixture (auth-state.json + auth.json) and a stale local-runtime snapshot.
    private func installOAuthFixture(data: URL) throws -> (authJSON: URL, authState: URL, beforeAuth: Data, beforeState: Data) {
        let authHome = data.appendingPathComponent("auth", isDirectory: true).path
        let hash = Data(SHA256.hash(data: Data("\(authHome)\0mcode-public".utf8)))
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let exactKey = "com.minimax.mcode.oauth.prod.cn\0\(hash)"
        let dir = data.appendingPathComponent("auth/prod/cn/mcode-public", isDirectory: true)
        let authURL = dir.appendingPathComponent("auth.json")
        let stateURL = dir.appendingPathComponent("auth-state.json")
        let realRecord: JSONValue = [
            "schemaVersion": 1, "accessToken": "file-access-token", "refreshToken": "refresh-secret",
            "tokenType": "Bearer", "clientId": "mcode-public", "scopes": .array(["agent.default"]),
            "audience": "agent-backend", "expiresAtMs": 9_999_999_999_999, "generation": 3, "loginEpoch": "epoch-1",
        ]
        let decoy: JSONValue = [
            "schemaVersion": 1, "accessToken": "decoy-token", "refreshToken": "decoy-refresh",
            "tokenType": "Bearer", "clientId": "mcode-public", "scopes": .array(["agent.default"]),
            "audience": "agent-backend", "expiresAtMs": 9_999_999_999_999, "generation": 1,
        ]
        try writeJSON(authURL, ["schemaVersion": 1, "records": [exactKey: realRecord, "zz-other": decoy]])
        try writeJSON(stateURL, ["schemaVersion": 2, "status": "authenticated", "storeKind": "file",
                                 "clientId": "mcode-public", "generation": 3])
        try writeJSON(data.appendingPathComponent("local-runtime.auth.json"),
                      ["version": 1, "updatedAtMs": 1, "auth": [
                          "accessToken": "local-stale-token", "realUserID": "old-user", "userEmail": "old@example.com",
                      ]])
        return (authURL, stateURL, try Data(contentsOf: authURL), try Data(contentsOf: stateURL))
    }

    @Test func oauthQuotaFetchUsesOfficialHostsValidSignaturesAndWritesNothing() async throws {
        let fx = try fixture()
        defer { try? FileManager.default.removeItem(at: fx.home.deletingLastPathComponent()) }
        try MinimaxAccountUsage.savePreferredRegion("cn", environment: fx.env)
        let oauth = try installOAuthFixture(data: fx.data)
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let second = nowMs / 1000
        let recorder = RequestRecorder()

        let account = try await MinimaxAccountUsage.fetch(
            ProbeContext(instanceID: InstanceID("pin_test_minimax"), environment: fx.env),
            httpFetch: { request in
                recorder.record(request)
                guard let url = request.url else {
                    Issue.record("missing URL")
                    return (500, Data())
                }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer file-access-token")
                let host = url.host ?? ""
                let path = url.path
                let query = url.query ?? ""

                if path.hasPrefix("/matrix/") || path == "/v1/api/user/info" {
                    #expect(host == "code.minimax.cn")
                    #expect(!query.contains("old-user"))
                    #expect(query.contains("device_platform=mcode"))
                    #expect(query.contains("client=mcode"))
                    #expect(!query.contains("device_platform=web"))
                    let bodyString = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let pathQuery = "\(url.path)?\(query)"
                    let expectedYY = self.md5Hex("\(self.encodeURIComponent(pathQuery))_\(bodyString.isEmpty ? "{}" : bodyString)\(self.md5Hex(String(nowMs)))ooui")
                    let expectedSig = self.md5Hex("\(second)I*7Cf%WZ#S&%1RlZJ&C2\(bodyString)")
                    #expect(request.value(forHTTPHeaderField: "yy") == expectedYY)
                    #expect(request.value(forHTTPHeaderField: "x-signature") == expectedSig)
                    #expect(request.value(forHTTPHeaderField: "x-timestamp") == String(second))
                }

                switch path {
                case "/v1/api/user/info":
                    #expect(request.httpMethod == "GET")
                    return (200, Data(#"{"statusInfo":{"code":0},"data":{"userInfo":{"realUserID":"user-1","userEmail":"dev@example.com"}}}"#.utf8))
                case "/matrix/api/v1/user/get_user_extra_info":
                    #expect(request.httpMethod == "POST")
                    return (200, Data(#"{"statusInfo":{"code":0},"data":{"workspaces":[{"workspace_type":0,"workspace_id":12345,"has_token_plan":true,"op_group_id":"grp-9","token_plan_tier":"Pro"}]}}"#.utf8))
                case "/matrix/api/v1/commerce/get_membership_info":
                    #expect(request.httpMethod == "POST")
                    let body = request.httpBody.flatMap { try? JSONValue.parse($0) }
                    #expect(body?["workspace_id"]?.int == 12345)
                    return (200, Data(#"{"statusInfo":{"code":0},"data":{"has_token_plan":true,"op_group_id":"grp-9","token_plan_tier":"Pro"}}"#.utf8))
                case "/v1/api/openplatform/coding_plan/remains":
                    #expect(host == "www.minimaxi.com")
                    #expect(query.contains("device_platform=mcode"))
                    #expect(request.value(forHTTPHeaderField: "X-Group-Id") == "grp-9")
                    return (200, Data(#"{"base_resp":{"status_code":0},"model_remains":[{"model_name":"general","current_interval_remaining_percent":80,"end_time":1780003600000,"current_weekly_status":1,"current_weekly_remaining_percent":60,"weekly_end_time":1780604800000}]}"#.utf8))
                default:
                    Issue.record("unexpected request path \(path)")
                    return (404, Data())
                }
            },
            now: { now })

        let info = try #require(account)
        #expect(info.kind == "minimax")
        #expect(info.usage.map(\.usedPercent) == [20, 40])
        #expect(info.accountName == "dev@example.com")
        let calls = recorder.snapshot()
        #expect(calls.count == 4)
        #expect(calls.allSatisfy { !$0.url.contains("/oauth2/token") })
        #expect(try Data(contentsOf: oauth.authJSON) == oauth.beforeAuth)
        #expect(try Data(contentsOf: oauth.authState) == oauth.beforeState)
    }

    @Test func oauth401ReportsNotLoggedInWithoutRotatingTokens() async throws {
        let fx = try fixture()
        defer { try? FileManager.default.removeItem(at: fx.home.deletingLastPathComponent()) }
        try MinimaxAccountUsage.savePreferredRegion("cn", environment: fx.env)
        let oauth = try installOAuthFixture(data: fx.data)
        let recorder = RequestRecorder()

        do {
            _ = try await MinimaxAccountUsage.fetch(
                ProbeContext(instanceID: InstanceID("pin_test_minimax"), environment: fx.env),
                httpFetch: { request in
                    recorder.record(request)
                    return (401, Data(#"{"error":"invalid_token"}"#.utf8))
                })
            Issue.record("Expected providerNotLoggedIn on 401")
        } catch let failure as ProviderFailure {
            #expect(failure.error.code == VPErrorCode.providerNotLoggedIn)
        } catch {
            Issue.record("Unexpected error \(error)")
        }

        let calls = recorder.snapshot()
        #expect(calls.count == 1)
        #expect(calls.allSatisfy { !$0.url.contains("/oauth2/token") })
        #expect(try Data(contentsOf: oauth.authJSON) == oauth.beforeAuth)
        #expect(try Data(contentsOf: oauth.authState) == oauth.beforeState)
    }

    @Test func apiKeyQuotaUsesMatchingRegionPlan() async throws {
        let fx = try fixture()
        defer { try? FileManager.default.removeItem(at: fx.home.deletingLastPathComponent()) }
        try MinimaxAccountUsage.savePreferredRegion("en", environment: fx.env)
        var env = fx.env
        env["MCODE_PROVIDER_API_KEY"] = "mm-api-key"

        let info = try #require(try await MinimaxAccountUsage.fetch(
            ProbeContext(instanceID: InstanceID("pin_test_minimax"), environment: env),
            httpFetch: { request in
                #expect(request.url?.absoluteString == "https://api.minimax.io/v1/api/openplatform/coding_plan/remains")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer mm-api-key")
                return (200, Data(#"{"base_resp":{"status_code":0},"model_remains":[{"model_name":"general","current_interval_remaining_percent":75}]}"#.utf8))
            }))
        #expect(info.kind == "minimax")
        #expect(info.usage.first?.usedPercent == 25)
    }
}
