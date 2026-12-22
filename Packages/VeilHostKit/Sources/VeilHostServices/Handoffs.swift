import Foundation
import VeilEngine

/// Reads what an agent switch must carry (§8.3): the part of the timeline
/// the target has not seen, newest first and bounded, plus the thread's
/// first request for a fresh session.
struct HandoffReader: Sendable {
    let store: EngineStore
    let dataDirectory: DataDirectory
    /// The current names of team members by ID (MA-50): what a member said
    /// earlier reads under the name it has now. Nil keeps the turns' own.
    var memberNames: (@Sendable (Set<String>) async -> [String: String])? = nil
    static let window = 400
    static let maxTextBytes = 8 * 1024

    func material(for effect: StartTurnEffect, _ spec: HandoffSpec) async throws -> Handoff.Material {
        let sourceThread = spec.sourceThreadID ?? effect.threadID
        let (items, hasMore) = try store.handoffItems(in: effect.threadID, for: effect.turnID, spec: spec,
                                                     limit: Self.window, maxTextBytes: Self.maxTextBytes)
        var window = items
        // A single turn can run hundreds of commands. Backfill the conversation
        // independently in that case, preserving turn order for queued input.
        if hasMore && items.contains(where: { $0.item.kind != .userMessage && $0.item.kind != .assistantMessage }) {
            let messages = try store.handoffItems(in: effect.threadID, for: effect.turnID, spec: spec,
                                                  limit: Self.window, maxTextBytes: Self.maxTextBytes, messagesOnly: true)
            let included = Set(items.map(\.item.id))
            window = messages.items.filter { !included.contains($0.item.id) } + items
        }
        let unseen = spec.afterTurnOrdinal == nil ? window.filter { $0.item.ordinal > spec.afterOrdinal } : window
        let thread = try store.thread(sourceThread)
        let team = thread?.chat != nil
        // Only the turns the entries belong to: a long conversation is not read
        // again in full for every member that catches up on it.
        let turns = try store.turns(ids: Set(unseen.compactMap(\.item.turnID)))
        let names = team ? await memberNames?(Set(turns.compactMap { $0.role?.member?.id })) ?? [:] : [:]
        let drivers = Dictionary(try store.instances().map { ($0.id, $0.driver) }, uniquingKeysWith: { $1 })
        // In a team chat the speaker is the member, not the agent that ran it (MA-50).
        let turnDrivers = Dictionary(turns.compactMap { turn in
            (turn.role?.member.map { names[$0.id] ?? $0.name } ?? drivers[turn.selection.instance]).map { (turn.id, $0) }
        }, uniquingKeysWith: { $1 })
        let turnCauses = Dictionary(turns.compactMap { turn in turn.cause.map { (turn.id, $0.kind) } }, uniquingKeysWith: { $1 })
        var branch: String?
        if case let .ready(_, name, _) = thread?.workspace { branch = name }
        // A chat has no single request to carry over, and nothing from before "start fresh" (MA-51).
        var original = team || spec.resumed ? nil : try store.firstUserEntry(
            in: sourceThread, before: spec.beforeOrdinal, localTurnsBefore: spec.sourceThreadID == nil ? effect.turnID : nil)
        // The window contains previews. Expand only message bodies, newest first,
        // up to one composition budget per speaker class. Don't reread tool logs.
        var remaining = [ItemKind.userMessage: Handoff.defaultBudgetTokens * 4,
                         .assistantMessage: Handoff.defaultBudgetTokens * 4]
        var entries = unseen.map { Handoff.Entry(item: $0.item, text: $0.text, truncated: $0.truncated) }
        for index in entries.indices.reversed() {
            let item = entries[index].item
            guard entries[index].truncated, let room = remaining[item.kind], room > 0 else { continue }
            guard item.id != original?.item.id, let full = try store.itemText(item.id) else { continue }
            entries[index].text = full
            entries[index].truncated = false
            remaining[item.kind] = room - full.count
        }
        // The original request can fall outside even the backfilled window.
        if let original, !entries.contains(where: { $0.item.id == original.item.id }) {
            entries.insert(original, at: 0)
        }
        // A rejected start remains useful context for a different follow-up.
        // When the exact same prompt is retried, deliver it only as fresh input.
        var local = turns.filter { $0.threadID == effect.threadID }
        if spec.sourceThreadID == nil, local.last?.retryWithoutRollback == true,
           effect.input.count == 1, let input = effect.input.first,
           let current = try store.itemText(input.itemID) {
            let prompts = Dictionary(uniqueKeysWithValues: entries.filter { $0.item.kind == .userMessage }.map { ($0.item.id, $0) })
            var repeated: Set<TurnID> = []
            while let previous = local.last, previous.retryWithoutRollback,
                  previous.inputItemIDs.count == 1, let id = previous.inputItemIDs.first, let prompt = prompts[id],
                  (prompt.item.threadRefs ?? []) == input.threadRefs, (prompt.item.attachments ?? []) == input.attachments {
                let text = prompt.truncated ? try store.itemText(id) : prompt.text
                guard text == current else { break }
                repeated.insert(previous.id)
                local.removeLast()
            }
            if !repeated.isEmpty {
                entries.removeAll { $0.item.turnID.map(repeated.contains) == true }
                if let id = original?.item.turnID, repeated.contains(id) { original = nil }
            }
        }
        validateAttachments(in: &entries)
        var material = Handoff.Material(spec: spec, originalRequest: original?.text, originalRequestOrdinal: original?.item.ordinal,
                                        entries: entries, turnDrivers: turnDrivers, branch: branch,
                                        changeStats: thread?.changeStats ?? ChangeStats(),
                                        hasEarlierHistory: hasMore, team: team, turnCauses: turnCauses)
        material.lastTurnStatus = local.last?.status
        material.answers = try store.handoffAnswers(in: effect.threadID, turns: local.map(\.id))
        return material
    }

    /// Resolve again under the same access rules as a new message. A stale
    /// attachment must neither abort the turn nor silently follow a new target.
    private func validateAttachments(in entries: inout [Handoff.Entry]) {
        let blobs = Blobs(root: dataDirectory.path(DataDirectory.blobs))
        var remaining = 4 * Blobs.maxPerMessage
        for index in entries.indices.reversed() {
            let item = entries[index].item
            guard item.kind == .userMessage, item.status != .interrupted, let files = item.attachments else { continue }
            entries[index].item.attachments = files.map { file in
                var missing = file
                missing.path = nil
                guard remaining > 0 else { return missing }
                remaining -= 1
                var ref = VPMap.attachment(file)
                if file.blobID.isEmpty { ref.path = file.path ?? "" }
                guard let resolved = try? blobs.resolve([ref], dataDirectory: dataDirectory).first,
                      resolved.byteSize == file.byteSize, let path = resolved.path else { return missing }
                if file.blobID.isEmpty {
                    guard path == file.path,
                          let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                          let modified = attrs[.modificationDate] as? Date, modified <= item.createdAt else { return missing }
                }
                return resolved
            }
        }
    }
}
