import Darwin
import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTestSupport
import VeilTransport
@testable import VeilHostServices

struct MobileRelayTests {
    private static let phone = String(repeating: "b", count: 64)
    private static let parts = ReplayScript(turns: [[.message(id: "one", text: "First part"), .message(id: "two", text: "Second part"),
                                                     .message(id: "three", text: "Done")]])

    private final class LedgerProbe: ProcessObserver {
        let stamps = OSAllocatedUnfairLock(initialState: (started: [ProcessStamp](), exited: [ProcessStamp]()))
        func started(_ stamp: ProcessStamp, kind: String, owner: String) { stamps.withLock { $0.started.append(stamp) } }
        func exited(_ stamp: ProcessStamp) { stamps.withLock { $0.exited.append(stamp) } }
    }

    private func gateway(_ host: VeilHost, transport: InMemoryTransport) {
        let gateway = MobileRemoteGateway(transport: transport, host: host.context, deviceID: Self.phone,
                                          grant: .init(threadID: MobilePairingWire.Grant.allThreads, canSend: true),
                                          permitted: { true })
        Task { await gateway.run() }
    }

    private func phoneClient(_ host: VeilHost) async throws -> VPClient {
        let (a, b) = InMemoryTransport.pair()
        gateway(host, transport: a)
        let client = VPClient(transport: b)
        _ = try await client.handshake(kind: .macApp, appVersion: "test")
        return client
    }

    private func rawPhone(_ host: VeilHost) async throws -> (InMemoryTransport, AsyncThrowingStream<VPFrame, any Error>.Iterator) {
        let (a, b) = InMemoryTransport.pair()
        gateway(host, transport: a)
        b.send(.with { $0.hello = .with {
            $0.version = VPProtocol.current
            $0.schemaFingerprint = VPProtocol.schemaFingerprint
            $0.kind = .macApp
        } })
        var frames = b.inbound.makeAsyncIterator()
        let hello = try #require(try await frames.next())
        guard case .hello = hello.kind else { throw MobilePairingWire.Failure.malformed }
        return (b, frames)
    }

