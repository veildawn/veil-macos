import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct WorkFooterTests {
    @Test func elapsedClock() {
        #expect(BottomLiveStatusView.elapsed(0) == "00:00")
        #expect(BottomLiveStatusView.elapsed(605) == "10:05")
        #expect(BottomLiveStatusView.elapsed(3601) == "1:00:01")
    }

    @Test(arguments: [false, true])
    func incrementalStepsMatchRebuild(chat: Bool) throws {
        let thought = VPItem.with {
            $0.id = "thought"; $0.turnID = "turn"; $0.ordinal = 1
            $0.kind = .reasoning; $0.status = .inProgress; $0.text = "Inspecting the layout"
        }
        var command = VPItem.with {
            $0.id = "command"; $0.turnID = "turn"; $0.ordinal = 2
            $0.kind = .command; $0.status = .inProgress
        }
        let rules: ChatTimelineRules? = chat ? .init() : nil
        var timeline = TimelinePresentation([thought], activeTurnID: "turn", chat: rules)
        #expect(timeline.runningActivity(in: "turn")?.status == .thinking(thought))
        for status in [VPItemStatus.inProgress, .completed] {
            command.status = status
            let fresh = TimelinePresentation([thought, command], activeTurnID: "turn", chat: rules)
            let changed = timeline.patchRows(.with { $0.items = [command] },
                                             items: [command.id: command], order: [thought.id, command.id])
            if changed == nil {
                #expect(chat && status == .inProgress)
                timeline = fresh
            }
            #expect(timeline.runningActivity(in: "turn")?.status == fresh.runningActivity(in: "turn")?.status)
            if status == .inProgress {
                #expect(timeline.runningActivity(in: "turn")?.status == .runningCommands(1))
            } else {
                #expect(timeline.runningActivity(in: "turn") == nil)
                #expect(timeline.processingStatus(in: "turn") == .reviewing(.commands))
            }
        }
    }

    @Test func statusChangesKeepOrbAndFrame() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        func view(_ status: BottomLiveStatus, interactive: Bool) -> some View {
            BottomLiveStatusView(status, startedAtMs: 1, action: interactive ? {} : nil)
                .frame(width: 480, height: 100, alignment: .topLeading)
        }
        let host = NSHostingView(rootView: view(.queued, interactive: false))
        window.contentView = host
        window.orderBack(nil)
        func orbs(_ root: NSView) -> [OrbLayerView] {
            if let orb = root as? OrbLayerView { return [orb] }
            return root.subviews.flatMap { orbs($0) }
        }
        host.layoutSubtreeIfNeeded()
        let original = try #require(orbs(host).first)
        let frame = original.convert(original.bounds, to: host)
        #expect(frame.width > 0)
        let states: [BottomLiveStatus] = [
            .preparing, .startingAgent(driver: "example"), .reviewing(.request),
            .thinking(.init()), .runningCommands(2), .tool("Reading"), .processing,
            .waitingSubagents(count: 2), .compacting, .retrying(.init(), offline: true),
            .retrying(.init(), offline: false), .reviewing(.commands)
        ]
        for (i, state) in states.enumerated() {
            host.rootView = view(state, interactive: i % 2 == 1)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            let current = orbs(host)
            #expect(current.count == 1)
            #expect(current.first === original)
            #expect(original.convert(original.bounds, to: host) == frame)
        }
        host.rootView = view(.offline, interactive: false)
        host.layoutSubtreeIfNeeded()
        #expect(orbs(host).isEmpty)
    }
}
