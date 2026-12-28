import Foundation
import VeilProtocol

/// Translate one rendered CLI row. Only a host probe can complete a step.
extension AgentSetupRecipe {
    struct Frame {
        var stage: AgentSetupProgress.Stage?
        var version: String?
        var transfer: AgentSetupProgress.Transfer?
        var percent: Int?
    }

    func progress(_ line: String, current: String) -> Frame? {
        switch self {
        case .singleKeyInstall: break
        case .nativeUpgrade:
            if line.wholeMatch(of: /Updated @moonshot-ai\/kimi-code to [0-9]+\.[0-9]+\.[0-9]+/) != nil {
                return Frame(stage: .running)
            }
            if let target = line.wholeMatch(of: /Target:?\s+([0-9]+\.[0-9]+\.[0-9]+)/) {
                return Frame(version: String(target.1))
            }
            if let frame = line.wholeMatch(of: /Downloading Kimi Code ([0-9]+\.[0-9]+\.[0-9]+) \([a-z0-9_-]+\)(?:…|\.\.\.)\s+([0-9]{1,3})%\s+\(([0-9.]+)\/([0-9.]+) ([kKMGT]?B)\)/),
               let percent = Int(frame.2), percent <= 100,
               let bytes = AgentSetupProgress.Transfer("\(frame.3)\(frame.5)/\(frame.4)\(frame.5)") {
                return Frame(stage: .downloading, version: String(frame.1), transfer: bytes, percent: percent)
            }
        case .installerBar:
            if let match = line.wholeMatch(of: /Installing opencode version:\s+v?([0-9]+\.[0-9]+\.[0-9]+)/) {
                return Frame(stage: .installing, version: String(match.1))
            }
            if let bar = line.wholeMatch(of: /[■･]{50}\s+([0-9]{1,3})%/), let percent = Int(bar.1), percent <= 100 {
                return Frame(stage: .downloading, percent: percent)
            }
        case .percentUpdate:
            if let versions = line.wholeMatch(of: /Update available:\s+([0-9]+\.[0-9]+\.[0-9]+)\s+→\s+([0-9]+\.[0-9]+\.[0-9]+)/),
               current.isEmpty || current == versions.1 {
                return Frame(stage: .checking, version: String(versions.2))
            }
            if let match = line.wholeMatch(of: /Downloading:\s*([0-9]{1,3})%/), let percent = Int(match.1), percent <= 100 {
                return Frame(stage: .downloading, percent: percent)
            }
        case .transferUpdate:
            if let match = line.wholeMatch(of: /Updated to version ([0-9]+\.[0-9]+\.[0-9]+)/) {
                return Frame(stage: .running, version: String(match.1))
            }
            if let frame = line.wholeMatch(of: /(?:[\u{2800}-\u{28FF}]\s+)?([0-9.]+\s*[kKMGT]?B\s*\/\s*[0-9.]+\s*[kKMGT]?B)\s+-\s+Downloading v([0-9]+\.[0-9]+\.[0-9]+)\s+\([0-9]+s\)/),
               let bytes = AgentSetupProgress.Transfer(frame.1) {
                return Frame(stage: .downloading, version: String(frame.2), transfer: bytes)
            }
        case .versionUpdate:
            if let match = line.wholeMatch(of: /Found new version v?([0-9]+\.[0-9]+\.[0-9]+(?:-[a-zA-Z0-9.-]+)?)\./) {
                return Frame(version: String(match.1))
            }
        }
        return nil
    }
}
