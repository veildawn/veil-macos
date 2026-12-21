import Foundation
import VeilClientRuntime
import VeilEngine
import VeilTransport
import Testing
import VeilProtocol
import VeilProviders
import VeilTestSupport
@testable import VeilHostServices

struct MobilePairingStateTests {
    @Test func testSummaryDoesNotLeakArgumentsOrFailedCounts() {
        var input = VPItem.with {
            $0.kind = .command
            $0.status = .completed
            $0.command.command = "python3 -B -m unittest discover -s tests"
            $0.command.outputSummary = "sensitive\nRan 5 tests in 0.09s\n\nOK\n"
            $0.command.exitCode = 0
        }
        let projected = MobileRemoteGateway.mobileItem(input)
        #expect(projected.command.testRun && projected.command.passedTests == 5)
        #expect(projected.command.command == "python3" && projected.command.outputSummary.isEmpty)
        input.command.command = "cd /example/project && python3 -m unittest"
        let wrapped = MobileRemoteGateway.mobileItem(input).command
        #expect(wrapped.command == "python3" && wrapped.testRun && wrapped.passedTests == 5)
        input.command.exitCode = 1
        #expect(!MobileRemoteGateway.mobileItem(input).command.hasPassedTests)
        input.command.command = "echo python3 -m unittest"
        #expect(!MobileRemoteGateway.mobileItem(input).command.testRun)
    }

    @Test func readToolTitleOnlyRevealsFileName() {
        var item = VPItem.with {
            $0.kind = .toolCall
            $0.toolCall.tool = "read"
            $0.toolCall.argumentsSummary = #"{"filePath":"/example/src/prices.py","other":"private"}"#
            $0.toolCall.resultSummary = "private"
        }
        let projected = MobileRemoteGateway.mobileItem(item).toolCall
        #expect(projected.tool == "Read prices.py")
        #expect(projected.argumentsSummary.isEmpty && projected.resultSummary.isEmpty)
        item.toolCall.server = "example"
        #expect(MobileRemoteGateway.mobileItem(item).toolCall.tool == "read")
        item.toolCall.server = ""
        item.toolCall.argumentsSummary = #"{"file_path":"a\nb"}"#
        #expect(MobileRemoteGateway.mobileItem(item).toolCall.tool == "read")
    }

    @Test func projectLabelsDistinguishFilesWithoutExposingParentPaths() {
        let item = VPItem.with {
            $0.kind = .fileChange
            $0.fileChanges = ["/example/a/orders.py", "./b/orders.py", "../other/out.py",
                              "/example2/private/out.py", "~/private/home.py"].map { path in
                .with { $0.path = path }
            }
        }
        #expect(MobileRemoteGateway.mobileItem(item).fileChanges.first?.path == "orders.py")
        let projected = MobileRemoteGateway.mobileItem(item, workspace: "/example")
        #expect(projected.fileChanges.map(\.path) == ["a/orders.py", "b/orders.py", "out.py", "out.py", "home.py"])
        let read = VPItem.with {
            $0.kind = .toolCall
            $0.toolCall.tool = "Read `/example/a/orders.py`"
            $0.toolCall.argumentsSummary = #"{"target_file":"/example/a/orders.py"}"#
        }
        #expect(MobileRemoteGateway.mobileItem(read).toolCall.tool == "Read orders.py")
        #expect(MobileRemoteGateway.mobileItem(read, workspace: "/example").toolCall.tool == "Read a/orders.py")
    }

    @Test func previewPathsDoNotCrossWorkspaceBoundary() {
        #expect(MobileRemoteGateway.relativeFile("/example/src/main.swift", root: "/example") == "src/main.swift")
        #expect(MobileRemoteGateway.relativeFile("/examples/main.swift", root: "/example") == nil)
        #expect(MobileRemoteGateway.relativeFile("src/../other", root: "/example") == nil)
    }

    private static let host = String(repeating: "a", count: 64)
    private static let phone = String(repeating: "b", count: 64)
    private static let other = String(repeating: "c", count: 64)
    private static let grant = MobilePairingWire.Grant(threadID: TypeID.make("thr"), canSend: false)
        .allowingDetails(true).allowingMedia(true)

    @Test func editingPermissionsPreservesIdentityScopeAndOtherDevices() async throws {
        let first = MobilePairingState.Device(endpointID: Self.phone, name: "Example phone",
            grant: .init(threadID: MobilePairingWire.Grant.allThreads, canSend: false), directOnly: true)
        let second = MobilePairingState.Device(endpointID: Self.other, name: "Example tablet",
            grant: Self.grant, directOnly: false)
        let data = try JSONEncoder().encode([first, second])
        let vault = InMemorySecretVault(["device-grants": String(decoding: data, as: UTF8.self)])
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var config = fixture.configuration()
        config.mobileLinkVault = vault
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        defer { local.close() }
        func change(_ id: String, _ access: VPMobileAccess) async throws {
            let _: VPEmpty = try await local.call(.mobileRemoteSetAccess, VPMobileRemoteSetAccessRequest.with {
                $0.endpointID = id
                $0.access = access
            })
        }
        for level: VPMobileAccess in [.send, .sendAndCreate, .manage, .readOnly] {
            try await change(first.endpointID, level)
            let status = try await local.call(.mobileRemoteStatus)
            let row = try #require(status.devices.first { $0.endpointID == first.endpointID })
            #expect(row.canSend == (level != .readOnly))
            #expect(row.canCreate == row.canSend && row.canManage == row.canSend)
            #expect(row.canViewDetails && row.canViewMedia)
            #expect(!status.running && !status.hasPending)
            let saved = try #require(try vault.get("device-grants"))
            let decoded = try JSONDecoder().decode([MobilePairingState.Device].self, from: Data(saved.utf8))
            let restored = try MobilePairingState(devices: decoded)
            #expect(restored.devices[second.endpointID] == second)
            let device = try #require(restored.devices[first.endpointID])
            #expect(device.name == first.name && device.directOnly == true)
            #expect(device.grant.coversAllThreads && device.grant.access == (row.canSend ? .manage : .readOnly))
        }
        try await change(second.endpointID, .send)
        let saved = try vault.get("device-grants")
        await #expect(throws: (any Error).self) { try await change(second.endpointID, .sendAndCreate) }
        await #expect(throws: (any Error).self) { try await change(first.endpointID, .unspecified) }
        await #expect(throws: (any Error).self) { try await change(Self.host, .send) }
        #expect(try vault.get("device-grants") == saved)
        let status = try await local.call(.mobileRemoteStatus)
        let legacy = try #require(status.devices.first { $0.endpointID == Self.other })
        #expect(legacy.threadID == Self.grant.threadID && legacy.canSend && !legacy.canCreate)
    }

