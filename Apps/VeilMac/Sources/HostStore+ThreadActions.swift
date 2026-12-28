import Foundation
import SwiftProtobuf
import VeilClientRuntime
import VeilProtocol
import VeilUI

// MARK: Source Control, Fork and Rollback (WS-05, THR-07)
extension HostStore {
    func loadClosedThreads() async -> [VPThreadSummary] {
        var combined: [VPThreadSummary] = []
        for group in [VPThreadGroup.done, .later, .archived] {
            if let response: VPThreadListResponse = try? await request(.threadList, VPThreadListRequest.with {
                $0.group = group
                $0.limit = 50
            }) {
                combined.append(contentsOf: response.threads)
            }
        }
        var seen: Set<String> = []
        return TeamPlan.ordinary(combined)
            .filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
            .sorted { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
    }

    // MARK: Source Control (WS-05)

    func gitStatus(thread: String, includePR: Bool = true) async -> VPGitStatusResponse? {
        try? await request(.gitStatus, VPGitStatusRequest.with {
            $0.threadID = thread
            $0.includePr = includePR
        })
    }

    func gitCommit(thread: String, message: String, stageAll: Bool, allowHooks: Bool = false) async -> VPGitCommitResponse? {
        await call(.gitCommit, VPGitCommitRequest.with {
            $0.threadID = thread
            $0.message = message
            $0.stageAll = stageAll
            $0.allowHooks = allowHooks
        })
    }

    func gitPush(thread: String, setUpstream: Bool, allowHooks: Bool = false) async -> VPGitPushResponse? {
        await call(.gitPush, VPGitPushRequest.with {
            $0.threadID = thread
            $0.setUpstream = setUpstream
            $0.allowHooks = allowHooks
        })
    }

    func gitCreatePR(thread: String, title: String, body: String, base: String, draft: Bool, allowHooks: Bool = false) async -> VPGitPRCreateResponse? {
        await call(.gitPRCreate, VPGitPRCreateRequest.with {
            $0.threadID = thread
            $0.title = title
            $0.body = body
            $0.base = base
            $0.draft = draft
            $0.allowHooks = allowHooks
        })
    }

    // MARK: Fork & Rollback (THR-07)

    func canFork(_ thread: VPThreadSummary, item: VPItem? = nil, turn: VPTurn? = nil) -> Bool {
        ThreadForkPolicy.canFork(thread, provider: shell.providers[thread.selection.instanceID],
                                 connected: connection == .connected, item: item, turn: turn)
    }

    func forkThread(sourceThreadID: String, upToOrdinal: UInt64 = 0, title: String = "",
                    workspaceMode: VPWorkspaceMode = .unspecified) async -> String? {
        guard connection == .connected else { return nil }
        let response: VPThreadCreateResponse? = await call(.threadFork, VPThreadForkRequest.with {
            $0.sourceThreadID = sourceThreadID
            $0.upToOrdinal = upToOrdinal
            $0.title = title
            $0.workspaceMode = workspaceMode
        })
        return response?.threadID
    }

    func rollbackThread(threadID: String, targetTurnID: String, restoreFiles: Bool) async -> VPThreadRollbackResponse? {
        await call(.threadRollback, VPThreadRollbackRequest.with {
            $0.threadID = threadID
            $0.targetTurnID = targetTurnID
            $0.restoreFiles = restoreFiles
        })
    }
}
