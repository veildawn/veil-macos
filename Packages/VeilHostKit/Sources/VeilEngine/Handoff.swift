import Foundation

/// The background a thread's new agent gets (§8.3, MA-21/22/24): what
/// happened that it has not seen, filled by priority within a token budget.
/// The text is for the model, in English, and says it is context, not a
/// request. The user's own message remains a separate input.
public enum Handoff {
    public static let version = 1
    /// About 16k tokens (§8.3), estimated at four characters per token.
    public static let defaultBudgetTokens = 16_000
    static let resultLimit = 12
    static let fileLimit = 30

    public struct Entry: Sendable, Equatable {
        public var item: ItemRecord
        public var text: String
        public var truncated: Bool

        public init(item: ItemRecord, text: String, truncated: Bool = false) {
            self.item = item
            self.text = text
            self.truncated = truncated
        }
    }

    public struct Material: Sendable, Equatable {
        public var spec: HandoffSpec
        /// The thread's first user message; full handoffs only.
        public var originalRequest: String?
        public var originalRequestOrdinal: UInt64?
        /// Unseen items, oldest first.
        public var entries: [Entry]
        /// Which agent ran each turn, to attribute replies. In a team
        /// conversation it is the current name of the member who spoke (MA-50).
        public var turnDrivers: [TurnID: String]
        /// A team conversation: the user's messages name the member they
        /// were for, and there is no request to carry over.
        public var team: Bool
        public var lastTurnStatus: TurnStatus?
        public var answers: [ImportedMessage.Answer] = []
        /// Why each team turn started (MA-56): a rule's message is not the user's.
        public var turnCauses: [TurnID: TurnCause.Kind]
        public var branch: String?
        public var changeStats: ChangeStats
        /// Unseen items older than `entries` that were not read at all.
        public var unread: Int
        /// A bounded scan stopped early. Ordinal gaps include filtered records
        /// and queued turns, so they cannot give an exact omission count.
        public var hasEarlierHistory: Bool

        public init(spec: HandoffSpec, originalRequest: String? = nil, originalRequestOrdinal: UInt64? = nil,
                    entries: [Entry], turnDrivers: [TurnID: String] = [:], branch: String? = nil,
                    changeStats: ChangeStats = ChangeStats(), unread: Int = 0, hasEarlierHistory: Bool = false,
                    team: Bool = false, turnCauses: [TurnID: TurnCause.Kind] = [:]) {
            self.spec = spec
            self.originalRequest = originalRequest
            self.originalRequestOrdinal = originalRequestOrdinal
            self.entries = entries
            self.turnDrivers = turnDrivers
            self.team = team
            self.turnCauses = turnCauses
            self.branch = branch
            self.changeStats = changeStats
            self.unread = unread
            self.hasEarlierHistory = hasEarlierHistory
        }
    }

    public struct Result: Sendable, Equatable {
        public var text: String
        /// Notice arguments for the switch item: what was carried (MA-24).
        public var manifest: [String: String]
        public var attachments: [AttachmentRef]
    }

    private struct Message {
        let ordinal: UInt64?
        let user: Bool
        let text: String
        var truncated: Bool = false

        // Keep both the goal and trailing corrections when the whole message
        // cannot fit. An ordinal always refers to the original timeline row.
        func excerpt(limit: Int) -> (text: String, partial: Bool)? {
            if !truncated, text.count <= limit { return (text, false) }
            let marker = "[partial" + (ordinal.map { ", ordinal=\($0)" } ?? "") + "]"
            let available = limit - marker.count - 4
            guard available >= 80 else { return nil }
            if text.count <= available { return (text + " … " + marker, true) }
            let half = available / 2
            return ("\(text.prefix(half)) … \(text.suffix(half)) \(marker)", true)
        }
    }

