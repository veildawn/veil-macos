import CryptoKit
import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilTransport

/// Deliberately not the local Gateway: a verified remote device can access
/// approved conversations, never local admin, filesystem, terminal, agent
/// configuration, or approval routes, even if it lies in VP Hello.
struct MobileRemoteGateway: Sendable {
    let transport: any FrameTransport
    let host: HostContext
    let deviceID: String
    let grant: MobilePairingWire.Grant
    let permitted: @Sendable () -> Bool

    func run() async {
        var greeted = false
        var subscription: (id: UInt64, task: Task<Void, Never>)?
        defer { subscription?.task.cancel(); transport.close() }
        do {
            for try await frame in transport.inbound {
                guard permitted() else { return }
                switch frame.kind {
                case let .hello(hello) where !greeted:
                    let matching = hello.schemaFingerprint == VPProtocol.schemaFingerprint
                    let reply = VPHello.with {
                        $0.version = VPProtocol.current
                        $0.kind = .host
                        $0.hostID = host.hostID
                        $0.appVersion = host.appVersion
                        $0.schemaFingerprint = VPProtocol.schemaFingerprint
                        if !matching { $0.error = VPVeilError(code: VPErrorCode.protocolUnsupportedVersion) }
                    }
                    transport.send(.with { $0.hello = reply })
                    guard matching else { return }
                    greeted = true
                case let .request(request) where greeted:
                    await respond(request)
                case let .streamOpen(open) where greeted:
                    guard subscription == nil, open.sid != 0, open.op == VPOperation.threadSubscribe.rawValue,
                          let request = try? VPThreadSubscribeRequest(serializedBytes: open.payload),
                          grant.permits(request.threadID),
                          let id = ThreadID(validating: request.threadID)
                    else {
                        end(open.sid, error: VPErrorCode.notAuthorized)
                        continue
                    }
                    subscription = (open.sid, Task { await watch(threadID: id, open: open, window: request.window) })
                case let .cancel(cancel) where cancel.isStream:
                    if let current = subscription, current.id == cancel.id {
                        current.task.cancel()
                        subscription = nil
                    }
                case let .ping(ping) where greeted:
                    transport.send(.with { $0.pong = .with { $0.nonce = ping.nonce } })
                default:
                    // No client-sent stream items, media reports or other
                    // local protocol extensions on this connection.
                    return
                }
            }
        } catch {
            // This is a device session; don't log remote payloads or host errors.
        }
    }

