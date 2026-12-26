import Foundation
import VeilProtocol

/// The latest device operation in the live turn. Output, transcript text and
/// earlier turns must never cause a viewer to open.
public struct MobilePresentation: Equatable, Sendable {
    public let turnID: String
    public let query: VPMobileTargetQuery
    private let ordinal: UInt64

    public static func latest(in items: [VPItem], threadID: String, activeTurnID: String?,
                              previous: Self? = nil) -> Self? {
        guard let activeTurnID, !activeTurnID.isEmpty else { return nil }
        var latest = previous?.turnID == activeTurnID && previous?.query.threadID == threadID ? previous : nil
        for item in items where item.threadID == threadID && item.turnID == activeTurnID {
            if let latest, item.ordinal <= latest.ordinal { continue }
            guard item.status == .inProgress || item.status == .completed,
                  let selector = selector(for: item) else { continue }
            let query = VPMobileTargetQuery.with { $0.threadID = threadID; $0.selector = selector }
            latest = Self(turnID: activeTurnID, query: query, ordinal: item.ordinal)
        }
        return latest
    }

    private typealias Selector = VPMobileTargetQuery.OneOf_Selector

    private static func selector(for item: VPItem) -> Selector? {
        switch item.kind {
        case .toolCall:
            let tool = item.toolCall
            guard let name = ToolCallPresentation.canonicalVeilTool(server: tool.server, tool: tool.tool),
                  ["veil_device_open", "veil_device_screenshot", "veil_device_input",
                   "veil_device_snapshot", "veil_device_logs"].contains(name) else { return nil }
            let args = ToolCallPresentation.jsonObject(from: tool.argumentsSummary)
            return .sharedID(args?["id"] as? String ?? "")
        case .command:
            let command = item.command.command
            guard command.utf8.count <= 64 * 1024,
                  ["simctl", "xcodebuild", "adb", "axe", "idb"].contains(where: command.contains) else { return nil }
            return commandTarget(command)
        default: return nil
        }
    }

    private static func commandTarget(_ command: String) -> Selector? {
        // Only substitute literal assignments in this script. Never evaluate shell code.
        var variables = [String: String]()
        func literal(_ word: String) -> String? {
            if word.hasPrefix("${"), word.hasSuffix("}") { return variables[String(word.dropFirst(2).dropLast())] }
            if word.hasPrefix("$") { return variables[String(word.dropFirst())] }
            return word.isEmpty || word.contains("`") ? nil : word
        }

        var last: Selector?
        for segment in ShellSegments.parse(command) {
            var words = segment.words[...]
            if words.first.map({ ($0 as NSString).lastPathComponent }) == "env" || words.first == "export" {
                words = words.dropFirst()
            }
            while let word = words.first, let equal = word.firstIndex(of: "="), !word.hasPrefix("-") {
                let value = String(word[word.index(after: equal)...])
                variables[String(word[..<equal])] = literal(value)
                words = words.dropFirst()
            }
            if words.first.map({ ($0 as NSString).lastPathComponent }) == "xcrun" {
                words = words.dropFirst()
                while let flag = words.first, ["-sdk", "--sdk", "-toolchain", "--toolchain"].contains(flag) {
                    words = words.dropFirst(2)
                }
                if words.first == "-r" || words.first == "--run" { words = words.dropFirst() }
            }
            guard let executable = words.popFirst() else { continue }
            switch (executable as NSString).lastPathComponent {
            case "simctl":
                guard let action = words.popFirst(),
                      ["boot", "bootstatus", "install", "launch", "terminate", "openurl", "io", "ui",
                       "push", "addmedia", "pbcopy", "location", "privacy", "status_bar"].contains(action),
                      let target = words.first(where: { !$0.hasPrefix("-") }), let value = literal(target) else { continue }
                last = .simulator(value)
            case "xcodebuild":
                guard words.contains("test") || words.contains("test-without-building"),
                      let destination = argument("-destination", in: words) else { continue }
                let fields = destination.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let platform = fields.first { $0.hasPrefix("platform=") }
                guard platform == nil || platform == "platform=iOS Simulator" else { continue }
                if let spec = fields.first(where: { $0.hasPrefix("id=") }),
                   let id = literal(String(spec.dropFirst(3))), UUID(uuidString: id) != nil {
                    last = .simulator(id)
                } else if platform != nil, let spec = fields.first(where: { $0.hasPrefix("name=") }),
                          let name = literal(String(spec.dropFirst(5))) {
                    last = .simulator(name)
                }
            case "axe", "idb":
                // Recognize commands a thread ran independently. Veil never launches these tools.
                if let udid = argument("--udid", in: words), let value = literal(udid),
                   UUID(uuidString: value) != nil { last = .simulator(value) }
            case "adb":
                var serial = ""
                if words.first == "-s" {
                    words = words.dropFirst()
                    guard let target = words.popFirst(), let value = literal(target),
                          value.hasPrefix("emulator-"), UInt16(value.dropFirst(9)) != nil else { continue }
                    serial = value
                } else if words.first == "-e" { words = words.dropFirst() }
                guard let action = words.first, ["shell", "exec-out", "install", "install-multiple"].contains(action) else { continue }
                last = .emulator(serial)
            default: continue
            }
        }
        return last
    }

    private static func argument(_ flag: String, in words: ArraySlice<String>) -> String? {
        guard let index = words.firstIndex(of: flag) else { return nil }
        return words[(index + 1)...].first
    }
}