    @Test func restoredPhonesKeepTheirScopeAndWriteChoice() throws {
        for send in [false, true] {
            let data = Data(#"{"threadID":"*","canSend":\#(send)}"#.utf8)
            let old = try JSONDecoder().decode(MobilePairingWire.Grant.self, from: data)
            let device = MobilePairingState.Device(endpointID: Self.phone, name: "Phone", grant: old, directOnly: true)
            let state = try MobilePairingState(devices: [device])
            let grant = try #require(state.devices[Self.phone]?.grant)
            #expect(grant.canViewDetails && grant.canViewMedia && grant.coversAllThreads)
            #expect(grant.canSend == send && grant.canManage == send && grant.canCreate == send)
        }
    }

    @Test func imagePreviewsRejectChangesLinksAndNonImages() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("image.png")
        let data = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try data.write(to: file)
        func preview(_ path: String, date: Date = Date()) -> Data? {
            MobileRemoteGateway.viewedImage(path, workspace: directory.path, viewedAt: date)
        }
        let image = try #require(preview(#"{"path":"image.png"}"#))
        #expect(image.starts(with: [255, 216, 255]))
        #expect(preview(file.path, date: .distantPast) == nil)
        #expect(preview("../" + directory.lastPathComponent + "/image.png") == nil)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link.png"), withDestinationURL: file)
        #expect(preview("link.png") == nil)
        try Data("text".utf8).write(to: file)
        #expect(preview("image.png") == nil)
    }

    @Test func timelineProjectsAllItemKindsAndFiltersPrivateFieldsAndAppends() throws {
        let kinds: [VPItemKind] = [.userMessage, .assistantMessage, .reasoning, .command, .fileChange,
                                  .toolCall, .plan, .webSearch, .notice, .error, .agentSwitch]
        let items = kinds.enumerated().map { index, kind in
            VPItem.with {
                $0.id = "item-\(index)"
                $0.threadID = Self.grant.threadID
                $0.turnID = "turn"
                $0.kind = kind
                $0.status = .inProgress
                $0.text = "Example"
                $0.command = .with { $0.command = "echo private"; $0.cwd = "/private"; $0.outputSummary = "private" }
                $0.toolCall = .with { $0.tool = "lookup"; $0.argumentsSummary = "private"; $0.resultSummary = "private" }
                $0.fileChanges = [.with { $0.path = "/private/main.swift"; $0.additions = 3 }]
                $0.attachments = [.with { $0.fileName = "image.png"; $0.path = "private"; $0.blobID = "private" }]
                $0.plan = .with { $0.steps = [.with { $0.text = "Check" }] }
                $0.notice = .with { $0.code = "agent.switched"; $0.args = ["from": "example", "path": "private"] }
                $0.error = .with { $0.code = "example"; $0.args = ["path": "private"] }
            }
        }
        var visible = Set<String>()
        let update = MobileRemoteGateway.mobileUpdate(.with { $0.snapshot = .with {
            $0.items = items
            $0.thread = .with { $0.title = "Example"; $0.initialPrompt = "private"; $0.status = .running }
        } }, visibleItems: &visible)
        let rows = update.snapshot.items
        #expect(rows.map(\.kind) == kinds)
        #expect(rows[3].command.command == "echo")
        #expect(rows[4].fileChanges.first?.path == "main.swift")
        #expect(rows[5].toolCall.tool == "lookup")
        #expect(rows[6].plan.steps.first?.text == "Check")
        #expect(update.snapshot.thread.status == .running)
        let json = try update.jsonString()
        #expect(!json.contains("private"))
        let delta = MobileRemoteGateway.mobileUpdate(.with { $0.delta = .with {
            $0.items = items
            $0.appends = (items.map(\.id) + ["missing"]).map { id in
                .with { $0.itemID = id; $0.text = "next"; $0.replace = true }
            }
        } }, visibleItems: &visible)
        #expect(delta.delta.items == rows)
        #expect(delta.delta.appends.map(\.itemID) == ["item-0", "item-1", "item-2", "item-7"])
        #expect(delta.delta.appends.allSatisfy { $0.replace })
    }

    @Test func phoneDecisionsCheckAccessScopeAndOfferedOptions() {
        let thread = ThreadID.make()
        let writable = MobilePairingWire.Grant(threadID: thread.rawValue, canSend: true)
        let readOnly = MobilePairingWire.Grant(threadID: thread.rawValue, canSend: false)
        var record = RequestRecord(id: .make(), threadID: thread, presentThreadID: thread,
                                   nativeID: "tool", kind: .commandApproval, risk: .high, status: .open,
                                   options: [.init(id: "once", kind: .accept)], createdAt: Date())
        let accept = VPDecision.with { $0.kind = .accept; $0.optionID = "once" }
        #expect(MobileRemoteGateway.canRespond(to: record, grant: writable, decision: accept))
        #expect(!MobileRemoteGateway.canRespond(to: record, grant: readOnly, decision: accept))
        var forged = accept
        forged.kind = .acceptForSession
        #expect(!MobileRemoteGateway.canRespond(to: record, grant: writable, decision: forged))
        record.threadID = .make()
        #expect(!MobileRemoteGateway.canRespond(to: record, grant: writable, decision: accept))
        record.threadID = thread
        record.status = .resolved
        #expect(!MobileRemoteGateway.canRespond(to: record, grant: writable, decision: accept))
    }

