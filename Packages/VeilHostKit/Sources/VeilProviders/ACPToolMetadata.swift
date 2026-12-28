import Foundation
import VeilEngine

/// Always inspect alternate MCP identifiers, conflicts and security warnings,
/// even when a different profile is active. Missing recognition must never
/// turn an ambiguous tool call into an auto-approved Veil tool.
enum ACPToolMetadata {
    private static let warningLimit = 512

    static func mcpServerName(_ call: JSONValue) -> String? {
        let server = call["_meta"]?["kiro"]?["serverName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        return server?.isEmpty == false ? server : nil
    }

    static func mcpToolID(_ call: JSONValue) -> String? {
        let toolID = call["rawInput"]?["tool_id"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        return toolID?.isEmpty == false ? toolID : nil
    }

    /// Reads Antigravity's `_meta["agy.security.warning"]` (`message` or `title`).
    static func securityWarning(option: JSONValue) -> String? {
        guard let warning = option["_meta"]?["agy.security.warning"] else { return nil }
        let rawMessage = warning["message"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTitle = warning["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (rawMessage?.isEmpty == false ? rawMessage : nil)
            ?? (rawTitle?.isEmpty == false ? rawTitle : nil)
        guard let text else { return nil }
        if text.count > warningLimit {
            return String(text.prefix(warningLimit - 3)) + "..."
        }
        return text
    }

    static func isCommandFailure(_ call: JSONValue, exitCode: Int32?) -> Bool {
        guard call["kind"]?.string == "execute",
              call["status"]?.string == "completed",
              let exitCode, exitCode != 0,
              call["rawInput"]?["IsDaemon"]?.bool != true else {
            return false
        }
        return true
    }
}