    private func watchdog(_ close: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            close()
        }
    }

    private func request(_ id: UInt64, _ op: VPOperation, _ payload: Data = Data(), command: Bool = false) -> VPFrame {
        .with { $0.request = .with {
            $0.id = id
            $0.op = op.rawValue
            $0.payload = payload
            if command { $0.commandID = TypeID.make("cmd") }
        } }
    }

    private func thread(_ client: VPClient, title: String) async throws -> String {
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = replay.id
            $0.runtimeMode = .supervised
            $0.title = title
        })
        return created.threadID
    }

    private func idle(_ host: VeilHost, _ ids: [String]) async throws {
        try await waitUntil("idle threads", timeout: .seconds(5)) {
            try ids.allSatisfy { try host.context.store.thread(ThreadID(validating: $0)!)?.status == .idle }
        }
    }

    @Test func linkPacketsSurviveAnyChunking() throws {
        let packets = [Data([1]), Data(repeating: 7, count: 300), Data((0..<65_536).map { UInt8($0 % 251) })]
        var wire = Data()
        for packet in packets {
            let length = UInt32(packet.count)
            wire.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
            wire.append(packet)
        }
        for size in [1, 3, 4, 5, 4_096, wire.count] {
            var decoder = MobileLinkProcess.PacketDecoder()
            var decoded: [Data] = []
            var offset = 0
            while offset < wire.count {
                decoder.append(wire.subdata(in: offset..<min(wire.count, offset + size)))
                offset += size
                while let packet = try decoder.next() { decoded.append(packet) }
            }
            #expect(decoded == packets)
        }
        for invalid in [Data([0, 0, 0, 0]), Data([0, 1, 0, 1])] {
            var decoder = MobileLinkProcess.PacketDecoder()
            decoder.append(invalid)
            #expect(throws: MobileLinkProcess.Fault.self) { try decoder.next() }
        }
    }

    @Test func stoppingTheLinkReapsItsProcessGroupAndReportsTheExit() async throws {
        let root = URL(fileURLWithPath: "/tmp/veil-link-stop-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let exe = root.appendingPathComponent("link")
        let ready = root.appendingPathComponent("ready").path
        try "#!/bin/sh\ntrap '' TERM\ntouch '\(ready)'\nwhile :; do sleep 1; done\n".write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let ledger = LedgerProbe()
        let link = try MobileLinkProcess(executable: exe, observer: ledger)
        let pid = link.pid
        #expect(ledger.stamps.withLock { $0.started.map(\.pid) } == [pid])
        try await waitUntil("link ready", timeout: .seconds(5)) { FileManager.default.fileExists(atPath: ready) }
        let stopped = ContinuousClock.now
        await link.stop()
        #expect(stopped.duration(to: .now) < .milliseconds(500))
        #expect(kill(pid, 0) == 0)
        try await waitUntil("link reaped", timeout: .seconds(8)) { ledger.stamps.withLock { $0.exited.map(\.pid) } == [pid] }
        #expect(kill(pid, 0) != 0)
        await #expect(throws: MobileLinkProcess.Fault.self) { try await link.request(.status(true)) }
    }

    @Test func callsAreBoundedUniqueAndCancellable() async throws {
        let calls = MobileRemoteCalls()
        #expect(calls.admit(1))
        #expect(!calls.admit(1))
        for id in 2...UInt64(MobileRemoteCalls.maxOutstanding) { #expect(calls.admit(id)) }
        #expect(!calls.admit(1_000))
        let ran = OSAllocatedUnfairLock(initialState: false)
        calls.cancel(2)
        #expect(calls.start(2) { ran.withLock { $0 = true } } == nil)
        #expect(calls.admit(1_000))
        let running = try #require(calls.start(3) {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        })
        calls.cancel(3)
        await running.value
        calls.finish(3)
        calls.cancel(999_999)
        let blocked = try #require(calls.start(4) {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        })
        calls.close()
        await blocked.value
        #expect(calls.start(5) { ran.withLock { $0 = true } } == nil)
        #expect(!calls.admit(2_000))
        #expect(!ran.withLock { $0 })
    }

    @Test func oneConnectionCarriesPipelinedReadsAndOrderedMutations() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        defer { local.close() }
        let id = try await thread(local, title: "Start")
        let connection = try await rawPhone(host)
        let phone = connection.0
        var frames = connection.1
        let guardTask = watchdog { phone.close() }
        defer { guardTask.cancel(); phone.close() }
        var expected = Set<UInt64>()
        for n in UInt64(1)...12 {
            if n % 3 == 0 {
                phone.send(request(n, .threadList, try VPThreadListRequest().serializedData()))
            } else {
                let rename = VPThreadRenameRequest.with { $0.threadID = id; $0.title = "Title \(n)" }
                phone.send(request(n, .threadRename, try rename.serializedData(), command: true))
            }
            expected.insert(n)
        }
        phone.send(.with { $0.ping = .with { $0.nonce = 42 } })
        var answered = Set<UInt64>()
        var pong = false
        while answered != expected || !pong, let frame = try await frames.next() {
            switch frame.kind {
            case let .response(response):
                guard case .ok = response.result else {
                    Issue.record("Call \(response.id) failed")
                    continue
                }
                #expect(answered.insert(response.id).inserted)
            case let .pong(reply):
                pong = reply.nonce == 42
            default:
                Issue.record("Unexpected frame")
            }
        }
        #expect(answered == expected && pong)
        #expect(try host.context.store.thread(ThreadID(validating: id)!)?.title == "Title 11")
    }

    @Test func cancellingACallKeepsTheSessionAndItsStatusStream() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        defer { local.close() }
        let id = try await thread(local, title: "Start")
        try await idle(host, [id])
        let connection = try await rawPhone(host)
        let phone = connection.0
        var frames = connection.1
        let guardTask = watchdog { phone.close() }
        defer { guardTask.cancel(); phone.close() }
        phone.send(.with { $0.streamOpen = .with {
            $0.sid = 1
            $0.op = VPOperation.threadSubscribe.rawValue
            $0.payload = try! VPThreadSubscribeRequest.with { $0.mobileStatusIds = [id] }.serializedData()
        } })
        let first = try #require(try await frames.next())
        guard case let .streamItem(snapshot) = first.kind else { throw MobilePairingWire.Failure.malformed }
        #expect(try VPThreadUpdate(serializedBytes: snapshot.payload).snapshot.thread.title == "Start")

        phone.send(.with { $0.cancel = .with { $0.id = 77; $0.isStream = false } })
        phone.send(request(5, .hostInfo))
        let answer = try #require(try await frames.next())
        guard case let .response(response) = answer.kind, case .ok = response.result else {
            throw MobilePairingWire.Failure.malformed
        }
        #expect(response.id == 5)

        let _: VPEmpty = try await local.call(.threadRename, VPThreadRenameRequest.with { $0.threadID = id; $0.title = "Renamed" })
        let next = try #require(try await frames.next())
        guard case let .streamItem(item) = next.kind else { throw MobilePairingWire.Failure.malformed }
        let update = try VPThreadUpdate(serializedBytes: item.payload)
        #expect(item.sid == 1 && item.seq > snapshot.seq)
        #expect(update.delta.thread.id == id && update.delta.thread.title == "Renamed")
    }

    @Test func statusRowsAreSentOnceAndThenOnlyWhenTheyChange() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start(script: Self.parts, pace: .milliseconds(40))
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        defer { local.close() }
        let first = try await thread(local, title: "First")
        let second = try await thread(local, title: "Second")
        let missing = ThreadID.make().rawValue
        try await idle(host, [first, second])
        let phone = try await phoneClient(host)
        let guardTask = watchdog { phone.close() }
        defer { guardTask.cancel(); phone.close() }

        let stream = phone.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.mobileStatusIds = [first, second, missing]
        })
        var rows = stream.items.makeAsyncIterator()
        var seen: [String: [(seq: UInt64, row: VPThreadSummary)]] = [:]
        func until(_ done: () -> Bool) async throws {
            while !done() {
                let item = try #require(try await rows.next())
                let update = try VPThreadUpdate(serializedBytes: item.payload)
                let row: VPThreadSummary
                switch update.kind {
                case let .snapshot(snapshot):
                    row = snapshot.thread
                    #expect(seen[row.id] == nil)
                case let .delta(delta):
                    row = delta.thread
                    #expect(delta.hasThread && seen[row.id] != nil)
                    #expect(delta.items.isEmpty && delta.appends.isEmpty)
                case nil:
                    Issue.record("Empty status frame")
                    continue
                }
                #expect([first, second].contains(row.id))
                if let last = seen[row.id]?.last {
                    #expect(item.seq > last.seq)
                    #expect(row != last.row)
                }
                seen[row.id, default: []].append((item.seq, row))
            }
        }
        try await until { seen[first] != nil && seen[second] != nil }
        #expect(seen[first]?.first?.row.title == "First" && seen[second]?.first?.row.title == "Second")

        let _: VPEmpty = try await local.call(.threadRename, VPThreadRenameRequest.with { $0.threadID = first; $0.title = "Renamed" })
        try await until { seen[first]?.last?.row.title == "Renamed" }

        let mark = seen[second]?.count ?? 0
        let _: VPTurnSendResponse = try await local.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = second
            $0.message.text = "Hello"
        })
        try await until {
            let changes = (seen[second] ?? []).dropFirst(mark)
            return changes.contains { $0.row.status != .idle } && changes.last?.row.status == .idle
        }
        #expect(seen[missing] == nil)
    }

    @Test func conversationFramesAlwaysCarrySomethingNew() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start(script: Self.parts, pace: .milliseconds(40))
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        defer { local.close() }
        let id = try await thread(local, title: "Talk")
        try await idle(host, [id])
        let phone = try await phoneClient(host)
        let guardTask = watchdog { phone.close() }
        defer { guardTask.cancel(); phone.close() }

        let stream = phone.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = id })
        var frames = stream.items.makeAsyncIterator()
        let first = try #require(try await frames.next())
        var shown = try VPThreadUpdate(serializedBytes: first.payload).snapshot.thread
        #expect(shown.id == id)

        let _: VPTurnSendResponse = try await local.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = id
            $0.message.text = "Hello"
        })
        var replied = Set<String>()
        var deltas = 0
        while !(replied.count == 3 && shown.status == .idle) {
            let item = try #require(try await frames.next())
            let update = try VPThreadUpdate(serializedBytes: item.payload)
            guard case let .delta(delta) = update.kind else {
                Issue.record("Expected a delta")
                continue
            }
            deltas += 1
            #expect(delta.hasThread || !delta.items.isEmpty || !delta.appends.isEmpty || !delta.requests.isEmpty)
            if delta.hasThread {
                #expect(delta.thread != shown)
                shown = delta.thread
            }
            replied.formUnion(delta.items.filter { $0.kind == .assistantMessage && $0.status == .completed }.map(\.id))
        }
        #expect(deltas > 0)
    }

    @Test(arguments: [0, 1, 127, 128, 16_383, 16_384, 99_900, 2_097_151, 2_097_152])
    func frameBudgetShortcutKeepsTheExactBoundary(size: Int) throws {
        let payload = Data(repeating: 0x5A, count: size)
        let frame = VPFrame.with { $0.streamItem = .with { $0.sid = .max; $0.seq = .max; $0.payload = payload } }
        let exact = 4 + (try frame.serializedData().count)
        #expect(try ThreadSubscription.fitsStreamItem(payload, limit: exact))
        #expect(try !ThreadSubscription.fitsStreamItem(payload, limit: exact - 1))
        #expect(try ThreadSubscription.fitsStreamItem(payload, limit: exact + 64))
    }
}
