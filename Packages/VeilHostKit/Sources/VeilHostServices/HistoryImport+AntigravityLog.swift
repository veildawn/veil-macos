import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilWorkspace

extension HistoryImporter {
    static func parseAntigravity(path: String, source: HistorySource, modified: Date) -> HistorySessionCandidate? {
        guard let id = URL(fileURLWithPath: path).pathComponents.dropLast(3).last else { return nil }
        var log = AntigravityLog(root: URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
        do {
            try transcriptLines(path) { data, terminated in
                autoreleasepool {
                    guard (!log.answerSteps.isEmpty || !skipLargeEnvelope(data) || data.range(of: Data("\"media\"".utf8)) != nil), !data.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) else { return }
                    guard let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let type = row["type"] as? String else {
                        if terminated { log.incomplete = true }
                        return
                    }
                    log.consume(row, type: type)
                }
            }
        } catch { return nil }
        guard let first = log.messages.first(where: { $0.speaker == .user }) else { return nil }
        let title = ShortTitleFormatter.requirement(from: first.text).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return HistorySessionCandidate(source: source, sessionID: id, filePath: path, projectPath: nil,
                                       title: String(title.prefix(120)), updatedAt: modified,
                                       messageCount: log.messages.count, messages: log.messages, imageRecords: log.images,
                                       nativeID: true, incomplete: log.incomplete)
    }
}

private struct AntigravityLog {
    let root: URL
    var images = [Int: HistoryImageRecord]()
    typealias Object = [String: Any]
    var messages: [ImportedMessage] = []
    var incomplete = false
    var answerSteps = [Int: [String]]()

    mutating func append(_ speaker: ImportedMessage.Speaker, _ text: String) {
        guard messages.count < 60_000 else { incomplete = true; return }
        messages.append(ImportedMessage(speaker: speaker, text: text))
    }

    mutating func card(_ kind: HistoryContent.Card, _ body: String) {
        if !body.isEmpty { append(.assistant, HistoryContent.card(kind, body)) }
    }

    mutating func consume(_ row: Object, type: String) {
        let content = row["content"] as? String ?? ""
        let truncated = row["truncated_fields"] as? [String] ?? []
        switch type {
        case "USER_INPUT" where row["source"] as? String == "USER_EXPLICIT":
            guard let start = content.range(of: "<USER_REQUEST>"),
                  let end = content.range(of: "</USER_REQUEST>", range: start.upperBound..<content.endIndex) else {
                incomplete = true
                return
            }
            let text = HistoryImporter.cleanPrompt(String(content[start.upperBound..<end.lowerBound]))
            let media = attachments(row)
            if !text.isEmpty || media != nil {
                if let media { images[messages.count] = media }
                append(.user, text.isEmpty ? "[1]" : text)
            }
        case "PLANNER_RESPONSE" where row["source"] as? String == "MODEL":
            let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { append(.assistant, Self.markdown(text)) }
            answerSteps.removeAll()
            for (index, call) in (row["tool_calls"] as? [Object] ?? []).enumerated() {
                guard let name = call["name"] as? String, !name.isEmpty else { continue }
                let args = HistoryActivity.object(call["args"])
                if name == "ask_question", let step = row["step_index"] as? Int, step >= 0, step < Int.max - index {
                    answerSteps[step + index + 1] = (args["questions"] as? [Object] ?? []).compactMap { $0["question"] as? String }
                }
                tool(String(name.prefix(128)), args)
            }
        case "ERROR_MESSAGE", "GENERIC":
            if type == "GENERIC", let files = row["media"] as? [Object], !files.isEmpty {
                let media = attachments(row)
                if let media { images[messages.count] = media }
                append(.tool("image"), files.compactMap { ($0["uri"] as? String).map { ($0 as NSString).lastPathComponent } }.joined(separator: ", "))
            }
            // A result follows its planner step at the tool's one-based offset.
            // Accept answers only at the corresponding step, never arbitrary stdout.
            if type == "GENERIC", let step = row["step_index"] as? Int, let questions = answerSteps.removeValue(forKey: step),
               row["status"] as? String == "DONE" {
                let lines = content.split(separator: "\n").drop(while: {
                    $0.hasPrefix("Created At:") || $0.hasPrefix("Completed At:") || $0.allSatisfy(\.isWhitespace)
                })
                let answer = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if answer.hasPrefix("A1:"), messages.count < 60_000 {
                    var row = ImportedMessage(speaker: .user, text: answer)
                    let lines = answer.components(separatedBy: "\n")
                    if lines.count == questions.count {
                        let pairs = questions.enumerated().compactMap { index, question -> ImportedMessage.Answer? in
                            let prefix = "A\(index + 1):"
                            guard lines[index].hasPrefix(prefix) else { return nil }
                            return .init(question: question, answer: lines[index].dropFirst(prefix.count).trimmingCharacters(in: .whitespaces))
                        }
                        if pairs.count == questions.count { row.answers = pairs }
                    }
                    messages.append(row)
                }
            } else if type == "ERROR_MESSAGE" || row["status"] as? String == "ERROR" {
                if let error = row["error"] as? String, let summary = ProcessDiagnostics.summary(Data(error.utf8)) {
                    card(.error, summary)
                }
            } else { return }
        default: return
        }
        if truncated.contains("content") || truncated.contains("tool_calls") { incomplete = true }
    }

