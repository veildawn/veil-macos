import Foundation

/// Only these locations may provide inline HTML. A transcript root alone
/// never grants access to files under it.
package enum HistoryArtifacts {
    package static let sessionDirectories: [(HistorySource, String)] = [
        (.antigravityDesktop, ".gemini/antigravity/brain"), (.antigravityDesktop, ".gemini/antigravity-ide/brain"),
        (.antigravityDesktop, ".gemini/antigravity-insiders/brain"), (.antigravityCLI, ".gemini/antigravity-cli/brain")
    ]

    private enum Layout { case dated, session }

    private static let roots: [(String, Layout)] = [(".codex/visualizations", .dated)]
        + sessionDirectories.map { ($0.1, .session) }

    package static func allowsHTML(_ url: URL, home: URL) -> Bool {
        guard url.isFileURL, (url.host ?? "").isEmpty, ["htm", "html"].contains(url.pathExtension.lowercased()),
              !url.pathComponents.contains("..") else { return false }
        for (root, layout) in roots {
            let directory = home.appendingPathComponent(root)
            guard url.path.hasPrefix(directory.path + "/") else { continue }
            let parts = url.pathComponents.dropFirst(directory.pathComponents.count)
            switch layout {
            case .dated:
                return parts.count == 5 && parts.prefix(3).allSatisfy { Int($0) != nil }
                    && UUID(uuidString: parts.dropFirst(3).first ?? "") != nil
            case .session:
                return parts.count >= 2 && UUID(uuidString: parts.first ?? "") != nil
            }
        }
        return false
    }
}