    @Test func mobileApprovalPreservesDifferentTargetsAndPatterns() throws {
        let thread = ThreadID.make().rawValue
        let grant = MobilePairingWire.Grant(threadID: "*", canSend: true)
        let request = VPRuntimeRequest.with {
            $0.threadID = thread
            $0.presentThreadID = thread
            $0.status = .open
            $0.kind = .fileChangeApproval
            $0.paths = ["/example/prices.py", "prices.py", "sub/prices.py", "*.py"]
        }
        let row = try #require(MobileRemoteGateway.mobileRequest(request, presenter: thread, grant: grant, workspace: "/example"))
        #expect(row.paths == ["/example/prices.py", "sub/prices.py", "*.py"])
        let other = try #require(MobileRemoteGateway.mobileRequest(request, presenter: thread, grant: grant, workspace: "/other"))
        #expect(other.paths == request.paths)
    }

    @Test func blockedThreadProvidesJustTheErrorCode() {
        var visible = Set<String>()
        let snapshot = VPThreadUpdate.with {
            $0.snapshot.thread.status = .cannotRun
            $0.snapshot.thread.statusError.code = "provider.not_logged_in"
            $0.snapshot.thread.statusError.args = ["private": "omitted"]
        }
        let row = MobileRemoteGateway.mobileUpdate(snapshot, visibleItems: &visible).snapshot.thread
        #expect(row.statusError.code == "provider.not_logged_in")
        #expect(row.statusError.args.isEmpty)
    }

    @Test func phoneQuestionsNeverEchoSecretsOrResolvedContent() throws {
        let thread = ThreadID.make()
        let grant = MobilePairingWire.Grant(threadID: thread.rawValue, canSend: true)
        let record = RequestRecord(id: .make(), threadID: thread, presentThreadID: thread,
                                   nativeID: "question", kind: .question, risk: .low, status: .open,
                                   questions: [.init(id: "q", text: "Choose", options: [.init(label: "A")],
                                                     allowOther: false, secret: true, prefill: "private")], createdAt: Date())
        var input = VPMap.request(record)
        let open = try #require(MobileRemoteGateway.mobileRequest(input, presenter: thread.rawValue, grant: grant))
        #expect(open.questions.first?.prefill == "")
        #expect(MobileRemoteGateway.mobileRequest(input, presenter: "other", grant: grant) == nil)
        var answer = VPDecision.with {
            $0.kind = .answer
            $0.answers = [.with { $0.questionID = "q"; $0.values = ["A"] }]
        }
        #expect(MobileRemoteGateway.canRespond(to: record, grant: grant, decision: answer))
        answer.answers[0].values = ["B"]
        #expect(!MobileRemoteGateway.canRespond(to: record, grant: grant, decision: answer))
        input.status = .resolved
        input.resolution.decision = answer
        let removal = try #require(MobileRemoteGateway.mobileRequest(input, presenter: thread.rawValue, grant: grant))
        #expect(removal.status == .resolved && !removal.hasResolution && removal.questions.isEmpty)
    }

