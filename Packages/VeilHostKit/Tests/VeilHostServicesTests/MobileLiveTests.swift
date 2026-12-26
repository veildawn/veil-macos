import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilClientRuntime
import VeilSurfaces
@testable import VeilHostServices

/// DEV-01, DEV-05. Use a disposable device owned exclusively by this test.
/// No existing simulator or physical device is selected for capture.
@Suite(.serialized) struct MobileLiveTests {
    private func firstDisplay(_ client: VPClient, id: String, viewer: String) async throws -> VPMobileFrame {
        let subscription = client.subscribe(.mobileWatch, VPMobileWatch.with {
            $0.id = id; $0.viewer = viewer; $0.layer = true
        })
        defer { client.cancel(stream: subscription.sid) }
        for try await item in subscription.items { return try VPMobileFrame(serializedBytes: item.payload) }
        throw DomainError(VPErrorCode.mobileUnavailable)
    }

    private func checkAgentControl(_ client: VPClient, host: VeilHost, viewer: String, id: String,
                                   frame: String, android: Bool) async throws {
        let list: VPProviderListResponse = try await client.call(.providerList)
        let provider = try #require(list.providers.first { $0.driver == "replay" })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = provider.id
            $0.runtimeMode = .supervised
        })
        let thread = try #require(ThreadID(validating: created.threadID))
        let caller = MobilePermission(thread: thread, instance: try #require(InstanceID(validating: provider.id)))
        let mobile = host.context.mobiles
        #expect(await mobile.accessible(caller).isEmpty)
        func control(_ op: VPMobileOperation) async throws {
            let _: VPEmpty = try await client.call(.mobileAction, VPMobileAction.with {
                $0.id = id; $0.viewer = viewer; $0.operation = op; $0.frameID = frame; $0.threadID = created.threadID
            })
        }
        let secondViewer = UUID().uuidString
        func secondPreview() async throws -> VPMobileFrame {
            try await client.call(.mobilePreview, VPMobileWatch.with {
                $0.id = id; $0.viewer = secondViewer
            })
        }
        let other = try await secondPreview()
        #expect(other.controller && !other.frameID.isEmpty && other.frameID != frame)
        try await control(.grant)
        let blocked = try await secondPreview()
        #expect(!blocked.controller && blocked.frameID.isEmpty && blocked.agentThreadID == created.threadID)
        let stale = VPMobileAction.with {
            $0.id = id; $0.viewer = secondViewer; $0.operation = .appearanceLight; $0.frameID = other.frameID
        }
        await #expect(throws: DomainError.self) { try await mobile.perform(stale) }
        #expect(await mobile.accessible(caller).count == 1)
        let shared = VPMobileTargetQuery.with { $0.threadID = created.threadID; $0.sharedID = id }
        #expect(try await client.call(.mobileResolve, shared).id == id)
        #expect(await mobile.accessible(.init(thread: thread, instance: .make())).isEmpty)
        let (token, screenshot) = try await mobile.agentCall(caller, id: id, tool: "veil_device_screenshot", arguments: [:])
        #expect(screenshot.image?.isEmpty == false)
        if android {
            let frameID = try #require(screenshot.json["frame_id"]?.string)
            _ = try await mobile.agentCall(caller, id: id, tool: "veil_device_input",
                                           arguments: ["frame_id": JSON(frameID), "action": "home"])
            let (_, nodes) = try await mobile.agentCall(caller, id: id, tool: "veil_device_snapshot", arguments: [:])
            #expect(nodes.json["untrusted_nodes"]?.array != nil)
        } else {
            try #require(await mobile.accessible(caller).first?["gesture"]?.bool == true)
            let frameID = try #require(screenshot.json["frame_id"]?.string)
            _ = try await mobile.agentCall(caller, id: id, tool: "veil_device_input",
                                           arguments: ["frame_id": JSON(frameID), "action": "tap", "x": 50, "y": 100])
        }
        let watched: VPMobileFrame = try await client.call(.mobilePreview, VPMobileWatch.with {
            $0.id = id; $0.viewer = viewer
        })
        #expect(watched.agentThreadID == created.threadID)
        #expect(watched.grantDeadlineMs > Int64(Date().timeIntervalSince1970 * 1000))
        #expect(watched.recent.contains { $0.operation == .grant })
        if android {
            #expect(watched.recent.contains { $0.agent && $0.operation == .home })
            try await control(.takeover)
        } else {
            #expect(watched.simulatorInput && !watched.controller && watched.frameID.isEmpty)
            #expect(watched.recent.contains { $0.agent && $0.operation == .tap && $0.x == 50 && $0.y == 100 })
            // A live preview and a takeover must both work during a gesture.
            let (_, shot) = try await mobile.agentCall(caller, id: id, tool: "veil_device_screenshot", arguments: [:])
            let token = try #require(shot.json["frame_id"]?.string)
            let holding = Task {
                _ = try await mobile.agentCall(caller, id: id, tool: "veil_device_input", arguments: [
                    "frame_id": JSON(token), "action": "swipe", "x": 500, "y": 700,
                    "end_x": 500, "end_y": 700, "duration_ms": 3000
                ])
            }
            var observed = false
            let deadline = ContinuousClock.now + .seconds(6)
            while ContinuousClock.now < deadline {
                let view = try await firstDisplay(client, id: id, viewer: viewer)
                if view.recent.first?.operation == .swipe {
                    #expect(view.recent.first?.agent == true && !view.controller && view.frameID.isEmpty)
                    #expect(view.recent.first?.durationMs == 3000)
                    observed = true
                    break
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            #expect(observed)
            let started = ContinuousClock.now
            try await control(.takeover)
            await #expect(throws: DomainError(VPErrorCode.notAuthorized)) { try await holding.value }
            #expect(started.duration(to: .now) < .seconds(2))
        }
        let reclaimed = try await secondPreview()
        #expect(reclaimed.controller && reclaimed.agentThreadID.isEmpty && reclaimed.frameID != other.frameID)
        try await control(.takeover)
        #expect(try await secondPreview().frameID == reclaimed.frameID)
        await #expect(throws: DomainError.self) { try await mobile.perform(stale) }
        let _: VPEmpty = try await client.call(.mobileAction, VPMobileAction.with {
            $0.id = id; $0.viewer = secondViewer; $0.operation = .release
        })
        #expect(try await client.call(.mobileResolve, shared).id.isEmpty)
        #expect(!(await mobile.current(id: id, token: token, caller: caller)))
        await #expect(throws: DomainError.self) {
            _ = try await mobile.agentCall(caller, id: id, tool: "veil_device_screenshot", arguments: [:])
        }
    }

    /// Metadata only, never issue a screenshot or open a capture session.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_USB_LIVE"] == "1"))
    func wiredDisplayMetadata() async throws {
        struct Observer: ProcessObserver {
            func started(_ stamp: ProcessStamp, kind: String, owner: String) {}
            func exited(_ stamp: ProcessStamp) {}
        }
        let sdk = MobileTools(environment: ProcessInfo.processInfo.environment, observer: Observer())
        let phones = await sdk.apple().0.filter { $0.wiredScreen != nil }
        try #require(phones.count == 1)
        let target = phones[0]
        let data = try await sdk.deviceFile(["device", "info", "displays", "--device", target.address],
                                            option: "--json-output", ext: "json")
        let viewer = UUID().uuidString
        let screen = try #require(MobileFrames.usbScreen(data, target: target, viewer: viewer, uniqueName: true))
        #expect(screen.png.isEmpty && screen.contextID == 0 && screen.width > 0 && screen.height > 0)
        #expect(screen.usbScreenKeys.contains(MobileScreenKey.name(target.info.name, viewer: viewer)))
    }

    /// Only the AVD created under a caller-provided temporary SDK home is eligible.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_AVD_LIVE"] == "1"))
    func isolatedAndroidCaptureAndGesture() async throws {
        let env = ProcessInfo.processInfo.environment
        let name = try #require(env["VEIL_TEST_AVD"])
        try #require(name.hasPrefix("Veil_Test_") && UUID(uuidString: String(name.dropFirst(10))) != nil)
        try #require(env["ANDROID_AVD_HOME"]?.contains("veil-avd-test-") == true)
        let f = Fixture()
        defer { try? FileManager.default.removeItem(atPath: f.directory) }
        let host = try await f.start()
        do {
            let client = try await f.client()
            defer { client.close() }
            let viewer = UUID().uuidString
            func perform(_ op: VPMobileOperation, device: String, frame: String = "", argument: String = "") async throws {
                let _: VPEmpty = try await client.call(.mobileAction, VPMobileAction.with {
                    $0.id = device; $0.viewer = viewer; $0.operation = op; $0.frameID = frame; $0.argument = argument
                    $0.x = 150; $0.y = 250; $0.endX = 150; $0.endY = 120; $0.durationMs = 150
                })
            }
            func targets() async throws -> [VPMobileDevice] {
                let list: VPMobileInventory = try await client.call(.mobileList)
                return list.devices.filter { $0.name == name }
            }
            let initial = try #require(try await targets().first { $0.kind == .avd && !$0.owned })
            try await perform(.boot, device: initial.id)
            var found: VPMobileDevice?
            for _ in 0..<60 {
                try await Task.sleep(for: .seconds(2))
                let rows = try await targets()
                found = rows.first { $0.kind == .emulator && $0.state == "ready" && $0.owned }
                if found != nil { break }
                if !rows.contains(where: \.owned) { break }
            }
            let device = try #require(found)
            let image: VPMobileFrame = try await client.call(.mobilePreview, VPMobileWatch.with {
                $0.id = device.id; $0.viewer = viewer
            })
            try #require(image.width > 0 && image.height > 0 && image.controller)
            try await perform(.rotation, device: device.id, frame: image.frameID, argument: "0")
            try await perform(.rotation, device: device.id, frame: image.frameID, argument: "free")
            try await perform(.fontSize, device: device.id, frame: image.frameID, argument: "normal")
            try await perform(.home, device: device.id, frame: image.frameID)
            try await perform(.swipe, device: device.id, frame: image.frameID)
            try await checkAgentControl(client, host: host, viewer: viewer, id: device.id, frame: image.frameID, android: true)
            try await perform(.shutdown, device: device.id)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_SIM_LIVE"] == "1"))
    func publicSimulatorPreviewAndOwnedShutdown() async throws {
        let env = ProcessInfo.processInfo.environment
        let name = "Veil-Test-" + UUID().uuidString
        // simctl picks the newest compatible installed runtime by default.
        var arguments = ["simctl", "create", name, "com.apple.CoreSimulator.SimDeviceType.iPhone-16"]
        if let runtime = env["VEIL_SIM_RUNTIME"], !runtime.isEmpty { arguments.append(runtime) }
        let create = try await CommandRunner.run("/usr/bin/xcrun", arguments, environment: env)
        let id = try #require(UUID(uuidString: create.trimmedStdout)).uuidString
        let f = Fixture()
        defer { try? FileManager.default.removeItem(atPath: f.directory) }
        func removeFixture() async {
            _ = try? await CommandRunner.run("/usr/bin/xcrun", ["simctl", "delete", id], environment: env)
        }
        do {
            final class BundleMarker {}
            let products = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
            let executable = products.appendingPathComponent("veild").path
            try #require(FileManager.default.isExecutableFile(atPath: executable))
            var configuration = f.configuration()
            configuration.simulatorBridgeExecutable = executable
            let host = try await VeilHost.start(configuration)
            do {
                try await host.probeProviders()
                let client = try await f.client()
                defer { client.close() }
                func target() async throws -> VPMobileDevice {
                    let list: VPMobileInventory = try await client.call(.mobileList)
                    guard let selected = list.devices.first(where: { $0.kind == .simulator && $0.name == name }) else {
                        throw DomainError(VPErrorCode.mobileUnavailable)
                    }
                    return selected
                }
                let initial = try await target()
                try #require(initial.state == "stopped" && !initial.owned)
                let viewer = UUID().uuidString
                func live() async throws -> VPMobileFrame {
                    try await firstDisplay(client, id: initial.id, viewer: viewer)
                }
                func perform(_ op: VPMobileOperation, argument: String = "") async throws {
                    // The viewer keeps renewing its lease between slow SDK operations.
                    let frame = op == .boot || op == .shutdown ? "" : try await live().frameID
                    let _: VPEmpty = try await client.call(.mobileAction, VPMobileAction.with {
                        $0.id = initial.id; $0.viewer = viewer; $0.operation = op; $0.frameID = frame; $0.argument = argument
                    })
                }
                try await perform(.boot)
                let boot = try await CommandRunner.run("/usr/bin/xcrun", ["simctl", "bootstatus", id],
                                                       environment: env, timeout: .seconds(120))
                try #require(boot.succeeded)
                let ready = try await target()
                try #require(ready.id == initial.id && ready.state == "ready" && ready.owned)
                let query = VPMobileTargetQuery.with { $0.threadID = "test"; $0.simulator = id }
                let resolved = try await client.call(.mobileResolve, query)
                try #require(resolved.id == initial.id && resolved.state == "ready")
                // A worker that cannot load the installed Xcode must leave
                // simctl preview and local SDK operations available, without
                // advertising (or attempting) native gestures.
                let fallback = MobileDevices(simulatorBridge: "/usr/bin/false") {
                    MobileTools(environment: env, observer: host.context.observer)
                }
                let external = await fallback.resolve(query)
                try #require(!external.id.isEmpty && !external.owned)
                let still = try await fallback.preview(.with {
                    $0.id = external.id; $0.viewer = viewer
                }, layer: true)
                #expect(still.controller && !still.simulatorInput && !still.png.isEmpty && still.contextID == 0)
                await #expect(throws: DomainError(VPErrorCode.mobileUnavailable)) {
                    try await fallback.perform(.with {
                        $0.id = external.id; $0.viewer = viewer; $0.frameID = still.frameID; $0.operation = .tap
                    })
                }
                await fallback.reap(stop: true)
                // The live subscription carries geometry and a display handle,
                // never image bytes. A separate capture still returns a real PNG.
                let preview = try await live()
                #expect(preview.contextID != 0 && preview.png.isEmpty)
                let image: VPMobileFrame = try await client.call(.mobilePreview, VPMobileWatch.with {
                    $0.id = resolved.id; $0.viewer = viewer
                })
                try #require(image.width > 0 && image.height > 0 && image.controller && image.simulatorInput)
                #expect(image.png.starts(with: [137, 80, 78, 71]) && image.contextID == 0)
                #expect(preview.width == image.width && preview.height == image.height && preview.frameID == image.frameID)
                let next = try await live()
                #expect(next.simulatorInput && next.controller && next.frameID == preview.frameID)
                #expect(next.contextID != 0 && next.png.isEmpty)
                #expect(ready.idleDeadlineMs > 0)
                try await perform(.appearanceDark)
                try await perform(.appearanceLight)
                for size in ["small", "large", "accessibility", "normal"] {
                    try await perform(.fontSize, argument: size)
                }
                try await perform(.launch, argument: "com.apple.Preferences")
                try await perform(.terminate, argument: "com.apple.Preferences")
                try await perform(.setLocation, argument: "25.04,121.56")
                try await perform(.clearLocation)
                // First import initializes the photo library on a clean runtime.
                // Only copy an image captured on this same disposable simulator.
                let media = URL(fileURLWithPath: f.directory).appendingPathComponent("preview.png")
                try image.png.write(to: media)
                try await perform(.media, argument: media.path)
                try await checkAgentControl(client, host: host, viewer: viewer, id: initial.id, frame: try await live().frameID, android: false)
                let fresh = try await live()
                try #require(fresh.simulatorInput && fresh.controller && fresh.frameID != image.frameID)
                let _: VPEmpty = try await client.call(.mobileAction, VPMobileAction.with {
                    $0.id = initial.id; $0.viewer = viewer; $0.frameID = fresh.frameID; $0.operation = .swipe
                    $0.x = 640; $0.y = 600; $0.endX = 120; $0.endY = 600; $0.durationMs = 250
                })
                try await perform(.home)
                try await perform(.hardwareKey, argument: "escape")
                let last = try await live()
                let drag = try #require(last.recent.first { !$0.agent && $0.operation == .swipe })
                #expect(drag.durationMs == 0 && drag.x == 0 && drag.endX == 0)
                #expect(last.recent.contains { !$0.agent && $0.operation == .home })
                try await perform(.shutdown)
                #expect(try await target().state == "stopped")
            } catch {
                await host.shutdown()
                throw error
            }
            await host.shutdown()
        } catch {
            await removeFixture()
            throw error
        }
        await removeFixture()
    }
}