    private static func context(for item: ItemRecord) -> String {
        var notes: [String] = []
        if item.attachments?.isEmpty == false { notes.append("attachments, ordinal=\(item.ordinal)") }
        if let refs = item.threadRefs, !refs.isEmpty {
            let ids = refs.prefix(5).map { neutralizeDelimiters($0.rawValue) }.joined(separator: ", ")
            notes.append("referenced threads (veil_thread_read, thread_id): " + ids)
        }
        return notes.isEmpty ? "" : "[" + notes.joined(separator: "; ") + "]"
    }

    private static func conversation(_ material: Material) -> [Message] {
        material.entries.compactMap { entry in
            let item = entry.item
            let actor = item.turnID.flatMap { material.turnDrivers[$0] }
            let user = item.kind == .userMessage
            var entry = entry
            if user {
                let note = context(for: item)
                if !note.isEmpty { entry.text += (entry.text.isEmpty ? "" : " ") + note }
            }
            let line: String
            if material.team {
                guard let value = TeamCatchUp.line(entry, member: actor, cause: item.turnID.flatMap { material.turnCauses[$0] },
                                                   fallback: material.spec.fromDriver, limit: .max) else { return nil }
                line = value
            } else {
                guard user || item.kind == .assistantMessage, !entry.text.isEmpty || entry.truncated,
                      !(user && item.status == .interrupted) else { return nil }
                let speaker = user ? "User" : "Agent (\(actor ?? material.spec.fromDriver))"
                let note = item.status == .interrupted ? " (interrupted)" : ""
                line = "\(speaker)\(note): \(neutralizeDelimiters(entry.text))"
            }
            return Message(ordinal: item.ordinal, user: user, text: line, truncated: entry.truncated)
        }
    }

