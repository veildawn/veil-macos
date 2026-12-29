import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite("Project history picker")
struct HistoryImportSelectionTests {
    private func item(_ source: HistorySource, _ id: Int, _ path: String) -> VPImportedSessionCandidate {
        .with {
            $0.sessionID = "\(source.rawValue):\(id)"
            $0.source = source.rawValue
            $0.projectPath = path
            $0.title = "Session \(id)"
            $0.preview = [.with { $0.text = "excerpt \(id)" }]
        }
    }

    @Test func projectAndSourceFilteringKeepAnIndependentQueue() {
        let sessions = HistorySource.allCases.map { item($0, 1, "/home/demo") }
        let other = item(.claudeDesktop, 2, "/work/demo")
        var picker = HistoryImportSelection()
        picker.load(sessions + [other])
        #expect(picker.projects.map(\.path) == ["/home/demo", "/work/demo"])
        picker.browse(.project("/home/demo"))
        #expect(picker.providers == [.provider("codex"), .provider("trae"), .provider("claude"), .provider("pi"), .provider("antigravity"), .provider("devin")])
        #expect(picker.filter == .provider("codex"))
        for filter in picker.providers {
            picker.filter = filter
            #expect(!picker.visible.isEmpty)
            #expect(picker.visible.allSatisfy { HistoryImportSelection.Filter($0) == filter })
            picker.toggle(Set(picker.visible.map(\.sessionID)))
        }
        #expect(picker.selected.count == sessions.count)
        picker.browse(.project("/work/demo"))
        #expect(picker.visible == [other])
        picker.toggle([other.sessionID])
        picker.browse(.selected)
        #expect(picker.filter == .all)
        #expect(picker.queued.count == sessions.count + 1)
        picker.query = "excerpt 2"
        #expect(picker.visible == [other])
        picker.toggle([other.sessionID])
        #expect(picker.queued.count == sessions.count)
        #expect(picker.visible.isEmpty)
        picker.browse(.all)
        picker.filter = .all
        #expect(picker.visible.count == sessions.count + 1)
        #expect(!other.canImport(using: ["codex"]))
    }

    @Test func defaultsToFirstAvailableProviderAndKeepsExplicitChoicesOnRescan() {
        let cli = item(.antigravityCLI, 1, "/project")
        let desktop = item(.antigravityDesktop, 2, "/project")
        let devin = item(.devinDesktop, 3, "/project")
        var picker = HistoryImportSelection()
        picker.load([])
        picker.load([devin, cli, desktop])
        #expect(picker.visible == [cli, desktop])
        picker.filter = .provider("devin")
        picker.load([cli, devin])
        #expect(picker.visible == [devin])
        picker.load([cli])
        #expect(picker.filter == .provider("antigravity"))
        picker.filter = .all
        picker.load([devin, cli])
        #expect(picker.visible == [devin, cli])
    }

    @Test func batchConfirmationAndRescanNeverRequeueCompletedSessions() {
        let items = (1...45).map { item(.codexCLI, $0, "/project") }
        var picker = HistoryImportSelection()
        picker.load(items)
        picker.browse(.project("/project"))
        picker.toggle(Set(items.map(\.sessionID)))
        picker.didImport(picker.queued.prefix(HistorySource.batchSize).map(\.sessionID))
        #expect(picker.queued.count == 25)
        picker.didImport(picker.queued.prefix(3).map(\.sessionID))
        picker.load(Array(items.dropLast()))
        #expect(picker.queued == Array(items[23..<44]))
        picker.didImport(picker.queued.map(\.sessionID))
        #expect(picker.scope == .project("/project"))
        #expect(picker.selected.isEmpty)
        picker.load(items)
        #expect(picker.sessions == items)
        #expect(picker.selected.isEmpty)
    }

    @Test func onlyFreshAndSafeUpdatesEnterTheQueue() {
        var picker = HistoryImportSelection()
        let states: [VPHistoryImportState] = [.fresh, .update, .current, .local, .conflict, .rewritten, .missing,
                                              .ambiguous, .incomplete, .paused, .busy, .legacy]
        var items = states.enumerated().map { index, state in
            var row = item(.codexDesktop, index, "/project")
            row.state = state
            return row
        }
        picker.load(items)
        picker.toggle(Set(items.map(\.sessionID)))
        #expect(picker.queued == Array(items.prefix(2)))
        #expect(!items[0].canImport(using: []))
        #expect(items[1].canImport(using: []))
        picker.status = .review
        #expect(picker.visible.count == 6)
        items[1].state = .conflict
        picker.load(items)
        #expect(picker.queued == [items[0]])
    }
}
