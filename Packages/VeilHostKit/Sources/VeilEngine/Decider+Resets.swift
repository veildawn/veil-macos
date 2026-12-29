import Foundation
import VeilProtocol

extension EngineState {
    // The last turn is already terminal when the provider reports a limit.
    // A queued follow-up must not make the thread runnable or hide the reset switch.
    func waitsForReset(_ thread: ThreadRecord) -> Bool {
        guard thread.activeTurnID == nil, thread.delegation == nil, thread.pipeline == nil,
              let last = thread.lastTurnID.flatMap({ turns[$0] }), last.status == .limited, last.rolledBack != true,
              last.isRouted || last.selection.instance == thread.selection.instance else { return false }
        return !hasQueuedResume(thread)
    }

    func hasQueuedResume(_ thread: ThreadRecord) -> Bool {
        guard let first = thread.queuedTurnIDs.first, let input = turns[first]?.inputItemIDs.first else { return false }
        return items[input]?.notice?.code == "turn.resumed"
    }

    fileprivate func resetResumeDue(_ thread: ThreadRecord, at date: Date) -> Bool {
        guard thread.status == .limited, let target = thread.resumeAfterResetAt, target <= date,
              thread.lifecycle != .done, thread.lifecycle != .archived,
              thread.activeTurnID == nil, thread.settlingTurnID == nil else { return false }
        guard let last = thread.lastTurnID.flatMap({ turns[$0] }) else { return false }
        let selection = last.isRouted ? last.selection : thread.selection
        return instances[selection.instance]?.state.isRunnable == true
    }

    public func resetResumesDue(at date: Date) -> Bool {
        threads.values.contains { resetResumeDue($0, at: date) }
    }
}

extension DecisionContext {
    func resetTarget(_ thread: ThreadRecord) -> Date {
        thread.limitResetAt ?? now.addingTimeInterval(300)
    }

    /// PRV-09: toggle automatic resumption when a rate-limit window resets.
    mutating func setResumeAfterReset(_ id: ThreadID, enabled: Bool) throws {
        var row = try thread(id)
        if !enabled {
            guard row.resumeAfterResetAt != nil else { return }
            row.resumeAfterResetAt = nil
            put(row)
            return
        }
        guard row.status == .limited, row.delegation == nil, row.pipeline == nil else {
            throw DomainError(VPErrorCode.threadCannotRun)
        }
        let target = resetTarget(row)
        row.resumeAfterResetAt = target
        put(row)
        if target <= now {
            triggerDueResetResumes()
        }
    }

    mutating func triggerDueResetResumes() {
        let dueIDs = state.threads.values
            .filter { state.resetResumeDue($0, at: now) }
            .map(\.id)
            .sorted()

        for id in dueIDs {
            guard let row = state.threads[id] else { continue }
            let previous = row.lastTurnID.flatMap { state.turns[$0] }
            var message = MessageInput(
                text: "The usage rate limit has reset. Continue the interrupted task from where it stopped without repeating completed work."
            )
            message.notice = NoticeRecord(code: "turn.resumed")
            if previous?.isRouted == true { message.role = previous?.role }
            let route = (previous?.isRouted == true && previous?.role == nil) ? previous?.selection : nil
            do {
                _ = try send(id, message, delivery: .queue, route: route, resumeAfterReset: true)
                if var current = state.threads[id] {
                    current.resumeAfterResetAt = nil
                    put(current)
                }
            } catch {
                // Keep the queue held and back off so the 1s host timer does not spin on failure.
                if var current = state.threads[id] {
                    current.resumeAfterResetAt = now.addingTimeInterval(60)
                    put(current)
                }
            }
        }
    }
}
