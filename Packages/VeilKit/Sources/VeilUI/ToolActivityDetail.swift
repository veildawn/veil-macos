import SwiftUI
import VeilProtocol

/// Stored alongside a thread's scroll anchor. Only the detail views observe
/// this state, so expanding one does not invalidate the whole timeline.
@MainActor @Observable
public final class TimelineDetails {
    private struct Key: Hashable {
        let itemID: String
        let path: String?
    }

    private var expanded: Set<Key> = []

    struct Reveal: Equatable {
        let groupID: String
        let itemID: String
        let request = UUID()
    }

    private(set) var reveal: Reveal?

    /// Open the command without toggling an already open log closed. A second
    /// request for the same command also recenters a long, scrollable group.
    public func revealCommand(_ itemID: String, in groupID: String) {
        expanded.insert(Key(itemID: itemID, path: nil))
        reveal = Reveal(groupID: groupID, itemID: itemID)
    }

    public init() {}

    public func isExpanded(_ itemID: String, path: String? = nil) -> Bool {
        expanded.contains(Key(itemID: itemID, path: path))
    }

    public func toggle(_ itemID: String, path: String? = nil) {
        let key = Key(itemID: itemID, path: path)
        if !expanded.insert(key).inserted { expanded.remove(key) }
        if reveal?.itemID == itemID && path == nil { reveal = nil }
    }
}

extension EnvironmentValues {
    @Entry public var timelineDetails: TimelineDetails?
}

extension ActivityGroup {
    /// A single native tool is already its own disclosure. Keep groups,
    /// history, browser controls and custom tool cards on their usual path.
    var directTool: VPItem? {
        guard items.count == 1, let item = items.first, !item.turnID.isEmpty else { return nil }
        guard item.kind == .toolCall else { return nil }
        switch ToolCallPresentation.category(for: item.toolCall) {
        case .read, .codeSearch, .fileSearch: return item
        case .builtin where viewedImageCount == 1: return item
        default: return nil
        }
    }
}

extension VPItem {
    var commandCaption: String? {
        guard kind == .command else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != command.command else { return nil }
        return HiddenControlVisuals.visualize(value)
    }
}

struct CommandActivityDetail: View {
    let item: VPItem
    let subscribe: ((String) -> AsyncStream<CommandOutputChunk>)?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("command.detail.shell", bundle: .module)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer(minLength: 0)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.command.command, forType: .string)
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("request.approval.action.copy_command", bundle: .module))
                .help(Text(copied ? "code.copied" : "code.copy", bundle: .module))
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled { copied = false }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            TimelineText("$ " + HiddenControlVisuals.visualize(item.command.command))
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(VeilTheme.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
            CommandOutputView(item: item, subscribe: subscribe)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            if item.status == .completed && !item.isEffectivelyFailed {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                    Text("command.detail.success", bundle: .module)
                }
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 12)
                .padding(.bottom, 7)
            }
        }
        .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(VeilTheme.separator))
    }
}

extension ToolCallPresentation {
    static func readSource(for tool: VPToolCallInfo) -> String {
        let result = tool.resultSummary
        guard tool.server.isEmpty else { return result }
        if tool.tool == "Read" || tool.tool.hasPrefix("Reading ") {
            return readSource(result)
        }
        if tool.tool == "Read File",
           let header = result.firstMatch(of: /^<file name="[^"\r\n]+"[^>]*>\r?\n<content>\r?\n/),
           let footer = result.firstMatch(of: /\r?\n<\/content>\r?\n<\/file>\s*$/),
           header.range.upperBound <= footer.range.lowerBound {
            return String(result[header.range.upperBound..<footer.range.lowerBound])
        }
        if tool.tool.hasPrefix("File "),
           let header = result.firstMatch(of: /^Showing lines [0-9]+-[0-9]+ of [0-9]+\r?\n/) {
            return String(result[header.range.upperBound...])
        }
        if tool.tool.hasPrefix("Read `"), tool.tool.hasSuffix("`"),
           jsonObject(from: tool.argumentsSummary)?["variant"] as? String == "ReadFile" {
            return grokReadSource(result)
        }
        // OpenCode wraps numbered lines with an EOF marker. Pi passes plain
        // source, which can itself start with numbers and must stay untouched.
        guard tool.tool == "read", tool.server.isEmpty,
              jsonObject(from: tool.argumentsSummary)?["filePath"] is String,
              let footer = result.firstMatch(of: /\n\n\(End of file - total [0-9]+ lines?\)\s*$/) else { return result }
        let body = String(result[..<footer.range.lowerBound])
        let source = readSource(body, separator: ": ")
        return source == body ? result : source
    }

    /// Grok marks the first line and every tenth line with a number and arrow.
    /// Leave any other arrows in the source alone.
    private static func grokReadSource(_ result: String) -> String {
        var lines = result.components(separatedBy: "\n")
        guard let first = lines.first, let marker = first.firstIndex(of: "→"),
              let start = Int(first[..<marker]), start > 0, start <= Int.max - lines.count else { return result }
        for index in lines.indices {
            let number = start + index
            guard index == 0 || number.isMultiple(of: 10) else { continue }
            let prefix = "\(number)→"
            if lines[index].hasPrefix(prefix) { lines[index].removeFirst(prefix.count) }
        }
        return lines.joined(separator: "\n")
    }

    static func readIsCountOnly(_ tool: VPToolCallInfo) -> Bool {
        tool.server.isEmpty && tool.tool == "Read file" && tool.resultSummary.wholeMatch(of: /[0-9]+ lines?/) != nil
    }

    /// Claude prefixes each line with its original line number. Only strip a
    /// complete, consecutive sequence so unnumbered content stays byte-exact.
    static func readSource(_ result: String, separator: String = "\t") -> String {
        let lines = result.components(separatedBy: "\n")
        var next: Int?
        var source: [String] = []
        for (index, line) in lines.enumerated() {
            if line.isEmpty, index == lines.count - 1 { source.append(""); break }
            guard let delimiter = line.range(of: separator),
                  let number = Int(line[..<delimiter.lowerBound]), number > 0,
                  next == nil || number == next, number < Int.max else { return result }
            next = number + 1
            source.append(String(line[delimiter.upperBound...]))
        }
        return source.joined(separator: "\n")
    }
}
