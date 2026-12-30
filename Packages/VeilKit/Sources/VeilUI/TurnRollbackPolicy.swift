import VeilProtocol

public enum TurnRollbackPolicy {
    /// These failures happen before the agent receives the turn, so retry it directly.
    public static func isWorkspacePreflightFailure(_ turn: VPTurn) -> Bool {
        guard turn.status == .failed, turn.hasError else { return false }
        return [VPErrorCode.workspaceFolderDenied, VPErrorCode.workspaceFolderTimeout,
                VPErrorCode.workspaceFolderUnavailable, VPErrorCode.projectPathNotFound].contains(turn.error.code)
    }

    /// Only the last unsuccessful prompt can be reused without rewinding
    /// history. A partial reply, tool execution or a second input changes that.
    public static func canRestoreDraft(
        itemID: String, turnID: String, threadID: String,
        turns: [String: VPTurn], items: some Sequence<VPItem>
    ) -> Bool {
        guard !turnID.isEmpty, !itemID.isEmpty, let turn = turns[turnID],
              turn.threadID == threadID, !turn.rolledBack,
              [.failed, .interrupted, .limited].contains(turn.status),
              turn.changeStats.files == 0,
              turn.inputItemID == itemID,
              !turns.values.contains(where: { $0.threadID == threadID && $0.ordinal > turn.ordinal }) else { return false }
        var foundInput = false
        for item in items where item.turnID == turnID {
            switch item.kind {
            case .userMessage:
                guard item.id == itemID, item.status != .interrupted else { return false }
                foundInput = true
            case .notice, .error, .agentSwitch: continue
            case .assistantMessage, .reasoning:
                if !item.text.isEmpty || item.textTruncated || !item.attachments.isEmpty { return false }
            default: return false
            }
        }
        return foundInput
    }

    public static func canRollback(
        turnID: String,
        threadID: String? = nil,
        activeSessionID: String,
        rollbackBlockedThrough: UInt32 = 0,
        threadSelection: VPModelSelection?,
        currentProvider: VPProviderInstance?,
        providers: [String: VPProviderInstance],
        turns: [String: VPTurn],
        sessionBoundaryTurnOrdinals: Set<UInt32> = [],
        sessionBoundaryTurnIDs: Set<String>? = nil,
        isBusy: Bool
    ) -> Bool {
        guard !turnID.isEmpty, turns[turnID] != nil else { return false }
        return eligibleTurnIDs(threadID: threadID, activeSessionID: activeSessionID,
                               rollbackBlockedThrough: rollbackBlockedThrough, threadSelection: threadSelection,
                               currentProvider: currentProvider, providers: providers, turns: turns,
                               sessionBoundaryTurnOrdinals: sessionBoundaryTurnOrdinals,
                               sessionBoundaryTurnIDs: sessionBoundaryTurnIDs, isBusy: isBusy).contains(turnID)
    }

    /// Compute once for all visible actions. A later incompatible turn blocks
    /// earlier targets in the same thread, but never the boundary turn itself.
    public static func eligibleTurnIDs(
        threadID: String? = nil,
        activeSessionID: String,
        rollbackBlockedThrough: UInt32 = 0,
        threadSelection: VPModelSelection?,
        currentProvider: VPProviderInstance?,
        providers: [String: VPProviderInstance],
        turns: [String: VPTurn],
        sessionBoundaryTurnOrdinals: Set<UInt32> = [],
        sessionBoundaryTurnIDs: Set<String>? = nil,
        isBusy: Bool
    ) -> Set<String> {
        guard !isBusy, !activeSessionID.isEmpty, let currentProvider,
              currentProvider.capabilities.rollback else { return [] }
        let selected = threadSelection?.instanceID ?? ""
        let instance = selected.isEmpty ? currentProvider.id : selected
        let supportsRollback = providers[instance]?.capabilities.rollback ?? currentProvider.capabilities.rollback
        let driver = currentProvider.driver
        var latestBoundary: [String: UInt32] = [:]
        var candidates = Set<String>()
        for (id, turn) in turns {
            guard turn.ordinal > rollbackBlockedThrough, turn.startedAtMs > 0,
                  !turn.rolledBack, !turn.rollbackSessionID.isEmpty else { continue }
            if let threadID, !threadID.isEmpty, !turn.threadID.isEmpty, turn.threadID != threadID { continue }
            let source = turn.selection.instanceID
            let compatible = turn.rollbackSessionID == activeSessionID && (source.isEmpty
                ? !turn.driver.isEmpty && turn.driver == driver
                : source == instance && supportsRollback)
            let boundary = sessionBoundaryTurnIDs?.contains(turn.id) ?? sessionBoundaryTurnOrdinals.contains(turn.ordinal)
            if !compatible || boundary {
                latestBoundary[turn.threadID] = max(latestBoundary[turn.threadID] ?? 0, turn.ordinal)
            }
            guard compatible, !id.isEmpty, [.completed, .interrupted, .failed, .limited].contains(turn.status),
                  !isWorkspacePreflightFailure(turn) else { continue }
            candidates.insert(id)
        }
        guard !latestBoundary.isEmpty else { return candidates }
        return candidates.filter { id in
            guard let turn = turns[id] else { return false }
            return turn.ordinal >= (latestBoundary[turn.threadID] ?? 0)
        }
    }
}
