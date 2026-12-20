import Foundation
import VeilEngine

/// Reads what an agent switch must carry (§8.3): the part of the timeline
/// the target has not seen, newest first and bounded, plus the thread's
/// first request for a fresh session.
struct HandoffReader: Sendable {
    let store: EngineStore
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
        let original = team || spec.resumed ? nil : try store.firstUserEntry(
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
        return Handoff.Material(spec: spec, originalRequest: original?.text, originalRequestOrdinal: original?.item.ordinal,
                                entries: entries, turnDrivers: turnDrivers, branch: branch,
                                changeStats: thread?.changeStats ?? ChangeStats(),
                                hasEarlierHistory: hasMore, team: team, turnCauses: turnCauses)
    }
}
