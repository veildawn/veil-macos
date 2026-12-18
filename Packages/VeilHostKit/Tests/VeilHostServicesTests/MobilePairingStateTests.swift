import Foundation
import VeilClientRuntime
import VeilTransport
import Testing
import VeilProtocol
@testable import VeilHostServices

struct MobilePairingStateTests {
    private static let host = String(repeating: "a", count: 64)
    private static let phone = String(repeating: "b", count: 64)
    private static let other = String(repeating: "c", count: 64)
    private static let grant = MobilePairingWire.Grant(threadID: TypeID.make("thr"), canSend: false)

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
        func create(_ name: String) async throws -> String {
            let result: VPThreadCreateResponse = try await local.call(.threadCreate, VPThreadCreateRequest.with {
                $0.selection = .with { $0.instanceID = replay }
                $0.title = name
            })
            return result.threadID
        }
        func connect(_ scope: String) async throws -> VPClient {
            let (a, b) = InMemoryTransport.pair()
            let gateway = MobileRemoteGateway(transport: a, host: host.context, deviceID: Self.phone,
                                              grant: .init(threadID: scope, canSend: false), permitted: { true })
            Task { await gateway.run() }
            let client = VPClient(transport: b)
            _ = try await client.handshake(kind: .macApp, appVersion: "test")
            return client
        }
        let first = try await create("First")
        let phone = try await connect(MobilePairingWire.Grant.allThreads)
        defer { phone.close() }
        let _: VPEmpty = try await local.call(.mobileRemoteConfigure, VPMobileRemoteConfigureRequest.with {
            $0.relayURL = "https://relay.example.com"
        })
        await #expect(throws: (any Error).self) {
            let _: VPEmpty = try await phone.call(.mobileRemoteConfigure, VPMobileRemoteConfigureRequest())
        }
        let settings: VPMobileRemoteStatusResponse = try await local.call(.mobileRemoteStatus, VPEmpty())
        #expect(settings.relayURL == "https://relay.example.com/")
        let second = try await create("Second")
        let page: VPThreadListResponse = try await phone.call(.threadList, VPThreadListRequest.with { $0.limit = 1 })
        #expect(!page.nextPageToken.isEmpty)
        let next: VPThreadListResponse = try await phone.call(.threadList, VPThreadListRequest.with {
            $0.pageToken = page.nextPageToken
        })
        #expect(Set((page.threads + next.threads).map(\.id)) == [first, second])
        for id in [first, second] {
            let _: VPThreadPageResponse = try await phone.call(.threadPage, VPThreadPageRequest.with { $0.threadID = id })
        }
        await #expect(throws: (any Error).self) {
            let _: VPTurnSendResponse = try await phone.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = second
                $0.message.text = "Read-only device"
            })
        }
        let legacy = try await connect(first)
        defer { legacy.close() }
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
        try await access.configureRelay(address: "https://Relay.Example.com:443", code: code)
        let restored = makeAccess()
        let snapshot = try await restored.snapshot()
        #expect(snapshot.relayURL == origin)
        #expect(snapshot.enrollmentPending)
        await #expect(throws: MobilePairingWire.Failure.unauthorized) {
            try await restored.configureRelay(address: "https://other.example.com", code: code)
        }
        #expect(try await restored.snapshot().relayURL == origin)
        try await restored.configureRelay(address: "https://other.example.com:8443", code: "")
        #expect(try await makeAccess().snapshot().enrollmentPending == false)
        try await restored.configureRelay(address: "", code: "")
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