    private func attachments(_ row: Object) -> HistoryImageRecord? {
        guard let media = row["media"] as? [Object] else { return nil }
        let root = self.root
        let paths = media.compactMap { $0["uri"] as? String }.prefix(Blobs.maxPerMessage)
        let load: @Sendable () -> [String] = {
            paths.compactMap { original in
                let input: URL
                if original.hasPrefix("/") {
                    input = URL(fileURLWithPath: original)
                } else {
                    guard let url = URL(string: original), url.isFileURL, (url.host ?? "").isEmpty,
                          url.query == nil, url.fragment == nil else { return nil }
                    input = url
                }
                guard !input.path.contains("\0"), !input.pathComponents.contains("..") else { return nil }
                let relative = input.pathComponents.suffix(5)
                let file: URL
                if relative.dropLast().elementsEqual([root.lastPathComponent, ".system_generated", "logs", "media"]) {
                    // Logs may point at the old home after a migration. Resolve
                    // the exact media name inside this conversation only.
                    file = root.appendingPathComponent(".system_generated/logs/media").appendingPathComponent(input.lastPathComponent)
                } else {
                    file = input
                }
                guard file.path.hasPrefix(root.path + "/"), !file.pathComponents.contains(".."),
                      PathTools.canonical(file.path) == file.path,
                      let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      info.isRegularFile == true, let size = info.fileSize, size <= Blobs.maxBytes else { return nil }
                let mime: String
                switch file.pathExtension.lowercased() {
                case "png": mime = "image/png"
                case "jpg", "jpeg": mime = "image/jpeg"
                case "webp": mime = "image/webp"
                case "gif": mime = "image/gif"
                case "patch", "diff": mime = "text/x-patch"
                default: return nil
                }
                guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
                defer { try? handle.close() }
                guard let data = try? handle.read(upToCount: Blobs.maxBytes + 1), data.count <= Blobs.maxBytes else { return nil }
                return "data:" + mime + ";base64," + data.base64EncodedString()
            }
        }
        return HistoryImageRecord(values: load(), load: load)
    }

    // Translate provider elements before persistence, preserving code examples.
    static func markdown(_ text: String) -> String {
        guard text.contains("<agent-embed") || text.contains("<plugin-card") else { return text }
        return text.replacing(#/\\.|(`+)[\s\S]*?\1|<agent-embed\s+src="([^"\r\n]+)"\s*>\s*<\/agent-embed>|<plugin-card\s+catalog-id="([A-Za-z0-9._-]+)"\s*>\s*<\/plugin-card>/#) { match in
            if let id = match.3 { return "[\(id)](veil-plugin:\(id))" }
            if let raw = match.2, let file = URL(string: String(raw)), file.isFileURL, (file.host ?? "").isEmpty {
                return HistoryContent.file(file.path)
            }
            return String(match.0)
        }
    }

    mutating func tool(_ name: String, _ args: Object) {
        let path = args["Path"] as? String ?? args["TargetFile"] as? String ?? ""
        let summary = args["toolSummary"] as? String ?? path
        switch name {
        case "exit_plan_mode", "ask_question", "update_steps", "run_command":
            let activity = HistoryActivity.call(name, args: args)
            if activity.speaker != .tool(name) {
                append(activity.speaker, activity.text)
                return
            }
        case "write_file", "write_to_file", "edit_file":
            guard let metadata = args["ArtifactMetadata"] as? Object else { break }
            var body = metadata["Summary"] as? String ?? ""
            if path.hasPrefix("/") {
                body += "\n\n" + HistoryContent.file(path)
            }
            if !body.isEmpty {
                card(.artifact, body)
                return
            }
        default: break
        }
        // Never persist raw tool arguments, file bodies, stdout or model thinking.
        let detail = summary.isEmpty ? (args["focus"] as? String ?? args["Action"] as? String ?? "") : summary
        append(.tool(name), ProcessDiagnostics.redact(String(detail.prefix(600))))
    }
}