    public static func compose(_ material: Material, budgetTokens: Int = defaultBudgetTokens, currentAttachments: [AttachmentRef] = []) -> Result {
        let spec = material.spec
        var budget = budgetTokens * 4
        var sections: [String] = []
        func take(_ section: String) -> Bool {
            guard section.count <= budget else { return false }
            budget -= section.count
            sections.append(section)
            return true
        }

        let intro: String
        if material.team {
            intro = spec.resumed
                ? "You took part in this conversation earlier. The following entries cover what you missed while you were away."
                : "The following entries are the conversation so far, between the user and the members of this team."
        } else {
            intro = spec.resumed
                ? "You worked on this thread earlier. The following entries cover what you missed."
                : "Here is the previous history of this thread and its workspace."
        }
        _ = take(intro + " It is background, not a request: act on the user's current message outside this block.")

        if let status = material.lastTurnStatus, [.failed, .limited, .interrupted].contains(status) {
            _ = take("The previous turn ended early (\(status.rawValue)). Its reply and work may be incomplete. Check what already ran before continuing.")
        }
        let hasAttachments = material.entries.contains { $0.item.kind == .userMessage && $0.item.attachments?.isEmpty == false }
        let attachmentReserve = hasAttachments ? min(1800, budget / 4) : 0
        budget -= attachmentReserve

        // Leave room for recovery instructions even if the plan or a message is huge.
        let recoveryReserve = min(560, budget / 3)
        budget -= recoveryReserve
        var messages = conversation(material)
        var partial = 0
        var carriedRequest = false
        var request = material.originalRequest?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let ordinal = material.originalRequestOrdinal,
           let original = material.entries.first(where: { $0.item.ordinal == ordinal && $0.item.kind == .userMessage }) {
            let note = context(for: original.item)
            if !note.isEmpty { request += (request.isEmpty ? "" : " ") + note }
        }
        if !spec.resumed, !request.isEmpty {
            let original = Message(ordinal: material.originalRequestOrdinal, user: true, text: neutralizeDelimiters(request))
            let otherSize = messages.lazy.filter { $0.ordinal != original.ordinal }.reduce(0) { $0 + $1.text.count + 2 }
            let limit = max(budget / 3, budget - otherSize - 200)
            if let excerpt = original.excerpt(limit: limit), take("## Original request\n" + excerpt.text) {
                carriedRequest = true
                if excerpt.partial { partial += 1 }
                // This row already has its own section. Match identity, never repeated wording.
                messages.removeAll { $0.ordinal == original.ordinal }
            }
        }

        // Keep oversized metadata from crowding out the conversation.
        let messageReserve = min(budget * 3 / 4, messages.reduce(0) { $0 + $1.text.count + 2 } + 40)
        budget -= messageReserve
        // Interactive answers live outside message bodies. Keep the most recent
        // ones together with their questions, without displacing the exchange.
        var answers: [String] = []
        var answerBudget = min(4000, budget / 2)
        for answer in material.answers.reversed() {
            let question = neutralizeDelimiters(clip(answer.question, 300))
            let value = neutralizeDelimiters(clip(answer.answer, 800))
            let line = "- \(question) → \(value)"
            guard line.count + 1 <= answerBudget else { break }
            answers.append(line)
            answerBudget -= line.count + 1
        }
        if !answers.isEmpty { _ = take("## Recent user answers (oldest first)\n" + answers.reversed().joined(separator: "\n")) }

        // 2. The latest plan.
        var carriedPlan = false
        if let plan = material.entries.last(where: { $0.item.kind == .plan })?.item.plan, !plan.steps.isEmpty {
            let steps = plan.steps.map { step in
                let mark = switch step.status { case .completed: "x"; case .inProgress: "~"; case .pending: " " }
                return "- [\(mark)] \(neutralizeDelimiters(step.text))"
            }
            carriedPlan = take((["## Current plan"] + (plan.explanation.map { [neutralizeDelimiters($0)] } ?? []) + steps).joined(separator: "\n"))
        }

        // 3. Workspace state, without diff bodies.
        var files: [String] = []
        var seen: Set<String> = []
        // A tool can report its intended paths before approval. Only a completed
        // change can supersede an earlier successful change to the same path.
        for entry in material.entries.reversed() where entry.item.status == .completed {
            for change in entry.item.fileChanges ?? [] where seen.insert(change.path).inserted {
                files.append("- \(change.kind.rawValue) \(neutralizeDelimiters(change.path))")
            }
        }
        var workspace: [String] = []
        if let branch = material.branch { workspace.append("Branch: \(neutralizeDelimiters(branch))") }
        let stats = material.changeStats
        if stats.files > 0 { workspace.append("Changed since the thread started: \(stats.files) files (+\(stats.additions) -\(stats.deletions))") }
        if !files.isEmpty {
            workspace.append(spec.resumed ? "Files touched since you left:" : "Files touched:")
            workspace += files.prefix(fileLimit)
            if files.count > fileLimit { workspace.append("- … \(files.count - fileLimit) more") }
        }
        if !workspace.isEmpty, take((["## Workspace"] + workspace).joined(separator: "\n")) {} else { files = [] }

        // 4. Keep the latest exchange, then user constraints, then older
        // replies. Restore chronological order after allocating the space.
        budget += messageReserve
        let recentResults = material.entries.filter {
            $0.item.kind == .error || ($0.item.kind == .command && $0.item.command != nil)
        }.suffix(resultLimit)
        let headingText = "## Conversation (oldest first)"
        let reserve = min(budget / 8, recentResults.count * 240) + headingText.count
        var available = budget - reserve
        let users = messages.indices.reversed().filter { messages[$0].user }
        let others = messages.indices.reversed().filter { !messages[$0].user }
        let order = users.prefix(1) + others.prefix(1) + users.dropFirst() + others.dropFirst()
        var pendingSize = messages.reduce(0) { $0 + $1.text.count + 2 }
        var selected: [Int: String] = [:]
        for index in order {
            let message = messages[index]
            pendingSize -= message.text.count + 2
            let limit = max(available - pendingSize, available / 2) - 2
            guard let excerpt = message.excerpt(limit: limit) else { continue }
            selected[index] = excerpt.text
            if excerpt.partial { partial += 1 }
            available -= excerpt.text.count + 2
        }
        let lines = messages.indices.compactMap { selected[$0] }
        if !lines.isEmpty { _ = take(([headingText] + lines).joined(separator: "\n\n")) }

        budget += attachmentReserve
        var included = Set(selected.keys.compactMap { messages[$0].ordinal })
        if carriedRequest, let ordinal = material.originalRequestOrdinal { included.insert(ordinal) }
        let attachments = Attachments(entries: material.entries, selected: included, current: currentAttachments, limit: budget)
        if !attachments.section.isEmpty { _ = take(attachments.section) }

        // 5. Commands and standalone errors share the same chronological
        // window, but the handoff manifest counts each kind separately.
        var results: [String] = []
        var errorCount = 0
        for entry in recentResults {
            if entry.item.kind == .error {
                errorCount += 1
                results.append("- error: \(neutralizeDelimiters(entry.item.error?.code ?? "unknown"))")
            } else if let command = entry.item.command {
                let outcome = switch entry.item.status {
                case .declined: "declined by the user"
                case .interrupted: "interrupted"
                default: command.exitCode.map { "exit \($0)" } ?? "no exit code"
                }
                results.append("- `\(neutralizeDelimiters(clip(command.command, 200)))` → \(outcome)")
            }
        }
        let commandCount = results.count - errorCount
        let heading = switch (commandCount, errorCount) {
        case (_, 0): "## Recent commands"
        case (0, _): "## Recent errors"
        default: "## Recent commands and errors"
        }
        let carriedResults = !results.isEmpty && take(([heading] + results).joined(separator: "\n"))

        // 6. What was left out.
        let omitted = messages.count - lines.count + material.unread
        budget += recoveryReserve
        if omitted > 0 || partial > 0 || material.hasEarlierHistory {
            var notes: [String] = []
            if material.hasEarlierHistory { notes.append("Earlier history is outside the window. Page back with before_ordinal.") }
            if omitted > 0 {
                notes.append("\(omitted) earlier timeline entries are not included.")
                let missing = messages.indices.reversed().filter { selected[$0] == nil }.compactMap { messages[$0].ordinal }
                if !missing.isEmpty { notes.append("Omitted ordinals include " + missing.prefix(6).map(String.init).joined(separator: ", ") + ".") }
            }
            notes.append("Use veil_thread_read to check missing context before acting. Read a partial message by ordinal from the start, then pass next_text_offset as text_offset with the same ordinal until text_truncated is false.")
            _ = take(notes.joined(separator: " "))
        }

        let mode = spec.resumed ? "resumed" : "full"
        let text = "<veil_handoff version=\"\(version)\" from=\"\(spec.fromDriver)\" to=\"\(spec.toDriver)\" kind=\"\(mode)\">\n"
            + sections.joined(separator: "\n\n") + "\n</veil_handoff>"
        var manifest = [
            "mode": mode, "request": carriedRequest ? "1" : "0", "plan": carriedPlan ? "1" : "0", "messages": String(lines.count),
            "commands": String(carriedResults ? commandCount : 0), "errors": String(carriedResults ? errorCount : 0),
            "files": String(min(files.count, fileLimit)), "omitted": String(max(omitted, 0)),
            "tokens": String((text.count + 3) / 4),
        ]
        if material.hasEarlierHistory { manifest["windowed"] = "1" }
        if partial > 0 { manifest["partial"] = String(partial) }
        if !attachments.files.isEmpty { manifest["attachments"] = String(attachments.files.count) }
        if attachments.omitted > 0 { manifest["attachments_omitted"] = String(attachments.omitted) }
        return Result(text: text, manifest: manifest, attachments: attachments.files)
    }

    private static let delimiterPattern = try! NSRegularExpression(pattern: "<(/?veil_)", options: .caseInsensitive)

    public static func neutralizeDelimiters(_ text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return delimiterPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "&lt;$1")
    }

    public static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }
}
