import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
@testable import VeilHostServices

/// Exercise the host through real subprocesses without enumerating a developer's
/// USB devices or changing the settings of a running Android installation.
struct MobileDeviceFlowTests {
    private struct Observer: ProcessObserver {
        func started(_ stamp: ProcessStamp, kind: String, owner: String) {}
        func exited(_ stamp: ProcessStamp) {}
    }

    private struct AndroidFixture {
        let directory: URL
        let devices: MobileDevices

        init() throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("veil-mobile-sdk-" + UUID().uuidString)
            try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            func executable(_ path: String, _ script: String) throws {
                let url = root.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try script.write(to: url, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            }
            try executable("emulator/emulator", #"""
            #!/bin/sh
            case "$*" in
              "-list-avds") echo Veil_Test ;;
              "-avd Veil_Test -no-window -no-audio")
                echo $$ > "$ANDROID_HOME/pid"
                exec /bin/sleep 90 ;;
              *) exit 1 ;;
            esac
            """#)
            try executable("platform-tools/adb", #"""
            #!/bin/sh
            set -eu
            cd "$ANDROID_HOME"
            echo "$*" >> commands
            case "$*" in
              "devices -l")
                echo 'List of devices attached'
                echo 'USB42 device model:Personal transport_id:7'
                echo 'USB99 unauthorized model:Locked transport_id:9'
                if test -s pid && kill -0 "$(cat pid)" 2>/dev/null; then
                  echo 'emulator-5554 device model:Pixel transport_id:3'
                fi ;;
              "-t 3 emu avd name") printf 'Veil_Test\nOK\n' ;;
              "-t 3 shell getprop sys.boot_completed") echo 1 ;;
              "-t "[37]" exec-out screencap -p") cat sample.png ;;
              "-t "[37]" exec-out uiautomator dump /dev/tty") echo '<hierarchy><node text="Demo"/></hierarchy>' ;;
              "-t "[37]" logcat -d -t 1") echo entry ;;
              "-t "[37]" "*) exit 0 ;;
              *) exit 1 ;;
            esac
            """#)
            let image = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="))
            try image.write(to: root.appendingPathComponent("sample.png"))
            try Data("application".utf8).write(to: root.appendingPathComponent("demo.apk"))
            let env = ["ANDROID_HOME": root.path, "HOME": root.path, "DEVELOPER_DIR": root.appendingPathComponent("no-xcode").path]
            directory = root
            devices = MobileDevices(simulatorBridge: nil) { MobileTools(environment: env, observer: Observer()) }
        }

        func commands() throws -> String {
            try String(contentsOf: directory.appendingPathComponent("commands"), encoding: .utf8)
        }
    }

    @Test func androidEmulatorLifecycleControlsAndPorts() async throws {
        let fixture = try AndroidFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let mobile = fixture.devices
        do {
            let avd = try #require(await mobile.inventory().devices.first { $0.kind == .avd })
            let viewer = UUID().uuidString
            try await mobile.perform(.with { $0.id = avd.id; $0.viewer = viewer; $0.operation = .boot })
            let pid = fixture.directory.appendingPathComponent("pid")
            let deadline = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: pid.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let device = try #require(await mobile.inventory().devices.first { $0.kind == .emulator })
            try #require(device.owned && device.state == "ready" && device.bootDeviceID == avd.id)
            let watch = VPMobileWatch.with { $0.id = device.id; $0.viewer = viewer }
            let first = try await mobile.preview(watch)
            try #require(first.controller && !first.png.isEmpty)
            func action(_ op: VPMobileOperation, _ argument: String = "") -> VPMobileAction {
                .with {
                    $0.id = device.id; $0.viewer = viewer; $0.frameID = first.frameID; $0.operation = op
                    $0.argument = argument; $0.durationMs = 500; $0.port = 8732
                }
            }
            for op: VPMobileOperation in [.tap, .swipe, .back, .home, .recents, .appearanceLight, .appearanceDark] {
                try await mobile.perform(action(op))
            }
            let history = try await mobile.preview(watch).recent
            #expect(history.contains { !$0.agent && $0.operation == .swipe && $0.durationMs == 500 })
            for (op, values): (VPMobileOperation, [String]) in [
                (.rotation, ["0", "1", "2", "3", "free"]), (.network, ["wifiOff", "wifiOn", "dataOn", "dataOff"]),
                (.fontSize, ["small", "normal", "large", "accessibility"]),
                (.hardwareKey, ["power", "volumeUp", "volumeDown", "enter"]),
                (.launch, ["test.veil.demo"]), (.terminate, ["test.veil.demo"]), (.text, ["Test 42"]),
                (.openURL, ["http://localhost:8732"]), (.install, [fixture.directory.appendingPathComponent("demo.apk").path]),
                (.media, [fixture.directory.appendingPathComponent("sample.png").path])
            ] {
                for argument in values { try await mobile.perform(action(op, argument)) }
            }
            await #expect(throws: DomainError(VPErrorCode.notAuthorized)) { try await mobile.perform(action(.reverse)) }
            try await mobile.perform(action(.reverse), allowedPorts: [8732])
            #expect(try await mobile.preview(watch).mappedPorts == [8732])
            try await mobile.perform(action(.reverseRemove))
            #expect(try await mobile.preview(watch).mappedPorts.isEmpty)
            await #expect(throws: DomainError(VPErrorCode.notAuthorized)) { try await mobile.perform(action(.reverseRemove)) }

            let trace = try fixture.commands()
            for expected in ["shell input tap 0 0", "shell input swipe 0 0 0 0 500", "shell input keyevent 187",
                             "shell input text Test%s42", "shell settings put system font_scale 2.0",
                             "shell wm user-rotation lock 3", "shell wm user-rotation free", "shell svc wifi disable",
                             "shell svc data enable", "shell am force-stop test.veil.demo", "reverse --no-rebind tcp:8732 tcp:8732",
                             "reverse --remove tcp:8732", "install /", "push /"] {
                #expect(trace.contains("-t 3 " + expected))
            }
            #expect(!trace.contains("-t 7 ") && !trace.contains("-t 9 "))
            try await mobile.perform(action(.shutdown))
            #expect(await mobile.inventory().devices.contains { $0.kind == .avd && $0.state == "stopped" })
        } catch {
            await mobile.reap(stop: true)
            throw error
        }
        await mobile.reap(stop: true)
    }

    @Test func physicalDeviceRequiresConfirmationAndReleasesAllViewersOnlyDuringGrant() async throws {
        let fixture = try AndroidFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let mobile = fixture.devices
        let inventory = await mobile.inventory()
        let phone = try #require(inventory.devices.first { $0.name == "Personal" })
        let locked = try #require(inventory.devices.first { $0.name == "Locked" })
        let watch = VPMobileWatch.with { $0.id = phone.id; $0.viewer = UUID().uuidString }
        let other = VPMobileWatch.with { $0.id = phone.id; $0.viewer = UUID().uuidString }
        await #expect(throws: DomainError.self) {
            try await mobile.preview(.with { $0.id = locked.id; $0.viewer = watch.viewer })
        }
        let first = try await mobile.preview(watch)
        let second = try await mobile.preview(other)
        #expect(first.controller && second.controller && first.frameID != second.frameID)
        let caller = MobilePermission(thread: .make(), instance: .make())
        var grant = VPMobileAction.with {
            $0.id = phone.id; $0.viewer = watch.viewer; $0.frameID = first.frameID
            $0.operation = .grant; $0.threadID = caller.thread.rawValue
        }
        let human = VPMobileAction.with {
            $0.id = phone.id; $0.viewer = other.viewer; $0.frameID = second.frameID; $0.operation = .home
        }
        try await mobile.perform(human)
        await #expect(throws: DomainError(VPErrorCode.notAuthorized)) { try await mobile.perform(grant, grant: caller) }
        grant.argument = "physical_confirmed"
        try await mobile.perform(grant, grant: caller)
        let blocked = try await mobile.preview(other)
        #expect(!blocked.controller && blocked.frameID.isEmpty && blocked.agentThreadID == grant.threadID)
        await #expect(throws: DomainError(VPErrorCode.notAuthorized)) { try await mobile.perform(human) }
        let (_, shot) = try await mobile.agentCall(caller, id: phone.id, tool: "veil_device_screenshot", arguments: [:])
        let token = try #require(shot.json["frame_id"]?.string)
        _ = try await mobile.agentCall(caller, id: phone.id, tool: "veil_device_input", arguments: ["frame_id": JSON(token), "action": "home"])
        let (_, snapshot) = try await mobile.agentCall(caller, id: phone.id, tool: "veil_device_snapshot", arguments: [:])
        #expect(snapshot.json["untrusted_nodes"]?.array?.count == 1)
        let (_, logs) = try await mobile.agentCall(caller, id: phone.id, tool: "veil_device_logs", arguments: ["max_lines": 1])
        #expect(logs.json["lines"]?.array?.first?.string == "entry")
        var takeover = human
        takeover.operation = .takeover; takeover.frameID = ""
        try await mobile.perform(takeover)
        let fresh = try await mobile.preview(other)
        #expect(fresh.controller && fresh.agentThreadID.isEmpty && fresh.frameID != second.frameID)
        #expect(try await mobile.preview(watch).controller)
        #expect(await mobile.accessible(caller).isEmpty)
        await #expect(throws: DomainError(VPErrorCode.notAuthorized)) { try await mobile.perform(human) }
        #expect(try !fixture.commands().contains("-t 9 "))
        await mobile.reap(stop: true)
    }
}
