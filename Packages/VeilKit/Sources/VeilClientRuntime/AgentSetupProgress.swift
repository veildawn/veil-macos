import Foundation
import VeilProtocol

/// The catalog, updater and final host probe are separate sources of truth.
public struct AgentSetupProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        case starting, running, homebrew, checking, downloading, installing, authorizing, input, verifying
        case succeeded, failed, cancelled
    }

    /// Preserve the updater's precision. A rounded transfer size is not proof of completion.
    public struct Transfer: Sendable, Equatable {
        public let received: String
        public let total: String
        public let fraction: Double

        init?(_ text: Substring) {
            guard let pair = text.wholeMatch(of: #/([0-9]+(?:\.[0-9]+)?)\s*([kKMGT]?B)\s*/\s*([0-9]+(?:\.[0-9]+)?)\s*([kKMGT]?B)/#),
                  let done = Self.bytes(pair.1, pair.2), let size = Self.bytes(pair.3, pair.4),
                  size > 0, done <= size else { return nil }
            received = "\(pair.1) \(pair.2)"
            total = "\(pair.3) \(pair.4)"
            fraction = done / size
        }

        private static func bytes(_ number: Substring, _ unit: Substring) -> Double? {
            let units = ["B", "KB", "MB", "GB", "TB"]
            guard let index = units.firstIndex(of: unit.uppercased()), let value = Double(number) else { return nil }
            let bytes = value * pow(1000, Double(index))
            return bytes.isFinite ? bytes : nil
        }
    }

    public let current: String
    public let checkedVersion: String
    public private(set) var reportedVersion: String?
    public var target: String { reportedVersion ?? checkedVersion }
    public private(set) var transfer: Transfer?
    public private(set) var downloadPercent: Int?
    private var hasVisiblePromptRow = false
    private var activity: Stage = .running

    public init(provider: VPProviderInstance? = nil) {
        current = provider?.updateFromVersion ?? ""
        checkedVersion = provider?.checkedUpdateVersion ?? ""
    }

    public func stage(for flow: VPSetupFlow) -> Stage? {
        guard flow.action == .update || flow.action == .install else { return nil }
        switch flow.phase {
        case .running:
            if flow.showsTerminalInput, !flow.promptID.isEmpty, (hasVisiblePromptRow || flow.stepAction == .login),
               [.terminal, .line, .confirm].contains(flow.interaction) { return .input }
            if flow.step == 0 { return .starting }
            if flow.stepAction == .login { return .authorizing }
            return activity
        case .verifying: return .verifying
        case .succeeded: return .succeeded
        case .failed: return .failed
        case .cancelled: return .cancelled
        default: return nil
        }
    }

    /// Reopening a sheet or receiving no output must never reset the clock.
    public static func elapsed(for flow: VPSetupFlow, at now: Date) -> Duration? {
        guard flow.action == .update || flow.action == .install, flow.startedAtMs > 0,
              flow.phase == .running || flow.phase == .verifying else { return nil }
        let start = Date(timeIntervalSince1970: Double(flow.startedAtMs) / 1000)
        return .seconds(max(0, now.timeIntervalSince(start)))
    }

    /// Use the same terminal for the log and metrics. Parse completed rows
    /// once, plus the newest frame even when the transcript starts mid-redraw.
    public mutating func receive(_ event: VPProviderSetupUpdate, screen: inout TerminalScreen) {
        if event.flow.stepAction == .login || event.flow.action == .login {
            screen.reset()
            hasVisiblePromptRow = false
            return
        }
        if event.reset {
            screen.reset()
            hasVisiblePromptRow = false
        }
        guard !event.output.isEmpty else { return }
        // A snapshot may contain several overwritten frames followed by a
        // partial redraw. Retain the last complete measurement, never the old suffix.
        let command = event.flow.command
        let recipe = AgentSetupRecipe(rawValue: command)
        let dynamic = (event.flow.action == .update && recipe?.redrawsUpdate == true)
            || (event.flow.action == .install && recipe == .installerBar)
        if dynamic {
            var rest = event.output[...]
            while let end = rest.firstIndex(where: { $0 == 13 || $0 == 10 }) {
                screen.feed(rest[..<end])
                observe([screen.updateLine], command: command)
                screen.feed(rest[end...end])
                rest = rest[rest.index(after: end)...]
            }
            screen.feed(rest)
            // A version at the very end of a read may have more digits to come.
            let row = screen.updateLine
            if row.hasSuffix("%") || row.hasSuffix(")") {
                observe([row], command: command)
            }
        } else {
            screen.feed(event.output)
        }
        hasVisiblePromptRow = !screen.updateLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if recipe == .singleKeyInstall, event.flow.stepAction == .install, !hasVisiblePromptRow {
            // Pi waits for a single key on the blank row below its menu.
            let choice = screen.lastLines(2).first?.trimmingCharacters(in: .whitespaces)
            hasVisiblePromptRow = choice?.wholeMatch(of: /n\s+Do nothing(?: \(default\))?/) != nil
        }
        if recipe == .nativeUpgrade, !hasVisiblePromptRow {
            hasVisiblePromptRow = screen.lastLines(4).contains { $0.contains("Continue with current version") }
        }
        // An install can switch to an interactive login. Its output is
        // never evidence of another package version or download.
        guard !dynamic, event.flow.stepAction != .login else { return }
        let newlines = event.output.lazy.filter { $0 == 10 }.count
        var lines = Array(screen.lastLines(newlines + 1).dropLast())
        let partial = screen.updateLine
        if !partial.isEmpty {
            lines.append(partial)
        } else if let last = screen.lastLines(1).last, !last.isEmpty {
            // Homebrew ends each frame with erase-to-end and cursor-to-column-zero.
            lines.append(last)
        }
        observe(lines, command: event.flow.command)
    }

    /// Read rendered PTY lines, including a bounded transcript replayed by the host.
    /// A warning, download completion or success banner never finishes the flow.
    public mutating func observe(_ lines: some Sequence<String>, command: String) {
        let recipe = AgentSetupRecipe(rawValue: command)
        let brew = command.wholeMatch(of: /brew (?:upgrade|install) (--cask )?([a-zA-Z0-9@._+-]+)/)
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let brew, observeBrew(line, package: brew.2, cask: brew.1 != nil) { continue }
            if let frame = recipe?.progress(line, current: current) {
                if let version = frame.version { reportedVersion = version }
                if let stage = frame.stage { activity = stage }
                if let bytes = frame.transfer { transfer = bytes }
                if let percent = frame.percent { downloadPercent = percent }
            } else if let npm = command.wholeMatch(of: /.+\/npm install -g (\S+)@latest/),
               let fetch = line.wholeMatch(of: /npm http fetch GET 200 (\S+) .+/),
               let url = URL(string: String(fetch.1)), url.host == "registry.npmjs.org",
               url.path.removingPercentEncoding == "/" + npm.1 {
                activity = .checking
            } else if line.hasPrefix("Checking for updates") || line.hasPrefix("Checking for new version") {
                activity = .checking
            } else if line.hasPrefix("Downloading ") || line.hasPrefix("Downloading...") || line.hasPrefix("==> Downloading ") || line.hasPrefix("==> Fetching ") {
                activity = .downloading
            } else if line.hasPrefix("Installing ") || line.hasPrefix("Installing...") || line.hasPrefix("==> Installing ") || line.hasPrefix("==> Pouring ") {
                activity = .installing
            }
        }
        if activity != .downloading { transfer = nil; downloadPercent = nil }
    }

    private mutating func observeBrew(_ line: String, package: Substring, cask: Bool) -> Bool {
        if line.hasPrefix("==> Auto-updating Homebrew") {
            activity = .homebrew
        } else if line.hasPrefix("==> Auto-updated Homebrew") || line.hasPrefix("==> Updated Homebrew from ") {
            activity = .checking
        } else if line == "==> Upgrading \(package)" || line == "==> Upgrading cask \(package)" || line == "==> Installing Cask \(package)" {
            activity = .installing
        } else if let row = line.wholeMatch(of:
            /(?:[\u{2800}-\u{28FF}✔✓√✔︎✔️]\s+)?(Cask|Formula|Bottle)\s+(\S+)\s+\(v?([0-9]+\.[0-9]+\.[0-9]+(?:[-+_][a-zA-Z0-9.-]+)?)\)\s+(.*)/),
                  row.2 == package, (row.1 == "Cask") == cask {
            let status = row.4
            if let download = status.wholeMatch(of: /[#\s]*Downloading\s+(.+)/) {
                activity = .downloading
                if let value = Transfer(download.1) {
                    transfer = value
                } else if reportedVersion != String(row.3) || download.1.hasSuffix("B") {
                    transfer = nil
                }
            } else if status.hasPrefix("Downloaded ") || status.hasPrefix("Verified ") {
                activity = .running
                transfer = nil
            } else { return false }
            reportedVersion = String(row.3)
        } else {
            return false
        }
        return true
    }
}

extension VPSetupPlan {
    public func canRetry(after previous: VPSetupAction) -> Bool {
        switch previous {
        case .install: action == .install || action == .login
        case .update: action == .update
        default: false
        }
    }

    public var skipsLaunchAfterInstall: Bool {
        action == .install && commands.first == AgentSetupRecipe.singleKeyInstall.rawValue
    }

    /// The planner emits one installer followed by an optional login.
    public var includesLogin: Bool { action == .login || (action == .install && commands.count > 1) }
}
