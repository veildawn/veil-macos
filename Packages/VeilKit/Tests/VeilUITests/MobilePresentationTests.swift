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

    @Test func commandIndicatorTracksTheSameItemWithoutReopeningOrReplayingOldActivity() throws {
        let now = Date(timeIntervalSince1970: 100)
        var item = command("xcrun simctl launch booted com.example.app")
        item.id = "launch"
        let presentation = try #require(activity([item]))
        #expect(presentation.commandPhase(for: item, now: now) == .running)
        var other = item
        other.threadID = "other"
        #expect(presentation.commandPhase(for: other, now: now) == nil)
        other = item
        other.id = "another-launch"
        #expect(presentation.commandPhase(for: other, now: now) == nil)

        item.status = .completed
        item.updatedAtMs = 100_000
        #expect(activity([item], previous: presentation) == presentation)
        #expect(presentation.commandPhase(for: item, now: now) == .recent(until: now.addingTimeInterval(3)))
        #expect(presentation.commandPhase(for: item, now: now.addingTimeInterval(3)) == nil)
        for status in [VPItemStatus.failed, .declined, .interrupted] {
            item.status = status
            #expect(presentation.commandPhase(for: item, now: now) == nil)
        }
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

    @Test func settingQueriesDoNotOpenOrReplaceTheViewer() throws {
        let launch = try #require(activity([command("simctl launch 'iPhone 17' app")]))
        for query in ["ui booted content_size", "ui booted appearance", "ui booted increase_contrast",
                      "status_bar booted list"] {
            let read = command("xcrun simctl \(query); grep -n Button Home.swift", ordinal: 56)
            #expect(activity([read]) == nil)
            #expect(activity([read], previous: launch) == launch)
        }
        let change = command("xcrun simctl ui booted appearance dark", ordinal: 57)
        #expect(activity([change], previous: launch)?.query.selector == .simulator("booted"))
    }

    @Test func eachTestRunCanRevealTheSameDeviceOnce() throws {
        let id = UUID().uuidString
        let setup = try #require(activity([command("xcrun simctl install \(id) App.app")]))
        var tracker = MobilePresentationTracker()
        tracker.didPresent(setup)
        let screenshot = try #require(activity([command("xcrun simctl io \(id) screenshot -", ordinal: 2)]))
        #expect(!tracker.shouldPresent(screenshot))

        var test = command("""
            export HOME=/tmp
            xcodebuild test -scheme Demo \\
              -destination 'platform=iOS Simulator,id=\(id)' > test.log 2>&1
            grep 'Test Case' test.log
            """, ordinal: 82)
        let run = try #require(activity([test], previous: setup))
        #expect(run.query == setup.query)
        #expect(tracker.shouldPresent(run))
        tracker.didPresent(run)
        test.status = .completed
        let replay = try #require(activity([test]))
        #expect(!tracker.shouldPresent(replay))

        let retry = command("DEST=id=\(id); xcodebuild test-without-building -destination \"$DEST\"; xcrun simctl io \(id) screenshot -", ordinal: 89)
        let rerun = try #require(activity([retry], previous: run))
        #expect(tracker.shouldPresent(rerun))
        tracker.didPresent(rerun)
        #expect(!tracker.shouldPresent(run))
        #expect(!tracker.shouldPresent(rerun))
    }

    @Test func dismissalStopsPendingAndFuturePresentationsOnlyForThisThreadAndTurn() throws {
        var tracker = MobilePresentationTracker()
        var test = command("xcodebuild test -destination 'platform=iOS Simulator,name=iPhone 17'")
        let pending = try #require(activity([test]))
        #expect(tracker.shouldPresent(pending))
        tracker.dismiss(threadID: "thread", turnID: "turn")
        #expect(!tracker.shouldPresent(pending))
        test.ordinal = 2
        let retry = try #require(activity([test]))
        #expect(!tracker.shouldPresent(retry))
        let otherDevice = try #require(activity([command("simctl launch 'iPhone 18' app", ordinal: 3)]))
        #expect(!tracker.shouldPresent(otherDevice))
        test.threadID = "other"
        let other = try #require(MobilePresentation.latest(in: [test], threadID: "other", activeTurnID: "turn"))
        #expect(tracker.shouldPresent(other))
        test.threadID = "thread"
        test.turnID = "next"
        let next = try #require(MobilePresentation.latest(in: [test], threadID: "thread", activeTurnID: "next"))
        #expect(tracker.shouldPresent(next))
        tracker.discard(["thread"])
        #expect(tracker.shouldPresent(retry))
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
        #expect(activity([item])?.commandPhase(for: item) == nil)
        #expect(activity([item])?.query == VPMobileTargetQuery.with { $0.sharedID = "target"; $0.threadID = "thread" })
        item.toolCall.tool = "veil_device_list"
        #expect(activity([item]) == nil)
        item.toolCall.tool = "veil_device_logs"
        #expect(activity([item]) == nil)
        item.toolCall.tool = "veil_device_mac_capture_status"
        #expect(activity([item]) == nil)
    }
}