    @Test func usageKeepsQuotaWithoutAccountIdentity() throws {
        let old = try JSONDecoder().decode(MobilePairingWire.Grant.self, from: Data(#"{"threadID":"*","canSend":true}"#.utf8))
        #expect(!old.canCreate)
        #expect(!MobilePairingWire.Grant(threadID: Self.grant.threadID, canSend: true, allowCreation: true).canCreate)
        #expect(!MobilePairingWire.Grant(threadID: "*", canSend: false, allowCreation: true).canCreate)
        let usage = MobileRemoteGateway.mobileUsage(.with { $0.account = .with {
            $0.plan = "pro"
            $0.accountName = "private@example.com"
            $0.workspaceName = "private"
            $0.usage = [.with { $0.usedPercent = 10; $0.preciseUsedPercent = 10.5; $0.resetsAtMs = 1234; $0.subtitle = "private" }]
            $0.credits = .with { $0.amount = "15" }
        } })
        #expect(usage.account.plan == "pro")
        #expect(usage.account.usage.first?.preciseUsedPercent == 10.5)
        #expect(usage.account.usage.first?.resetsAtMs == 1234)
        #expect(usage.account.credits.amount == "15")
        let json = try usage.jsonString()
        #expect(!json.contains("private"))
    }

    @Test func mobileCatalogOnlySharesTheAccountPlan() throws {
        var instance = InstanceRecord(id: .make(), driver: "codex", authMode: .vendorCLI, state: .ready,
                                      capabilities: .init(), models: [])
        #expect(!MobileRemoteGateway.mobileProvider(instance).hasAccount)
        #expect(!MobileRemoteGateway.mobileProvider(instance).capabilities.steer)
        instance.capabilities.steer = true
        instance.account = .init(kind: "chatgpt", plan: "plus", accountName: "private@example.com", workspaceName: "private")
        let provider = MobileRemoteGateway.mobileProvider(instance)
        #expect(provider.capabilities.steer)
        #expect(provider.capabilities.steeringMedia == .sampledVideo)
        #expect(provider.capabilities.steeringMedia == VPMap.instance(instance).capabilities.steeringMedia)
        #expect(provider.account == VPAccountInfo.with { $0.plan = "plus" })
        #expect(!(try provider.jsonString()).contains("private"))
    }

    @Test func allThreadsIncludesNewConversationsWithoutExpandingExistingGrants() throws {
        let grant = MobilePairingWire.Grant(threadID: MobilePairingWire.Grant.allThreads, canSend: false)
        let restored = try JSONDecoder().decode(MobilePairingWire.Grant.self, from: JSONEncoder().encode(grant))
        let next = TypeID.make("thr")
        #expect(restored.permits(Self.grant.threadID))
        #expect(restored.permits(next))
        #expect(!restored.canSend)
        #expect(!restored.permits("*"))
        #expect(!restored.permits(TypeID.make("cmd")))
        #expect(Self.grant.permits(Self.grant.threadID))
        #expect(!Self.grant.permits(next))
        #expect(!MobilePairingWire.Grant(threadID: "", canSend: true).isValid)
    }

    @Test func pairedPhoneStartsWithAllFeaturesAndCanSwitchToReadOnly() throws {
        var state = try MobilePairingState()
        let invite = try state.begin(hostID: Self.host, hostName: "Fixture Mac", addresses: ["127.0.0.1:9000"],
                                     grant: .init(threadID: MobilePairingWire.Grant.allThreads, canSend: true))
        let request = MobilePairingWire.Request(inviteSecret: invite.secret, deviceName: "Fixture Phone")
        let pending = try state.claim(request, peerID: Self.phone)
        let approved = try state.takeDecision(id: pending.id)
        state.record(approved)
        let full = approved.grant
        #expect(full.canSend && full.canCreate && full.canManage && full.canViewDetails && full.canViewMedia)
        try state.setAccess(.readOnly, for: Self.phone)
        let reader = try #require(state.devices[Self.phone]?.grant)
        #expect(!reader.canSend && !reader.canCreate && !reader.canManage)
        #expect(reader.canViewDetails && reader.canViewMedia && reader.threadID == full.threadID)
        try state.setAccess(.send, for: Self.phone)
        #expect(state.devices[Self.phone] == approved)
    }

    @Test func inviteRequiresAuthenticatedIDAndLocalApprovalAndCannotBeReused() throws {
        var state = try MobilePairingState()
        let now = ContinuousClock.now
        let invite = try state.begin(hostID: Self.host, hostName: "Fixture Mac", addresses: ["127.0.0.1:9000"],
                                     grant: Self.grant, now: now)
        let code = try MobilePairingWire.encodeInvite(invite)
        #expect(try MobilePairingWire.decodeInvite(code) == invite)
        let request = MobilePairingWire.Request(inviteSecret: invite.secret, deviceName: "Fixture Phone")

        #expect(throws: MobilePairingWire.Failure.unauthorized) {
            try state.claim(request, peerID: "untrusted-label", now: now)
        }
        let pending = try state.claim(request, peerID: Self.phone, now: now)
        #expect(state.devices[Self.phone] == nil)
        #expect(pending.device.endpointID == Self.phone)
        #expect(pending.device.grant == Self.grant)
        #expect(throws: MobilePairingWire.Failure.expired) {
            try state.claim(request, peerID: Self.other, now: now)
        }
        #expect(throws: MobilePairingWire.Failure.expired) {
            try state.takeDecision(id: UUID(), now: now)
        }
        let approved = try state.takeDecision(id: pending.id, now: now)
        #expect(state.devices[Self.phone] == nil)
        state.record(approved)
        #expect(state.devices[Self.phone] == approved)
        #expect(state.devices[Self.other] == nil)
        #expect(state.revoke(Self.phone) == approved)
        #expect(state.devices.isEmpty)
    }

    @Test func aSingleInvitationOffersBothRoutesWithoutRegisteringDirectOnlyPhones() throws {
        let route = try MobilePairingWire.Relay(url: "https://relay.example.com/", credential: .ticket, token: "fixture")
        for directOnly: Bool? in [true, false, nil] {
            var state = try MobilePairingState()
            let invite = try state.begin(hostID: Self.host, hostName: "Example", addresses: ["192.0.2.1:3333"],
                                         relay: route, hostModel: "Mac mini", grant: Self.grant)
            #expect(try MobilePairingWire.decodeInvite(MobilePairingWire.encodeInvite(invite)).hostModel == "Mac mini")
            let request = MobilePairingWire.Request(inviteSecret: invite.secret, deviceName: "Phone", directOnly: directOnly)
            let pending = try state.claim(request, peerID: Self.phone)
            #expect(pending.device.directOnly == (directOnly == true))
            #expect(pending.device.grant == Self.grant)
        }
    }

    @Test func expiryAndWrongAttemptBudgetDoNotAuthorize() throws {
        var state = try MobilePairingState()
        let now = ContinuousClock.now
        let invite = try state.begin(hostID: Self.host, hostName: "Fixture Mac", addresses: ["127.0.0.1:9000"],
                                     grant: Self.grant, now: now, lifetime: .seconds(1))
        let correct = MobilePairingWire.Request(inviteSecret: invite.secret, deviceName: "Fixture Phone")
        #expect(throws: MobilePairingWire.Failure.expired) {
            try state.claim(correct, peerID: Self.phone, now: now + .seconds(1))
        }
        #expect(state.pending == nil && state.devices.isEmpty)

        let fresh = try state.begin(hostID: Self.host, hostName: "Fixture Mac", addresses: ["127.0.0.1:9000"],
                                     grant: Self.grant, now: now)
        var incorrect = fresh.secret
        incorrect[incorrect.startIndex] ^= 1
        let wrong = MobilePairingWire.Request(inviteSecret: incorrect, deviceName: "Fixture Phone")
        for _ in 0..<5 {
            #expect(throws: MobilePairingWire.Failure.denied) {
                try state.claim(wrong, peerID: Self.phone, now: now)
            }
        }
        #expect(throws: MobilePairingWire.Failure.expired) {
            try state.claim(.init(inviteSecret: fresh.secret, deviceName: "Fixture Phone"),
                            peerID: Self.phone, now: now)
        }
        #expect(state.pending == nil && state.devices.isEmpty)
    }

    @Test func localApprovalAfterDeadlineCannotGrantAndDenialClearsInvite() throws {
        var state = try MobilePairingState()
        let now = ContinuousClock.now
        for deny in [true, false] {
            let invite = try state.begin(hostID: Self.host, hostName: "Fixture Mac", addresses: ["127.0.0.1:9000"],
                                         grant: Self.grant, now: now, lifetime: .seconds(2))
            let request = MobilePairingWire.Request(inviteSecret: invite.secret, deviceName: "Fixture Phone")
            let pending = try state.claim(request, peerID: Self.phone, now: now)
            if deny {
                _ = try state.takeDecision(id: pending.id, now: now)
            } else {
                #expect(throws: MobilePairingWire.Failure.expired) {
                    try state.takeDecision(id: pending.id, now: now + .seconds(2))
                }
            }
            #expect(throws: MobilePairingWire.Failure.expired) { try state.claim(request, peerID: Self.phone, now: now) }
            #expect(state.devices.isEmpty)
        }
    }

    @Test func rejectsUnboundedPacketAndInvalidRelay() throws {
        #expect(throws: MobilePairingWire.Failure.malformed) {
            try MobilePairingWire.payloadLength(Data([0xff, 0xff, 0xff, 0xff]))
        }
        #expect(throws: MobilePairingWire.Failure.malformed) {
            try MobilePairingWire.Relay(url: "http://relay.example/", credential: .ticket, token: "test")
        }
        #expect(!MobilePairingWire.label("Spoof\u{202E}name"))
    }
}

