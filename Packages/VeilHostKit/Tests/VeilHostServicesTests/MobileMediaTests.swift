import CryptoKit
import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
import VeilProviders
import VeilTransport
@testable import VeilHostServices

struct MobileMediaTests {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
    private func digest(_ path: String) -> Data { Data(SHA256.hash(data: Data(path.utf8))) }

    @Test func resolvesOnlyRecordedMediaAndReturnsOriginalBytes() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = "图 片.png"
        let file = dir.appendingPathComponent(path)
        try png.write(to: file)
        let argument = #"{"file_path":"图 片.png"}"#
        let preview = MobileRemoteGateway.viewedImage(argument, workspace: dir.path, viewedAt: Date())
        #expect(preview?.starts(with: [255, 216, 255]) == true)
        let original = MobileRemoteGateway.imageData(argument, workspace: dir.path, viewedAt: Date())
        #expect(original?.0 == png)
        func read(_ markdown: String, _ target: String, _ offset: UInt64 = 0, sent: Date = Date()) -> VPItemBodyResponse? {
            let request = VPItemBodyRequest.with { $0.mobileMediaDigest = digest(target); $0.mobileMediaOffset = offset }
            return MobileRemoteGateway.messageMedia(markdown, request: request, workspace: dir.path, sentAt: sent)
        }
        #expect(read("![](./图%20片.png?v=2#preview)", "./" + path)?.mediaChunk == png)
        #expect(read("**[example](<图 片.png>)**", path)?.mediaChunk == png)
        #expect(read("![](\(file.absoluteString))", file.path)?.mediaChunk == png)
        let percentPath = "图%20片.png"
        try png.write(to: dir.appendingPathComponent(percentPath))
        #expect(read("![](./%E5%9B%BE%2520%E7%89%87.png)", "./" + percentPath)?.mediaChunk == png)
        let componentPath = "component.png"
        try png.write(to: dir.appendingPathComponent(componentPath))
        #expect(read("![](./\(componentPath)#️⃣.png)", "./" + componentPath)?.mediaChunk == png)
        #expect(read("![](./\(componentPath)?️.png)", "./" + componentPath)?.mediaChunk == png)
        #expect(read("![x](other.png)", path) == nil)
        #expect(read("![x](<图 片.png>)", path, sent: .distantPast) == nil)
        #expect(read("`![x](<图 片.png>)`", path) == nil)
        #expect(read("```\n![x](<图 片.png>)\n```", path) == nil)
        #expect(read("![x](../secret.png)", "../secret.png") == nil)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link.png"), withDestinationURL: file)
        #expect(read("![](link.png)", "link.png") == nil)
        var movie = Data([0, 0, 0, 16]) + Data("ftypisom".utf8)
        movie.append(Data(repeating: 7, count: 4 << 20))
        try movie.write(to: dir.appendingPathComponent("clip.mp4"))
        let html = #"<video controls><source src="clip.mp4"></video>"#
        let first = try #require(read(html, "clip.mp4"))
        #expect(first.mediaSize == movie.count)
        #expect(first.mediaChunk.count == 4 << 20)
        let last = try #require(read("[clip](clip.mp4)", "clip.mp4", 4 << 20))
        #expect(first.mediaChunk + last.mediaChunk == movie)
        #expect(read(html, "clip.mp4", UInt64(movie.count)) == nil)
        try Data("RIFF0000WAVE".utf8).write(to: dir.appendingPathComponent("voice.wav"))
        #expect(read(#"<audio src="voice.wav"></audio>"#, "voice.wav")?.mediaSize == 12)
        try Data("not audio".utf8).write(to: dir.appendingPathComponent("voice.wav"))
        #expect(read("[voice](voice.wav)", "voice.wav") == nil)
    }

    @Test func audioPreviewRequiresTheRecordedReferenceAndNeverSendsAudioBytes() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // One second of mono PCM silence at 8 kHz.
        var wav = Data("RIFF".utf8)
        wav.append(contentsOf: [0xa4, 0x3e, 0, 0])
        wav.append(Data("WAVEfmt ".utf8))
        wav.append(contentsOf: [16, 0, 0, 0, 1, 0, 1, 0, 0x40, 0x1f, 0, 0, 0x80, 0x3e, 0, 0, 2, 0, 16, 0])
        wav.append(Data("data".utf8))
        wav.append(contentsOf: [0x80, 0x3e, 0, 0])
        wav.append(Data(repeating: 0, count: 16000))
        try wav.write(to: dir.appendingPathComponent("example.wav"))
        func preview(_ text: String, offset: UInt64 = 0) async -> VPItemBodyResponse? {
            let request = VPItemBodyRequest.with {
                $0.mobileMediaDigest = digest("./example.wav")
                $0.mobileMediaPreview = true
                $0.mobileMediaOffset = offset
            }
            return await MobileRemoteGateway.messagePreview(text, request: request, workspace: dir.path, sentAt: Date())
        }
        let result = try #require(await preview("[Sound](./example.wav)"))
        #expect(result.mobileMediaDurationMs == 1000)
        #expect(result.mediaSize == wav.count)
        #expect(result.mediaChunk.isEmpty && result.imageJpeg.isEmpty)
        #expect(await preview("[Other](./other.wav)") == nil)
        #expect(await preview("`[Sound](./example.wav)`") == nil)
        #expect(await preview("[Sound](./example.wav)", offset: 1) == nil)
    }

    @Test func temporaryScreenshotUpdatedAfterReply() throws {
        let dir = URL(fileURLWithPath: "/tmp/mobile-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("home.png")
        try Data("partial".utf8).write(to: file)
        let sent = Date()
        let writer = try FileHandle(forWritingTo: file)
        try writer.write(contentsOf: png)
        try writer.close()
        let request = VPItemBodyRequest.with { $0.mobileMediaDigest = digest(file.path) }
        func read() -> Data? {
            MobileRemoteGateway.messageMedia("首页截图如下：\n\n![首页截图](\(file.path))",
                request: request, workspace: nil, sentAt: sent)?.mediaChunk
        }
        #expect(read() == png)
        #expect(MobileRemoteGateway.viewedImage(file.path, workspace: nil, viewedAt: sent) != nil)
        #expect(MobileRemoteGateway.imageData(file.path, workspace: nil, viewedAt: sent)?.0 == png)
        try FileManager.default.removeItem(at: file)
        try png.write(to: file)
        #expect(read() == nil)
    }

    @Test func scopedPhoneReadsRelativeImageThroughGateway() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start(script: ReplayScript(turns: [[.message(id: "reply", text: "![Image](./photo.png)")]]))
        defer { Task { await host.shutdown() } }
        let local = try await fixture.client()
        defer { local.close() }
        let providers: VPProviderListResponse = try await local.call(.providerList)
        let project: VPProjectAddResponse = try await local.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = fixture.directory
            $0.name = "Example"
        })
        let created: VPThreadCreateResponse = try await local.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection.instanceID = providers.providers[0].id
        })
        try png.write(to: URL(fileURLWithPath: fixture.directory).appendingPathComponent("photo.png"))
        let sent: VPTurnSendResponse = try await local.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message.text = "Show an image"
        })
        let stream = local.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        _ = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns[sent.turnID]?.status == .completed })
        let page: VPThreadPageResponse = try await local.call(.threadPage, VPThreadPageRequest.with { $0.threadID = created.threadID })
        let reply = try #require(page.items.first { $0.kind == .assistantMessage })
        let request = VPItemBodyRequest.with {
            $0.mobileThreadID = created.threadID
            $0.itemID = reply.id
            $0.mobileMediaDigest = digest("./photo.png")
        }
        for allowed in [false, true] {
            let (a, b) = InMemoryTransport.pair()
            let grant = MobilePairingWire.Grant(threadID: allowed ? created.threadID : TypeID.make("thr"), canSend: false)
            let gateway = MobileRemoteGateway(transport: a, host: host.context, deviceID: "example", grant: grant, permitted: { true })
            Task { await gateway.run() }
            let phone = VPClient(transport: b)
            defer { phone.close() }
            _ = try await phone.handshake(kind: .macApp, appVersion: "test")
            if allowed {
                let result: VPItemBodyResponse = try await phone.call(.itemBody, request)
                #expect(result.mediaChunk == png)
            } else {
                await #expect(throws: (any Error).self) { try await phone.call(.itemBody, request) }
            }
        }
    }
}
