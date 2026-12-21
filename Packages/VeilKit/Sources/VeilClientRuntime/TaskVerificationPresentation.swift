import Foundation
import VeilProtocol

/// Unified acceptance evidence status across Home, Board, Chat, and Task Detail.
/// A zero exit code on an arbitrary command is never treated as project verification.
public enum TaskVerificationStatus: Equatable, Sendable {
    case passed
    case failed
    case expired
    case missing
    case turnCommandsOnly
    case selfReportOnly

    public init(summary: VPTaskDeliverySummary) {
        if summary.superseded { self = .expired; return }
        switch summary.evidenceLevel {
        case .hostVerified: self = .passed
        case .hostVerifyFailed: self = .failed
        case .turnCommands: self = .turnCommandsOnly
        case .selfReport: self = .selfReportOnly
        case .none, .unspecified, .UNRECOGNIZED: self = .missing
        }
    }

    public init(delivery: VPTaskDelivery, currentVerifyDigest: String? = nil) {
        if delivery.superseded { self = .expired; return }
        if delivery.hasHostVerification {
            let verify = delivery.hostVerification
            let changedCommand = currentVerifyDigest.map { $0.isEmpty || $0 != verify.commandDigest } ?? false
            if verify.invalidated || changedCommand {
                self = .expired
            } else {
                self = verify.exitCode == 0 ? .passed : .failed
            }
        } else if !delivery.commandEvidence.isEmpty {
            self = .turnCommandsOnly
        } else if !delivery.summary.isEmpty || !delivery.finalReplyText.isEmpty {
            self = .selfReportOnly
        } else {
            self = .missing
        }
    }

    /// Whether the task has current, non-invalidated Host verification with exit code 0.
    public var isVerified: Bool { self == .passed }
}
