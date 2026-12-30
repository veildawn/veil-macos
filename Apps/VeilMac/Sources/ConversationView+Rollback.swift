import AppKit
import SwiftUI
import Observation
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension ThreadPageContent {
    var latestOwnTurn: VPTurn? {
        store.turns.values.lazy.filter { $0.threadID == store.threadID }.max { $0.ordinal < $1.ordinal }
    }

    var canPrepareResend: Bool {
        let draft = host.draft(for: store.threadID)
        guard let current = store.thread ?? thread, !current.settling, !current.status.isActive,
              current.pendingRequests == 0 else { return false }
        return hasComposer && host.connection == .connected && !canStop && !awaitingUser
            && draft.pending == nil && !draft.isSending
            && draft.attachments.allSatisfy(\.isReady)
    }

    func canRollbackTurn(_ turnID: String) -> Bool {
        !preparingRollback && canPrepareResend && rollbackSupported(turnID)
    }

    private func rollbackSupported(_ turnID: String) -> Bool {
        eligibleRollbackTurns().contains(turnID)
    }

    func eligibleRollbackTurns() -> Set<String> {
        guard chat == nil, let current = store.thread ?? thread, current.chatKind == .unspecified,
              let currentProvider = host.shell.providers[current.selection.instanceID], currentProvider.isReady else { return [] }
        return TurnRollbackPolicy.eligibleTurnIDs(
            threadID: store.threadID,
            activeSessionID: current.rollbackSessionID,
            rollbackBlockedThrough: current.rollbackBlockedThrough,
            threadSelection: current.selection,
            currentProvider: currentProvider,
            providers: host.shell.providers,
            turns: store.turns,
            sessionBoundaryTurnOrdinals: store.timeline.sessionBoundaryTurnOrdinals,
            sessionBoundaryTurnIDs: store.timeline.sessionBoundaryTurnIDs,
            isBusy: canStop
        )
    }

    private func canRestoreDraft(itemID: String, turnID: String) -> Bool {
        TurnRollbackPolicy.canRestoreDraft(itemID: itemID, turnID: turnID, threadID: store.threadID,
                                           turns: store.turns, items: store.model.items.values)
    }

    private func isOriginalInput(_ itemID: String, turnID: String) -> Bool {
        !itemID.isEmpty && store.turns[turnID]?.inputItemID == itemID
    }

    func canEditMessage(itemID: String, turnID: String, canRollback: Bool) -> Bool {
        guard chat == nil, (store.thread ?? thread)?.chatKind == .unspecified,
              !preparingRollback, canPrepareResend, isOriginalInput(itemID, turnID: turnID) else { return false }
        return canRollback || canRestoreDraft(itemID: itemID, turnID: turnID)
    }

    func canForkRow(_ row: TimelinePresentation.Row) -> Bool {
        guard chat == nil, row.messageOrdinal != nil, let current = store.thread ?? thread,
              let item = store.model.items[row.id] else { return false }
        return host.canFork(current, item: item, turn: store.turns[row.turnID])
    }

    func retryOptions(_ turnID: String, canRollback: Bool? = nil) -> TurnRetryOptions? {
        guard let current = store.thread ?? thread, let turn = store.turns[turnID],
              let item = store.model.items[turn.inputItemID] else { return nil }
        if current.chatKind != .unspecified {
            guard let chat, chat.members.contains(where: { $0.id == turn.memberID }) else { return nil }
        } else if chat != nil { return nil }
        if current.chatKind == .unspecified, current.roleID.isEmpty, !turn.roleID.isEmpty,
           !OrchestrationRecommendations.selectable(orchestration).contains(where: { $0.id == turn.roleID }) {
            return nil
        }
        return TurnRetryOptions(thread: current, turn: turn, input: item, providers: host.shell.providers,
                                canRollback: canRollback ?? rollbackSupported(turnID),
                                canRestoreDraft: turn.status == .failed && canRestoreDraft(itemID: item.id, turnID: turnID))
    }

    private func hasFileEditsAtOrAfter(turnID: String) -> Bool {
        guard thread?.isGit(project: project) == true,
              let targetTurn = store.turns[turnID],
              (targetTurn.threadID.isEmpty || targetTurn.threadID == store.threadID) else {
            return false
        }
        return store.turns.values.contains {
            ($0.threadID.isEmpty || $0.threadID == store.threadID)
                && $0.ordinal >= targetTurn.ordinal
                && $0.hasChangeStats && $0.changeStats.files > 0
        }
    }

    func requestEditResend(_ item: VPItem) {
        guard item.kind == .userMessage, canEditMessage(itemID: item.id, turnID: item.turnID,
                                                       canRollback: canRollbackTurn(item.turnID)) else { return }
        prepareResend(item, editing: true, route: nil)
    }

    func requestRetryTurn(_ turnID: String, route: VPModelSelection?) {
        guard !preparingRollback, canPrepareResend,
              retryOptions(turnID)?.supports(route) == true,
              let turn = store.turns[turnID], let item = store.model.items[turn.inputItemID] else { return }
        prepareResend(item, editing: false, route: route)
    }

    private func prepareResend(_ item: VPItem, editing: Bool, route: VPModelSelection?) {
        let latestOrdinal = latestOwnTurn?.ordinal
        let rewind = rollbackSupported(item.turnID)
        preparingRollback = true
        Task {
            defer { preparingRollback = false }
            // A failed body request must never turn a preview into a destructive rollback.
            guard let text = await store.ensureFullText(itemID: item.id),
                  canPrepareResend, store.model.items[item.id]?.turnID == item.turnID,
                  isOriginalInput(item.id, turnID: item.turnID),
                  let turn = store.turns[item.turnID], !turn.rolledBack, turn.threadID == store.threadID,
                  latestOrdinal == latestOwnTurn?.ordinal, rewind == rollbackSupported(item.turnID),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !item.attachments.isEmpty
            else { return }
            guard !Task.isCancelled else { return }
            let refs = item.threadRefs.map { id in
                DraftThreadRef(id: id, title: InlineThreadReference.title(host.shell.threads[id]?.title, fallback: item.threadRefTitles[id]))
            }
            var contents = ComposerContents(text: text, attachments: item.attachments, threadRefs: refs)
            let action: PostRollbackAction
            if editing {
                action = .edit(contents)
                if canRestoreDraft(itemID: item.id, turnID: item.turnID) {
                    applyPostRollbackAction(action)
                    return
                }
                guard rewind else { return }
            } else {
                guard let options = retryOptions(turn.id), options.supports(route) else { return }
                contents.route = route ?? options.sameRoute
                if chat == nil, (store.thread ?? thread)?.roleID.isEmpty == true {
                    contents.roleID = turn.roleID
                }
                action = .retry(contents, memberID: chat == nil ? "" : turn.memberID, requestedRoute: route)
                if !options.usesRollback {
                    applyPostRollbackAction(action)
                    return
                }
            }
            let changesFiles = hasFileEditsAtOrAfter(turnID: item.turnID)
            let removesLaterInput = store.timeline.userMessages.contains { $0.turnID == turn.id && $0.id != item.id }
            if changesFiles || latestOrdinal != turn.ordinal || removesLaterInput {
                postRollbackAction = action
                rollbackRestoreFiles = changesFiles
                rollbackTargetTurnID = item.turnID
            } else if await host.rollbackThread(threadID: store.threadID, targetTurnID: item.turnID, restoreFiles: false) != nil {
                applyPostRollbackAction(action)
            }
        }
    }

    private func applyPostRollbackAction(_ action: PostRollbackAction) {
        let draft = host.draft(for: store.threadID)
        switch action {
        case let .edit(contents):
            draft.replacePreservingDraft(contents)
            window.focusComposer()
        case let .retry(contents, memberID, _):
            if let message = draft.beginSend(threadID: store.threadID, delivery: .queue, resending: contents, memberID: memberID) {
                submit(message)
            } else {
                draft.replacePreservingDraft(contents)
            }
        }
    }

    private func canConfirmRollback(_ turnID: String) -> Bool {
        guard canRollbackTurn(turnID) else { return false }
        if case let .retry(contents, _, route) = postRollbackAction {
            guard let options = retryOptions(turnID), options.supports(route),
                  contents.route == (route ?? options.sameRoute) else { return false }
        }
        return true
    }

    var rollbackSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("thread.rollback.title").font(.system(size: 15, weight: .semibold))
            Text("thread.rollback.message").font(.system(size: 13)).foregroundStyle(VeilTheme.secondaryText)
            if thread?.isGit(project: project) == true {
                Toggle("thread.rollback.restore_files", isOn: $rollbackRestoreFiles)
                    .font(.system(size: 13))
            }
            HStack {
                Spacer()
                Button("action.cancel") {
                    postRollbackAction = nil
                    rollbackTargetTurnID = nil
                }
                .buttonStyle(SecondaryCapsuleStyle())
                Button("thread.rollback.confirm", role: .destructive) {
                    guard let turnID = rollbackTargetTurnID, canConfirmRollback(turnID) else { return }
                    preparingRollback = true
                    let restore = rollbackRestoreFiles && (thread?.isGit(project: project) == true)
                    let followUp = postRollbackAction
                    postRollbackAction = nil
                    rollbackTargetTurnID = nil
                    Task {
                        defer { preparingRollback = false }
                        if await host.rollbackThread(threadID: store.threadID, targetTurnID: turnID, restoreFiles: restore) != nil,
                           let followUp {
                            applyPostRollbackAction(followUp)
                        }
                    }
                }
                .buttonStyle(DestructiveCapsuleStyle())
                .disabled(rollbackTargetTurnID.map(canConfirmRollback) != true)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onChange(of: latestOwnTurn?.id) { _, _ in
            // A new turn from another client wasn't part of this confirmation.
            rollbackTargetTurnID = nil
            postRollbackAction = nil
        }
    }

}
