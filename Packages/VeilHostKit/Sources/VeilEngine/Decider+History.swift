import Foundation
import VeilProtocol

/// Persisted in the thread projection in the same transaction as the imported items.
/// The source count and the local ordinal can differ for imports made by older builds.
package struct HistoryLink: Codable, Equatable, Sendable {
    package var source: HistorySource
    package var sessionID: String
    package var projectPath: String
    package var title: String
    package var count: Int
    package var digest: String
    /// Absent on text-only links created before typed history import.
    package var contentVersion: Int?
    package var detached = false

    package init(source: HistorySource, sessionID: String, projectPath: String, title: String, count: Int, digest: String) {
        self.source = source
        self.sessionID = sessionID
        self.projectPath = projectPath
        self.title = title
        self.count = count
        self.digest = digest
    }

    package var key: String { source.rawValue + ":" + sessionID }
}

extension ThreadRecord {
    /// A context fork is a new conversation seeded by Veil, independent of
    /// whether a provider can clone a native session.
    public var forkThroughOrdinal: UInt64 {
        guard chat == nil, pipeline == nil, delegation?.question != true,
              nextItemOrdinal > 1, queuedTurnIDs.isEmpty,
              (forkedUpToOrdinal ?? 0) > 0 || (importedThroughOrdinal ?? 0) > 0
                || (nextTurnOrdinal - 1 > (clearedForkThroughTurn ?? 0) && (lastTurnID != nil || activeTurnID != nil)) else { return 0 }
        return nextItemOrdinal - 1
    }

    package var historyBusy: Bool {
        activeTurnID != nil || settlingTurnID != nil || !queuedTurnIDs.isEmpty || pendingRequestCount > 0
    }

    package var continuedLocally: Bool {
        nextTurnOrdinal != 1 || lastTurnID != nil || activeSessionID != nil ||
            importedThroughOrdinal != nextItemOrdinal - 1
    }
}

/// The host prepares a snapshot, the command processor checks it again under
/// serialization. A turn may have started after the picker was opened.
public struct HistoryMutation: Sendable {
    struct Version: Sendable {
        let id: ThreadID
        let historyLink: HistoryLink?
        let importedThroughOrdinal: UInt64?
        let nextItemOrdinal: UInt64
    }

    let previous: Version?
    let create: NewThread?
    let link: HistoryLink
    let messages: [ImportedMessage]
    package struct Repair: Sendable {
        let item: ItemRecord
        let message: ImportedMessage

        package init(item: ItemRecord, message: ImportedMessage) {
            self.item = item
            self.message = message
        }
    }
    let repairs: [Repair]

    package init(previous: ThreadRecord?, create: NewThread?, link: HistoryLink, messages: [ImportedMessage],
                 repairs: [Repair] = []) {
        self.previous = previous.map {
            Version(id: $0.id, historyLink: $0.historyLink, importedThroughOrdinal: $0.importedThroughOrdinal,
                    nextItemOrdinal: $0.nextItemOrdinal)
        }
        self.create = create
        self.link = link
        self.messages = messages
        self.repairs = repairs
    }
}

extension DecisionContext {
    mutating func syncHistory(_ change: HistoryMutation) throws {
        guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
        guard change.messages.count <= 60_000, !change.link.detached else { throw DomainError(VPErrorCode.invalidArgument) }
        guard !state.threads.values.contains(where: {
            $0.id != change.previous?.id && $0.historyLink?.detached == false && $0.historyLink?.key == change.link.key
        }) else { throw DomainError(VPErrorCode.commandConflict) }

        if let previous = change.previous {
            var current = try thread(previous.id)
            guard current.lifecycle == .active, !current.historyBusy else { throw DomainError(VPErrorCode.threadBusy) }
            guard current.historyLink == previous.historyLink, current.historyLink?.detached != true,
                  current.importedThroughOrdinal != nil, current.importedThroughOrdinal == previous.importedThroughOrdinal,
                  current.nextItemOrdinal == previous.nextItemOrdinal else { throw DomainError(VPErrorCode.commandConflict) }
            if change.create != nil {
                guard current.historyLink != nil else { throw DomainError(VPErrorCode.commandConflict) }
                current.historyLink?.detached = true
                put(current, bump: false)
            } else {
                guard !current.continuedLocally else { throw DomainError(VPErrorCode.commandConflict) }
            }
        }

        var destination: ThreadRecord
        if let spec = change.create {
            guard spec.delegation == nil, spec.initialMessage == nil, spec.importedHistory.isEmpty,
                  spec.forkedFromThreadID == nil || (spec.forkedFromThreadID == change.previous?.id &&
                    spec.forkedUpToOrdinal == change.previous?.importedThroughOrdinal) else {
                throw DomainError(VPErrorCode.invalidArgument)
            }
            try createThread(spec)
            guard case let .thread(id, _) = result else { throw DomainError(VPErrorCode.hostInternal) }
            destination = try thread(id)
            destination.userRenamed = false
        } else if let previous = change.previous {
            destination = try thread(previous.id)
            if !destination.userRenamed { destination.title = Self.cleanTitle(change.link.title) }
        } else {
            throw DomainError(VPErrorCode.invalidArgument)
        }

        for repair in change.repairs {
            var item = repair.item
            guard change.create == nil, destination.forkedFromThreadID == nil,
                  item.threadID == destination.id, item.turnID == nil, item.status == .completed,
                  item.ordinal <= (destination.importedThroughOrdinal ?? 0),
                  item.kind == .userMessage || item.kind == .assistantMessage else {
                throw DomainError(VPErrorCode.commandConflict)
            }
            item.updatedAt = now
            writeImported(repair.message, item: &item)
        }
        destination.historyLink = change.link
        destination.importedThroughOrdinal = destination.nextItemOrdinal - 1 + UInt64(change.messages.count)
        put(destination)
        for message in change.messages { appendImported(message, to: destination.id) }
        // Import order must not replace the original order in the recent threads list.
        if change.create != nil {
            let dates = change.messages.compactMap(\.recordedAt).filter { $0 <= now }
            if let start = dates.min(), let end = dates.max() {
                var imported = try thread(destination.id)
                imported.createdAt = start
                imported.updatedAt = end
                put(imported, bump: false)
                bumped.remove(imported.id)
            }
        }
        result = .thread(destination.id, turn: nil)
    }

    /// Historical activities have no live turn, approval or executable effect.
    mutating func appendImported(_ message: ImportedMessage, to thread: ThreadID) {
        var item = newItem(thread: thread, turn: nil, kind: .assistantMessage, status: .completed)
        writeImported(message, item: &item)
    }

    private mutating func writeImported(_ message: ImportedMessage, item: inout ItemRecord) {
        if let date = message.recordedAt, date <= now {
            item.createdAt = date
            item.updatedAt = date
        }
        item.kind = switch message.speaker {
        case .user: .userMessage
        case .assistant: .assistantMessage
        case .progress: .reasoning
        case .command: .command
        case .tool: .toolCall
        }
        if !message.answers.isEmpty { item.historyAnswers = message.answers }
        if !message.attachments.isEmpty { item.attachments = message.attachments }
        switch message.speaker {
        case .command: item.command = CommandDetails(command: message.text)
        case let .tool(name): item.toolCall = ToolCallDetails(tool: name, argumentsSummary: message.text)
        case .user, .assistant, .progress: replaceText(&item, message.text)
        }
        put(item)
    }
}