extension MobilePairingStateTests {
    private func connectPhone(to host: VeilHost, scope: String, send: Bool = false) async throws -> VPClient {
        let (a, b) = InMemoryTransport.pair()
        let gateway = MobileRemoteGateway(transport: a, host: host.context, deviceID: Self.phone,
                                          grant: .init(threadID: scope, canSend: send), permitted: { true })
        Task { await gateway.run() }
        let client = VPClient(transport: b)
        _ = try await client.handshake(kind: .macApp, appVersion: "test")
        return client
    }

    @Test func sendAccessAllowsManagementAndAcceptsOnlyUploadedBytes() async throws {
        let all = MobilePairingWire.Grant.allThreads
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        let phone = try await connectPhone(to: host, scope: all, send: true)
        let limited = try await connectPhone(to: host, scope: all)
        defer { local.close(); phone.close(); limited.close() }
        let catalog: VPProviderListResponse = try await phone.call(.providerList)
        #expect(catalog.defaultDelivery == .steer)
        let agent = try #require(catalog.providers.first { $0.driver == "replay" })
        #expect(agent.capabilities.modeSupport.map(\.mode) == agent.capabilities.permissionModes)
        let result: VPThreadCreateResponse = try await local.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = agent.id
            $0.runtimeMode = .supervised
        })
        let id = result.threadID
        #expect(throws: (any Error).self) {
            try MobilePairingWire.Grant(threadID: id, canSend: true).changingAccess(to: .manage)
        }
        let rename = VPThreadRenameRequest.with { $0.threadID = id; $0.title = "Mobile test" }
        let pin = VPThreadSetLifecycleRequest.with { $0.threadID = id; $0.pinned = true }
        let mode = VPThreadSetSelectionRequest.with { $0.threadID = id; $0.runtimeMode = .auto }
        let upload = VPTurnSendRequest.with {
            $0.threadID = id
            $0.mobileUploads = [.with {
                $0.fileName = "notes.txt"
                $0.mediaType = "text/plain"
                $0.data = Data("Example".utf8)
            }]
        }
        await #expect(throws: (any Error).self) { try await limited.call(.threadRename, rename) }
        await #expect(throws: (any Error).self) { try await limited.call(.threadSetLifecycle, pin) }
        await #expect(throws: (any Error).self) { try await limited.call(.threadSetSelection, mode) }
        await #expect(throws: (any Error).self) { try await limited.call(.turnSend, upload) }
        let _: VPEmpty = try await phone.call(.threadRename, rename)
        let _: VPEmpty = try await phone.call(.threadSetLifecycle, pin)
        let _: VPEmpty = try await phone.call(.threadSetSelection, mode)
        let list: VPThreadListResponse = try await phone.call(.threadList, VPThreadListRequest())
        #expect(list.threads.contains { $0.id == id && $0.pinned && $0.title == rename.title })
        for lifecycle in [VPThreadLifecycle.archived, .active] {
            let _: VPEmpty = try await phone.call(.threadSetLifecycle, VPThreadSetLifecycleRequest.with {
                $0.threadID = id; $0.lifecycle = lifecycle
            })
        }
        var steer = VPTurnSendRequest.with {
            $0.threadID = id
            $0.message.text = "follow up"
            $0.delivery = .steer
        }
        await #expect(throws: (any Error).self) { try await limited.call(.turnSend, steer) }
        let _: VPTurnSendResponse = try await phone.call(.turnSend, steer)
        steer.delivery = .automatic
        steer.message.text = "use the host preference"
        let _: VPTurnSendResponse = try await phone.call(.turnSend, steer)
        steer.route.instanceID = "another"
        await #expect(throws: (any Error).self) { try await phone.call(.turnSend, steer) }
        steer.delivery = .steer
        await #expect(throws: (any Error).self) { try await phone.call(.turnSend, steer) }
        var unsafe = upload
        unsafe.message.attachments = [.with { $0.path = "/example"; $0.blobID = "existing" }]
        await #expect(throws: (any Error).self) { try await phone.call(.turnSend, unsafe) }
        var empty = upload
        empty.mobileUploads[0].data = Data()
        await #expect(throws: (any Error).self) { try await phone.call(.turnSend, empty) }
        let _: VPTurnSendResponse = try await phone.call(.turnSend, upload)
        let page: VPThreadPageResponse = try await phone.call(.threadPage, VPThreadPageRequest.with { $0.threadID = id })
        let file = try #require(page.items.flatMap(\.attachments).first)
        #expect(file.fileName == "notes.txt" && file.byteSize == 7 && file.path.isEmpty && file.blobID.isEmpty)
    }

    @Test func phoneSeesFirstMessageTitleEvenWithSummariesOff() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        let phone = try await connectPhone(to: host, scope: MobilePairingWire.Grant.allThreads, send: true)
        defer { local.close(); phone.close() }
        let _: VPHostSettings = try await local.call(.settingsPut, VPSettingsPutRequest.with {
            $0.settings.summaryMode = "off"
            $0.settings.defaultDelivery = .queue
        })
        let changed: VPProviderListResponse = try await phone.call(.providerList)
        #expect(changed.defaultDelivery == .queue)
        let project: VPProjectAddResponse = try await local.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = fixture.directory
        })
        let catalog: VPProviderListResponse = try await phone.call(.providerList)
        let agent = try #require(catalog.providers.first { $0.driver == "replay" })
        let created: VPThreadCreateResponse = try await phone.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.selection.instanceID = agent.id
            $0.selection.model = agent.models.first?.id ?? ""
            $0.runtimeMode = .supervised
            $0.workMode = .direct
            $0.workspaceMode = .main
        })
        let _: VPTurnSendResponse = try await phone.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message.text = "请帮我检查登录流程。"
        })
        let list: VPThreadListResponse = try await phone.call(.threadList, VPThreadListRequest())
        #expect(list.threads.first { $0.id == created.threadID }?.title == "检查登录流程")
    }

    @Test func phoneCanSwitchAgentsForOneTurnOrTheConversation() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let script = ReplayScript(turns: [[.message(id: "reply", text: "Done")]], models: [
            .init(id: "replay", isDefault: true, efforts: ["low", "high"], defaultEffort: "low")
        ])
        let host = try await fixture.start(others: [ReplayDriver(script: script, pace: .milliseconds(1), kind: "replay2")])
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        defer { local.close() }
        let providers: VPProviderListResponse = try await local.call(.providerList)
        let first = try #require(providers.providers.first { $0.driver == "replay" }).id
        let other = try #require(providers.providers.first { $0.driver == "replay2" }).id
        let created: VPThreadCreateResponse = try await local.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = first
            $0.runtimeMode = .fullAccess
        })
        let phone = try await connectPhone(to: host, scope: MobilePairingWire.Grant.allThreads, send: true)
        let reader = try await connectPhone(to: host, scope: MobilePairingWire.Grant.allThreads, send: false)
        let scoped = try await connectPhone(to: host, scope: created.threadID, send: true)
        defer { phone.close(); reader.close(); scoped.close() }
        let catalog: VPProviderListResponse = try await phone.call(.providerList)
        #expect(catalog.providers.contains { $0.id == other && $0.capabilities.permissionModes.contains(.fullAccess) })
        let option = try #require(catalog.providers.first { $0.id == other }?.models.first)
        #expect(option.efforts == ["low", "high"] && option.defaultEffort == "low")
        let change = VPThreadSetSelectionRequest.with {
            $0.threadID = created.threadID
            $0.selection = .with { $0.instanceID = other; $0.model = "replay"; $0.options["effort"] = "high" }
        }
        let once = VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.route = change.selection
            $0.message.text = "Use the other agent once"
        }
        for limited in [reader, scoped] {
            let list: VPProviderListResponse = try await limited.call(.providerList)
            #expect(!list.providers.contains { $0.id == other })
            await #expect(throws: (any Error).self) { try await limited.call(.threadSetSelection, change) }
            await #expect(throws: (any Error).self) { try await limited.call(.turnSend, once) }
        }
        for alter in [{ $0.runtimeMode = .supervised }, { $0.workMode = .orchestrated },
                      { $0.selection.options["effort"] = "invented" }, { $0.selection.options["other"] = "value" },
                      { $0.selection.model = "unknown" },
                      { $0.selection.model = "" }] as [(inout VPThreadSetSelectionRequest) -> Void] {
            var request = change
            alter(&request)
            await #expect(throws: (any Error).self) { try await phone.call(.threadSetSelection, request) }
        }
        let stream = phone.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        var model = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { $0.thread != nil })
        #expect(model.thread?.runtimeMode == .fullAccess)
        var invalidRoute = once
        invalidRoute.route.model = "unknown"
        await #expect(throws: (any Error).self) { try await phone.call(.turnSend, invalidRoute) }
        let sent: VPTurnSendResponse = try await phone.call(.turnSend, once)
        let desktop = local.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let result = try await follow(desktop.items, into: ThreadModel(), apply: apply, until: {
            $0.turns[sent.turnID]?.status == .completed
        })
        #expect(result.turns[sent.turnID]?.driver == "replay2")
        #expect(result.thread?.selection.instanceID == first)
        model = try await follow(stream.items, into: model, apply: apply, until: {
            $0.timeline.contains { $0.turnID == sent.turnID && $0.kind == .assistantMessage }
        })
        #expect(model.thread?.driver == "replay")
        let _: VPEmpty = try await phone.call(.threadSetSelection, change)
        model = try await follow(stream.items, into: model, apply: apply, until: { $0.thread?.selection == change.selection })
        #expect(model.thread?.driver == "replay2")
        let updated = try await follow(desktop.items, into: result, apply: apply, until: { $0.thread?.selection == change.selection })
        #expect(updated.thread?.runtimeMode == .fullAccess)
    }

    @Test func phoneCanPageAcrossThreadsWhileLegacyDeviceRemainsScoped() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var config = fixture.configuration()
        config.mobileLinkVault = InMemorySecretVault()
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()
        let local = try await fixture.client()
        defer { local.close() }
        let providers: VPProviderListResponse = try await local.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" }).id
        let project: VPProjectAddResponse = try await local.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = fixture.directory
            $0.name = "Example"
        })
        func create(_ name: String, projectID: String = "") async throws -> String {
            let result: VPThreadCreateResponse = try await local.call(.threadCreate, VPThreadCreateRequest.with {
                $0.selection = .with { $0.instanceID = replay }
                $0.title = name
                $0.projectID = projectID
                if !projectID.isEmpty { $0.workspaceMode = .main }
            })
            return result.threadID
        }
        let first = try await create("First")
        let phone = try await connectPhone(to: host, scope: MobilePairingWire.Grant.allThreads)
        defer { phone.close() }
        let _: VPEmpty = try await local.call(.mobileRemoteConfigure, VPMobileRemoteConfigureRequest.with {
            $0.relayURL = "https://relay.example.com"
        })
        await #expect(throws: (any Error).self) {
            let _: VPEmpty = try await phone.call(.mobileRemoteConfigure, VPMobileRemoteConfigureRequest())
        }
        await #expect(throws: (any Error).self) {
            let _: VPEmpty = try await phone.call(.mobileRemoteSetAccess, VPMobileRemoteSetAccessRequest.with {
                $0.endpointID = Self.phone
                $0.access = .sendAndCreate
            })
        }
        let settings: VPMobileRemoteStatusResponse = try await local.call(.mobileRemoteStatus, VPEmpty())
        #expect(settings.relayURL == "https://relay.example.com/")
        let empty: VPProjectListResponse = try await phone.call(.projectList)
        #expect(empty.projects.isEmpty)
        let second = try await create("Second", projectID: project.projectID)
        let names: VPProjectListResponse = try await phone.call(.projectList)
        #expect(names.projects == [VPProject.with { $0.id = project.projectID; $0.name = "Example" }])
        let page: VPThreadListResponse = try await phone.call(.threadList, VPThreadListRequest.with { $0.limit = 1 })
        #expect(!page.nextPageToken.isEmpty)
        let next: VPThreadListResponse = try await phone.call(.threadList, VPThreadListRequest.with {
            $0.pageToken = page.nextPageToken
        })
        #expect(Set((page.threads + next.threads).map(\.id)) == [first, second])
        let rows = page.threads + next.threads
        #expect(rows.first { $0.id == second }?.projectID == project.projectID)
        #expect(rows.first { $0.id == first }?.projectID == "")
        #expect(rows.allSatisfy { $0.workspacePath.isEmpty && $0.updatedAtMs > 0 && $0.initialPrompt.isEmpty && !$0.hasSelection })
        #expect(rows.allSatisfy { $0.lifecycle == .active && $0.driver == "replay" && $0.status != .unspecified })
        for id in [first, second] {
            let _: VPThreadPageResponse = try await phone.call(.threadPage, VPThreadPageRequest.with { $0.threadID = id })
        }
        await #expect(throws: (any Error).self) {
            let _: VPTurnSendResponse = try await phone.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = second
                $0.message.text = "Read-only device"
            })
        }
        let legacy = try await connectPhone(to: host, scope: first)
        defer { legacy.close() }
        await #expect(throws: (any Error).self) {
            let _: VPProjectListResponse = try await legacy.call(.projectList)
        }
        await #expect(throws: (any Error).self) {
            let _: VPThreadCreateResponse = try await phone.call(.threadCreate, VPThreadCreateRequest.with {
                $0.projectID = project.projectID
                $0.selection.instanceID = replay
                $0.runtimeMode = .supervised
                $0.workMode = .direct
                $0.workspaceMode = .main
            })
        }
        await #expect(throws: (any Error).self) {
            let _: VPProviderUsageResponse = try await legacy.call(.providerUsage, VPProviderUsageRequest.with {
                $0.instanceID = TypeID.make("ins")
            })
        }
        let list: VPThreadListResponse = try await legacy.call(.threadList, VPThreadListRequest())
        #expect(list.threads.map(\.id) == [first])
        await #expect(throws: (any Error).self) {
            let _: VPThreadPageResponse = try await legacy.call(.threadPage, VPThreadPageRequest.with { $0.threadID = second })
        }
    }
}

