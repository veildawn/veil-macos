import Foundation
import Testing
import VeilProtocol
import VeilUI

struct MobilePresentationTests {
    private func command(_ command: String, ordinal: UInt64 = 1) -> VPItem {
        .with {
            $0.threadID = "thread"; $0.turnID = "turn"; $0.ordinal = ordinal
            $0.kind = .command; $0.status = .inProgress; $0.command.command = command
        }
    }

    private func activity(_ items: [VPItem], previous: MobilePresentation? = nil) -> MobilePresentation? {
        MobilePresentation.latest(in: items, threadID: "thread", activeTurnID: "turn", previous: previous)
    }

    @Test func followsOnlyCurrentTurnAndDoesNotRewindOnLateCompletion() throws {
        var first = command("xcrun simctl boot 'iPhone 17'")
        let second = command("simctl launch 'iPhone 18 Pro' com.example.app", ordinal: 2)
        let latest = try #require(activity([second, first]))
        #expect(latest.query.selector == .simulator("iPhone 18 Pro"))
        first.status = .completed
        #expect(activity([first], previous: latest) == latest)
        #expect(MobilePresentation.latest(in: [second], threadID: "thread", activeTurnID: nil, previous: latest) == nil)
        #expect(MobilePresentation.latest(in: [second], threadID: "thread", activeTurnID: "next", previous: latest) == nil)
        #expect(MobilePresentation.latest(in: [second], threadID: "other", activeTurnID: "turn") == nil)
    }

    @Test func understandsShellWrappersAndTestDestinations() {
        let id = UUID().uuidString
        let wrapped = "/bin/zsh -lc 'SIM=\(id); /usr/bin/xcrun simctl io \"$SIM\" screenshot /tmp/preview.png'"
        #expect(activity([command(wrapped)])?.query.selector == .simulator(id))
        #expect(activity([command("xcodebuild test -destination 'platform=iOS Simulator,id=\(id)'")])?.query.selector == .simulator(id))
        #expect(activity([command("xcodebuild test-without-building -destination id=\(id)")])?.query.selector == .simulator(id))
        #expect(activity([command("SIM=\(id); /usr/bin/env xcrun --sdk iphonesimulator simctl io $SIM screenshot -")])?.query.selector == .simulator(id))
        #expect(activity([command("xcodebuild test -destination 'platform=iOS,id=\(id)'")]) == nil)
        #expect(activity([command("xcrun simctl launch --terminate-running-process booted app")])?.query.selector == .simulator("booted"))
        #expect(activity([command("adb -s emulator-5554 shell input tap 100 200")])?.query.selector == .emulator("emulator-5554"))
        #expect(activity([command("adb exec-out screencap -p")])?.query.selector == .emulator(""))
    }

    @Test func ignoresDiscoveryQuotedExamplesPhysicalSerialsAndFailures() {
        for script in ["xcrun simctl list devices", "adb devices", "echo 'xcrun simctl io booted screenshot'",
                       "adb -s USB123 shell input tap 1 2", "xcrun simctl launch $UNKNOWN app",
                       "xcodebuild build -destination 'platform=iOS Simulator,name=iPhone 17'"] {
            #expect(activity([command(script)]) == nil)
        }
        var failed = command("simctl boot 'iPhone 17'")
        failed.status = .failed
        #expect(activity([failed]) == nil)
    }

    @Test func builtInDeviceCallsUseTheSharedHandleAndThread() {
        var item = command("")
        item.kind = .toolCall
        item.toolCall.tool = "mcp__veil__veil_device_input"
        item.toolCall.argumentsSummary = #"{"id":"target","action":"tap"}"#
        #expect(activity([item])?.query == VPMobileTargetQuery.with { $0.sharedID = "target"; $0.threadID = "thread" })
        item.toolCall.tool = "veil_device_list"
        #expect(activity([item]) == nil)
        item.toolCall.tool = "veil_device_mac_capture_status"
        #expect(activity([item]) == nil)
    }
}
