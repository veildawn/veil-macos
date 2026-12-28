import Foundation
import VeilProtocol

/// Only complete, standalone authorization URLs from a live login step.
/// Leave fallback links from a CLI which launches a browser itself to the user.
public struct SetupAuthorization: Sendable {
    private var screen = TerminalScreen(maxLines: 32)
    private var suppressed = false

    public init() {}

    public mutating func suppress() { suppressed = true }

    public mutating func receive(driver: String, bytes: Data, snapshot: Bool) -> URL? {
        if snapshot { suppress() }
        guard !suppressed else { return nil }
        screen.feed(bytes)
        return Self.candidate(driver: driver, output: screen.text)
    }

    public static func candidate(driver: String, output: String) -> URL? {
        let context = output.lowercased()
        let failed = ["failed to open", "could not open", "unable to open", "couldn't open"].contains(where: context.contains)
        if !failed && ["opening", "opened", "launching", "launched", "automatically", "if your browser",
                       "if the browser", "if it doesn't", "if it doesn’t"].contains(where: context.contains) { return nil }
        for line in output.components(separatedBy: "\n").dropLast().reversed() {
            let value = line.trimmingCharacters(in: .whitespaces)
            guard let range = value.range(of: "https://") else { continue }
            let prefix = value[..<range.lowerBound].lowercased()
            guard prefix.isEmpty || ["open: ", "visit: ", "open ", "visit ", "login url: "].contains(prefix),
                  let url = LoginDestination.automaticURL(String(value[range.lowerBound...]), driver: driver) else { continue }
            return url
        }
        return nil
    }
}