extension MobilePairingStateTests {
    @Test func relayConfigurationIsOriginBoundDurableAndCanReturnToDirect() async throws {
        let vault = InMemorySecretVault()
        func makeAccess() -> MobileRemoteAccess {
            MobileRemoteAccess(executable: nil, dataDirectory: "/tmp/veil-example", hostName: "Example", vault: vault)
        }
        let access = makeAccess()
        let origin = "https://relay.example.com/"
        let originField = Data(origin.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let code = "veil1." + originField + "." + String(repeating: "A", count: 43)
        #expect(try MobileRelayConfiguration(enrollmentCode: code).origin == origin)
        #expect(throws: MobilePairingWire.Failure.self) { try MobileRelayConfiguration(enrollmentCode: "veil1.invalid") }
        try await access.saveRelay(address: "https://Relay.Example.com:443", code: code)
        let restored = makeAccess()
        let snapshot = try await restored.snapshot()
        #expect(snapshot.relayURL == origin)
        #expect(snapshot.enrollmentPending)
        await #expect(throws: MobilePairingWire.Failure.unauthorized) {
            try await restored.saveRelay(address: "https://other.example.com", code: code)
        }
        #expect(try await restored.snapshot().relayURL == origin)
        try await restored.saveRelay(address: "https://other.example.com:8443", code: "")
        #expect(try await makeAccess().snapshot().enrollmentPending == false)
        try await restored.saveRelay(address: "", code: "")
        #expect(try await makeAccess().snapshot().relayURL == nil)
        #expect(try vault.listNames().isEmpty)
    }