    private func respond(_ request: VPRequest) async {
        guard permitted(), request.id != 0 else { return }
        let response: VPResponse
        do {
            let bytes = try await dispatch(request)
            response = .with { $0.id = request.id; $0.ok = bytes }
        } catch MobilePairingWire.Failure.unauthorized {
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.notAuthorized) }
        } catch MobilePairingWire.Failure.malformed, is BinaryDecodingError {
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.protocolInvalidPayload) }
        } catch let error as DomainError {
            // Preserve only the code. Arguments from a local route may contain
            // workspace paths, adapter diagnostics, or other private metadata.
            let code = VPMap.error(error).code
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: code) }
        } catch {
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.hostInternal) }
        }
        guard permitted() else { return }
        transport.send(.with { $0.response = response })
    }

    private func dispatch(_ request: VPRequest) async throws -> Data {
        guard permitted(), let op = VPOperation(rawValue: request.op),
              grant.isValid
        else { throw MobilePairingWire.Failure.unauthorized }
        switch op {
        case .hostInfo:
            return try VPHostInfo.with {
                $0.hostID = host.hostID
                $0.appVersion = host.appVersion
                $0.protocolVersion = VPProtocol.current
                $0.startedAtMs = Int64(host.startedAt.timeIntervalSince1970 * 1_000)
            }.serializedData()
        case .threadList:
            let input = try VPThreadListRequest(serializedBytes: request.payload)
            guard input.projectID.isEmpty, input.group == .unspecified, input.pageToken.utf8.count <= 512 else {
                throw MobilePairingWire.Failure.unauthorized
            }
            if grant.coversAllThreads {
                let cursor = ThreadID(validating: input.pageToken)
                guard input.pageToken.isEmpty || cursor != nil else { throw MobilePairingWire.Failure.malformed }
                let limit = Int(input.limit == 0 ? 50 : min(input.limit, 200))
                let rows = try host.store.threadsByID(after: cursor, limit: limit + 1)
                return try VPThreadListResponse.with { response in
                    response.threads = rows.prefix(limit).map { row in
                        .with { $0.id = row.id.rawValue; $0.title = row.title ?? "" }
                    }
                    if rows.count > limit { response.nextPageToken = rows[limit - 1].id.rawValue }
                }.serializedData()
            }
            guard input.pageToken.isEmpty, let id = ThreadID(validating: grant.threadID) else {
                throw MobilePairingWire.Failure.unauthorized
            }
            return try VPThreadListResponse.with { response in
                if let thread = try host.store.thread(id) {
                    response.threads = [.with { $0.id = id.rawValue; $0.title = thread.title ?? "" }]
                }
            }.serializedData()
        case .threadPage:
            let input = try VPThreadPageRequest(serializedBytes: request.payload)
            guard grant.permits(input.threadID) else { throw MobilePairingWire.Failure.unauthorized }
            let page = try await host.handleThreadPage(.with {
                $0.threadID = input.threadID
                $0.beforeOrdinal = input.beforeOrdinal
                $0.limit = input.limit == 0 ? 60 : min(input.limit, 100)
            }, CallContext(commandID: "", peer: .unspecified))
            return try VPThreadPageResponse.with {
                $0.items = page.items.map(Self.mobileItem)
                $0.hasMoreBefore_p = page.hasMoreBefore_p
            }.serializedData()
        case .turnSend:
            let input = try VPTurnSendRequest(serializedBytes: request.payload)
            guard grant.canSend, permitted(), grant.permits(input.threadID),
                  let threadID = ThreadID(validating: input.threadID),
                  let target = try host.store.thread(threadID), target.lifecycle == .active, target.chat == nil,
                  !input.hasRoute, input.memberID.isEmpty,
                  input.roleID.isEmpty, input.delivery != .steer, input.message.attachments.isEmpty,
                  input.message.threadRefs.isEmpty, (1...16_384).contains(input.message.text.utf8.count),
                  input.message.clientMessageID.utf8.count <= 128,
                  let command = CommandID(validating: request.commandID)
            else { throw MobilePairingWire.Failure.unauthorized }
            let narrowed = VPTurnSendRequest.with {
                $0.threadID = input.threadID
                $0.delivery = .queue
                $0.message = .with {
                    $0.text = input.message.text
                    $0.clientMessageID = input.message.clientMessageID
                }
            }
            // An external peer must not collide with local command keys or
            // another device's replay journal entry.
            let bytes = Array(SHA256.hash(data: Data("veil-mobile:1:\(deviceID):\(input.threadID):\(command.rawValue)".utf8)))
            let time = bytes.prefix(6).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let counter = (UInt16(bytes[6]) << 8 | UInt16(bytes[7])) & 0x0FFF
            let scoped = TypeID.make("cmd", millis: time, counter: counter, entropy: bytes.dropFirst(8))
            guard permitted() else { throw MobilePairingWire.Failure.unauthorized }
            return try await Data(host.call(.turnSend, payload: narrowed.serializedData(), commandID: scoped))
        default:
            throw MobilePairingWire.Failure.unauthorized
        }
    }

    private func watch(threadID: ThreadID, open: VPStreamOpen, window: UInt32) async {
        do {
            let visibleItems = OSAllocatedUnfairLock(initialState: Set<String>())
            let sender: StreamSender = { seq, message in
                guard permitted(), let update = message as? VPThreadUpdate else { throw CancellationError() }
                let safeUpdate = visibleItems.withLock { Self.mobileUpdate(update, visibleItems: &$0) }
                let bytes = try safeUpdate.serializedData()
                transport.send(.with {
                    $0.streamItem = .with { $0.sid = open.sid; $0.seq = seq; $0.payload = bytes }
                })
            }
            try await ThreadSubscription(host: host, threadID: threadID,
                                         window: Int(window == 0 ? 60 : min(100, window)), send: sender)
                .runThread(resume: open.resumeCursor)
            if permitted() { end(open.sid, error: nil) }
        } catch is CancellationError {
        } catch {
            if permitted() { end(open.sid, error: VPErrorCode.hostInternal) }
        }
    }

    private func end(_ id: UInt64, error: String?) {
        transport.send(.with {
            $0.streamEnd = .with {
                $0.sid = id
                if let error { $0.error = VPVeilError(code: error) }
            }
        })
    }

    private static func mobileItem(_ item: VPItem) -> VPItem {
        VPItem.with {
            $0.ordinal = item.ordinal
            if item.kind == .userMessage || item.kind == .assistantMessage {
                $0.id = item.id
                $0.threadID = item.threadID
                $0.kind = item.kind
                $0.text = item.text
                $0.textTruncated = item.textTruncated
            }
        }
    }

    private static func mobileUpdate(_ update: VPThreadUpdate, visibleItems: inout Set<String>) -> VPThreadUpdate {
        switch update.kind {
        case let .snapshot(snapshot):
            visibleItems = Set(snapshot.items.filter { $0.kind == .userMessage || $0.kind == .assistantMessage }.map(\.id))
            return .with { $0.snapshot = .with {
                $0.thread = .with { $0.id = snapshot.thread.id; $0.title = snapshot.thread.title }
                $0.items = snapshot.items.map(mobileItem)
                $0.hasMoreBefore_p = snapshot.hasMoreBefore_p
            } }
        case let .delta(delta):
            for item in delta.items {
                if item.kind == .userMessage || item.kind == .assistantMessage { visibleItems.insert(item.id) }
                else { visibleItems.remove(item.id) }
            }
            // A stream resumed with no snapshot must not leak unknown append
            // targets. Fresh clients in this slice start with a snapshot.
            let safeAppends = delta.appends.filter { visibleItems.contains($0.itemID) }
            return .with { $0.delta = .with {
                if delta.hasThread { $0.thread = .with { $0.id = delta.thread.id; $0.title = delta.thread.title } }
                $0.items = delta.items.map(mobileItem)
                $0.appends = safeAppends
            } }
        case nil: return VPThreadUpdate()
        }
    }
}
