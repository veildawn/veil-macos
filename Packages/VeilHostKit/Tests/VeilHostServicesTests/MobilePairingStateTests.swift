import Foundation
import Testing
import VeilProtocol
@testable import VeilHostServices

struct MobilePairingStateTests {
    private static let host = String(repeating: "a", count: 64)
    private static let phone = String(repeating: "b", count: 64)
    private static let other = String(repeating: "c", count: 64)
    private static let grant = MobilePairingWire.Grant(threadID: "fixture-thread", canSend: false)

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