    @Test func invalidServerAddressesNeverReplaceRelayConfiguration() throws {
        for value in ["", "http://relay.example.com", "https://user@relay.example.com", "https://example.com:0",
                      "https://example.com:65536", "https://example.com/a", "https://example.com/?code=a",
                      "https://example.com/#a", "https://example.com/%2F"] {
            #expect(throws: MobilePairingWire.Failure.malformed) {
                try MobileRelayConfiguration(address: value, code: "")
            }
        }
    }
}

extension MobilePairingStateTests {
    private func event(_ id: UInt64, _ result: VMLinkEvent.OneOf_Result) throws -> String {
        let payload = try VMLinkEvent.with { $0.id = id; $0.result = result }.serializedData()
        var size = UInt32(payload.count).bigEndian
        let frame = withUnsafeBytes(of: &size) { Data($0) } + payload
        return "echo '\(frame.base64EncodedString())' | base64 -D"
    }

    private func expectCommand(_ id: UInt64, _ op: VMLinkCommand.OneOf_Operation) throws -> String {
        let bytes = try VMLinkCommand.with { $0.id = id; $0.operation = op }.serializedData()
        return "[ \"$(packet | base64)\" = '\(bytes.base64EncodedString())' ] || exit 1"
    }

    private var linkScript: String {
        """
        #!/bin/sh
        packet() {
          set -- $(dd bs=1 count=4 2>/dev/null | od -An -tu1)
          [ "$#" = 4 ] || exit 1
          dd bs=1 count=$(( $3 * 256 + $4 )) 2>/dev/null
        }
        """
    }

