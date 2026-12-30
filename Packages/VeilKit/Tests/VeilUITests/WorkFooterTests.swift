import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct WorkFooterTests {
    @Test func workingHeaderTracksElapsedTime() {
        let header = WorkingHeaderRowView(startedAtMs: 1000)
        let now = Date(timeIntervalSince1970: 67)
        let elapsed = VeilLabels.duration(milliseconds: 66_000)
        #expect(header.title(at: now) == VeilLabels.string("turn.working \(elapsed)"))
        #expect(WorkingHeaderRowView(startedAtMs: 0).title(at: now) == VeilLabels.string("turn.working.plain"))
    }

    @Test func waitingLeadShowsOutstandingDelegationsInsteadOfAnInternalQueue() {
        let timeline = TimelinePresentation()
        var lead = VPThreadSummary.with { $0.workMode = .orchestrated; $0.pendingDelegations = 3; $0.status = .idle }
        func footer(waiting: Bool = false) -> BottomLiveStatus? {
            timeline.workFooter(thread: lead, turn: nil, workspaceRoot: nil, awaitingUser: waiting,
                                offline: false, activeSubagentCount: 0)?.status
        }
        #expect(footer() == .waitingSubagents(count: 3))
        lead.status = .queued
        lead.pendingDelegations = 2
        #expect(footer() == .waitingSubagents(count: 2))
        #expect(footer(waiting: true) == nil)
        lead.pendingDelegations = 0
        #expect(footer() == .queued)
        lead.pendingDelegations = 1
        lead.workMode = .direct
        #expect(footer() == .queued)
    }

    @Test func footerPersistsAcrossReplyAndTurnGaps() {
        let turn = VPTurn.with { $0.id = "turn" }
        let reply = VPItem.with {
            $0.id = "reply"; $0.turnID = turn.id; $0.kind = .assistantMessage
            $0.status = .inProgress; $0.text = "Checking the layout"
        }
        let timeline = TimelinePresentation([reply], activeTurnID: turn.id)
        #expect(timeline.streamingReplyTurns.contains(turn.id))
        func status(_ threadStatus: VPThreadStatus, _ active: VPTurn?, waiting: Bool = false) -> BottomLiveStatus? {
            timeline.workFooter(thread: .with { $0.status = threadStatus }, turn: active, workspaceRoot: nil,
                                awaitingUser: waiting, offline: false, activeSubagentCount: 0)?.status
        }
        #expect(status(.running, nil) == .processing)
        #expect(status(.running, turn) == .processing)
        #expect(status(.waitingAnswer, turn, waiting: true) == nil)
        #expect(status(.idle, nil) == nil)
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
        #expect(timeline.runningActivity(in: "turn") == .thinking(thought))
        for status in [VPItemStatus.inProgress, .completed] {
            command.status = status
            let fresh = TimelinePresentation([thought, command], activeTurnID: "turn", chat: rules)
            let changed = timeline.patchRows(.with { $0.items = [command] },
                                             items: [command.id: command], order: [thought.id, command.id])
            if changed == nil {
                #expect(chat && status == .inProgress)
                timeline = fresh
            }
            #expect(timeline.runningActivity(in: "turn") == fresh.runningActivity(in: "turn"))
            if status == .inProgress {
                #expect(timeline.runningActivity(in: "turn") == .runningCommands(1))
            } else {
                #expect(timeline.runningActivity(in: "turn") == nil)
                #expect(timeline.processingStatus(in: "turn") == .reviewing(.commands))
            }
        }
    }

    @Test func runningRowsIdentifyTheirContentsWithoutReportingCompletion() {
        let thought = VPItem.with { $0.kind = .reasoning; $0.status = .completed }
        let command = VPItem.with {
            $0.kind = .command; $0.status = .inProgress; $0.command.command = "swift build"
        }
        let read = VPItem.with {
            $0.kind = .toolCall; $0.status = .inProgress; $0.toolCall.tool = "Read"
            $0.toolCall.argumentsSummary = #"{"path":"/repo/Example.swift"}"#
        }
        var search = VPItem.with {
            $0.kind = .webSearch; $0.status = .inProgress; $0.text = "SwiftUI"
        }
        func title(_ items: [VPItem]) -> String? {
            ActivityGroupView.activeGroupTitle(ActivityGroup(items: items), workspaceRoot: "/repo")
        }
        #expect(title([thought, command]) == VeilLabels.string("activity.command.build"))
        #expect(title([read]) == "Example.swift")
        #expect(title([search]) == "SwiftUI")
        #expect(title([thought, read, command]) == VeilLabels.string("activity.step_total \(2)"))
        let edit = VPItem.with { $0.kind = .fileChange; $0.status = .inProgress }
        #expect(title([edit]) == nil)
        #expect(title([read, edit]) == VeilLabels.string("activity.step_total \(2)"))
        search.status = .completed
        #expect(title([search]) == nil)
    }

    @Test func editWaitsForAPathBeforeShowingDetails() throws {
        _ = NSApplication.shared
        var edit = VPItem.with {
            $0.id = "edit"; $0.turnID = "turn"; $0.kind = .fileChange; $0.status = .inProgress
        }
        let timeline = TimelinePresentation([edit], activeTurnID: edit.turnID)
        let row = try #require(timeline.rows.first)
        func height(footer: Bool = true, expanded: Bool = true, approving: Bool = false) -> CGFloat {
            let view = TimelineRowView(row.value, turnActive: true, isActivityExpanded: expanded)
                .environment(\.veilFooterActivity, footer)
                .environment(\.timelineApprovalItemIDs, approving ? [edit.id] : [])
                .frame(width: 420)
            return NSHostingView(rootView: view).fittingSize.height
        }
        #expect(timeline.runningActivity(in: edit.turnID) == .tool(VeilLabels.string("activity.running.edit")))
        #expect(height() == 0)
        #expect(height(approving: true) > 0)
        #expect(height(footer: false) > 0)
        #expect(height(footer: false) == height(footer: false, expanded: false))

        func update() throws {
            let delta = VPThreadDelta.with { $0.items = [edit] }
            try #require(timeline.patch(delta, items: [edit.id: edit]))
        }
        edit.fileChanges = [.with { $0.path = "  " }]
        try update()
        #expect(height() == 0)
        edit.fileChanges.append(.with { $0.path = "/repo/Example.swift" })
        try update()
        #expect(height(expanded: false) > 0)
        #expect(height() > height(expanded: false))
        #expect(timeline.runningActivity(in: edit.turnID) == .tool(VeilLabels.string("activity.running.edit \("Example.swift")")))

        edit.fileChanges = []
        edit.status = .failed
        try update()
        #expect(height() > 0)
        #expect(height() == height(expanded: false))
    }

    @Test func onlyReadableThoughtsExpandInPlace() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: BottomLiveStatusView(.runningCommands(1)))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let closed = host.fittingSize.height
        func clickLabel() async throws {
            host.layoutSubtreeIfNeeded()
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: CGPoint(x: 40, y: host.bounds.height - 12), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            await Task.yield()
            host.layoutSubtreeIfNeeded()
        }
        var thought = VPItem.with { $0.id = "first"; $0.kind = .reasoning; $0.text = "  \n" }
        for status in [BottomLiveStatus.runningCommands(1), .runningCommands(3), .tool("Reading"), .thinking(thought)] {
            host.rootView = BottomLiveStatusView(status)
            try await clickLabel()
            #expect(host.fittingSize.height == closed)
        }
        thought.text = "Checking the layout"
        host.rootView = BottomLiveStatusView(.thinking(thought))
        try await clickLabel()
        #expect(host.fittingSize.height > closed)
        thought.text += " again"
        host.rootView = BottomLiveStatusView(.thinking(thought))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > closed)
        thought.id = "next"
        host.rootView = BottomLiveStatusView(.thinking(thought))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height == closed)
        try await clickLabel()
        #expect(host.fittingSize.height > closed)
        try await clickLabel()
        #expect(host.fittingSize.height == closed)
    }

    @Test func statusChangesKeepOrbAndFrame() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        func view(_ status: BottomLiveStatus, active: Bool = true) -> some View {
            BottomLiveStatusView(status)
                .environment(\.isThreadPageActive, active)
                .frame(width: 480, height: 100, alignment: .topLeading)
        }
        let host = NSHostingView(rootView: view(.queued))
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
            .thinking(.with { $0.text = "Checking" }), .runningCommands(2), .tool("Reading"), .processing,
            .waitingSubagents(count: 2), .compacting, .retrying(.init(), offline: true),
            .retrying(.init(), offline: false), .reviewing(.commands)
        ]
        for state in states {
            host.rootView = view(state)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            let current = orbs(host)
            #expect(current.count == 1)
            #expect(current.first === original)
            #expect(original.convert(original.bounds, to: host) == frame)
        }
        let preference = original.reduceMotion
        for active in [false, true] {
            host.rootView = view(.processing, active: active)
            host.layoutSubtreeIfNeeded()
            #expect(orbs(host).first === original)
            #expect(original.reduceMotion == (!active || preference))
            #expect(original.convert(original.bounds, to: host) == frame)
        }
        host.rootView = view(.offline)
        host.layoutSubtreeIfNeeded()
        #expect(orbs(host).isEmpty)
    }
}