    @Test(arguments: [true, false])
    func hostAndMacLaunchRestoreSavedRelayWithoutPairing(hasPhone: Bool) async throws {
        let fixture = Fixture()
        var config = fixture.configuration()
        let root = URL(fileURLWithPath: "/tmp/veil-restore-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(atPath: fixture.directory)
        }
        let origin = "https://relay.example.com/"
        let key = Data(repeating: 42, count: MobilePairingWire.secretLength)
        let phone = MobilePairingState.Device(endpointID: Self.phone, name: "Example phone", grant: Self.grant, directOnly: false)
        let vault = InMemorySecretVault([
            "relay-configuration": String(decoding: try JSONEncoder().encode([origin, ""]), as: UTF8.self),
            "device-key": key.base64EncodedString()
        ])
        if hasPhone {
            try vault.set("device-grants", value: String(decoding: JSONEncoder().encode([phone]), as: UTF8.self))
        }
        let exe = root.appendingPathComponent("link")
        config.dataDirectory = root.path
        config.mobileLinkExecutable = exe
        config.mobileLinkVault = vault
        let configure = VMLinkCommand.OneOf_Operation.configure(.with {
            $0.relays = [.with { $0.url = origin }]
            $0.secretKey = key
            $0.allowed = hasPhone ? [Self.phone] : []
            $0.socket = root.resolvingSymlinksInPath().appendingPathComponent("run/veild-link.sock").path
        })
        // The only command should be configure, with the original identity and allowlist.
        let script = try """
        \(linkScript)
        \(expectCommand(1, configure))
        \(event(1, .ready(.with { $0.hostID = Self.host })))
        \(event(0, .relay(.with { $0.url = origin; $0.connected = true })))
        packet >/dev/null
        """
        try script.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        defer { local.close() }
        func waitForRelay() async throws {
            try await waitUntil("relay connected", timeout: .seconds(5)) {
                try await local.call(.mobileRemoteStatus).relayConnection == .connected
            }
            let status = try await local.call(.mobileRemoteStatus)
            #expect(status.running && !status.hasPending && !status.enrollmentPending)
            #expect(status.devices.map(\.endpointID) == (hasPhone ? [Self.phone] : []))
            if hasPhone { #expect(status.devices.first?.threadID == Self.grant.threadID) }
        }
        try await waitForRelay()
        let _: VPEmpty = try await local.call(.mobileRemoteStop)
        #expect(try await !local.call(.mobileRemoteStatus).running)

        // A fresh Mac app can attach to a login item that did not restart.
        do {
            let mac = VPClient(transport: try UnixSocketConnector.connect(path: fixture.socket))
            defer { mac.close() }
            _ = try await mac.handshake(kind: .macApp, appVersion: "test")
            try await waitForRelay()
            let _: VPEmpty = try await mac.call(.mobileRemoteStop)
        }
        let retry = VPClient(transport: try UnixSocketConnector.connect(path: fixture.socket))
        defer { retry.close() }
        _ = try await retry.handshake(kind: .macApp, appVersion: "test")
        #expect(try await !retry.call(.mobileRemoteStatus).running)
        // Changing relays requires the service to be stopped, including any in-flight startup.
        let _: VPEmpty = try await retry.call(.mobileRemoteConfigure, VPMobileRemoteConfigureRequest())
        #expect(try await retry.call(.mobileRemoteStatus).relayURL.isEmpty)
        await host.shutdown()
    }

    @Test func savingEnrollsBeforePairingAndTracksTheLiveRelay() async throws {
        let fixture = Fixture()
        var config = fixture.configuration()
        let root = URL(fileURLWithPath: "/tmp/veil-link-test-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(atPath: fixture.directory)
        }
        config.dataDirectory = root.path
        let vault = InMemorySecretVault()
        config.mobileLinkVault = vault
        let exe = root.appendingPathComponent("link")
        config.mobileLinkExecutable = exe
        let origin = "https://relay.example.com/"
        let code = "veil1." + Data(origin.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
            + "." + String(repeating: "A", count: 43)

        // A pipe-only sidecar. Verify the exact order of commands without writing
        // the host's generated device key to disk or opening an external socket.
        let window = VMLinkCommand.OneOf_Operation.window(.with { $0.ttlSeconds = 300; $0.ticketRelay = origin })
        let script = try """
        \(linkScript)
        packet >/dev/null
        \(event(1, .ready(.with { $0.hostID = Self.host; $0.addresses = ["192.0.2.1:1234"] })))
        \(expectCommand(2, .manage(.with { $0.relayURL = origin; $0.register = .with { $0.invite = code } })))
        if [ ! -f "$0.retry" ]; then
            touch "$0.retry"
            \(event(2, .error("management_unreachable")))
            exit 0
        fi
        \(event(0, .relay(.with { $0.url = origin; $0.connected = true })))
        \(event(2, .ok(true)))
        \(expectCommand(3, window))
        \(event(0, .relay(.with { $0.url = origin; $0.reason = "unavailable" })))
        \(event(3, .error("management_unreachable")))
        \(expectCommand(4, .window(.with { $0.ttlSeconds = 300 })))
        \(event(4, .windowOpen(true)))
        \(expectCommand(5, window))
        \(event(0, .relay(.with { $0.url = origin; $0.connected = true })))
        \(event(5, .ticket(.with { $0.url = origin; $0.token = "fixture"; $0.expiresAt = Int64(Date().timeIntervalSince1970) + 300 })))
        # Keep the event pipe open until the host closes stdin. Redirecting
        # stdout in an exec would make the host see EOF as soon as we reply.
        cat >/dev/null
        exit 0
        """
        try script.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        defer { local.close() }
        do {
            _ = try await local.call(.mobileRemoteConfigure, VPMobileRemoteConfigureRequest.with {
                $0.relayURL = origin
                $0.enrollmentCode = code
            })
            Issue.record("Enrollment failure was ignored")
        } catch let error as VPRemoteError {
            #expect(error.error.args["reason"] == "management_unreachable")
        }
        let pending = try await local.call(.mobileRemoteStatus)
        #expect(pending.enrollmentPending && !pending.relayRegistered && !pending.running)
        #expect(pending.relayConnection == .offline)
        // Retry uses the origin-bound code from the vault, never a value from status.
        let _: VPEmpty = try await local.call(.mobileRemoteConfigure, VPMobileRemoteConfigureRequest.with {
            $0.relayURL = origin
        })
        let saved = try await local.call(.mobileRemoteStatus)
        #expect(saved.running && saved.relayRegistered && !saved.enrollmentPending)
        #expect(saved.relayConnection == .connected)
        #expect(!saved.hasPending && saved.devices.isEmpty)
        #expect(try vault.get("relay-configuration")?.contains(code) == false)

        let begin = VPMobileRemoteBeginRequest.with { $0.threadID = MobilePairingWire.Grant.allThreads }
        let localOnly = try await local.call(.mobileRemoteBegin, begin)
        let direct = try MobilePairingWire.decodeInvite(localOnly.invite)
        #expect(direct.relay == nil && direct.addresses == ["192.0.2.1:1234"])
        let lost = try await local.call(.mobileRemoteStatus)
        #expect(lost.relayRegistered && lost.relayConnection == .unavailable)
        let retry = try await local.call(.mobileRemoteBegin, begin)
        let dual = try MobilePairingWire.decodeInvite(retry.invite)
        #expect(dual.relay?.token == "fixture")
        #expect(dual.addresses == direct.addresses)
        #expect(try await local.call(.mobileRemoteStatus).relayConnection == .connected)
        let _: VPEmpty = try await local.call(.mobileRemoteStop)
        let stopped = try await local.call(.mobileRemoteStatus)
        #expect(!stopped.running && stopped.relayConnection == .offline && stopped.relayRegistered)
    }
}
