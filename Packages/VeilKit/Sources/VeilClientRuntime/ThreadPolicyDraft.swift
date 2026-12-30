import Foundation
import VeilProtocol

/// A creation draft and an existing thread use the same local validation.
public struct ThreadPolicyDraft: Codable, Equatable, Sendable {
    public static let byteLimit = 4096
    public var constraints: String
    public var acceptance: String
    public var requiredCheck: String
    public var continuations: UInt32
    public var parallelism: UInt32

    public init(_ policy: VPThreadPolicy = VPThreadPolicy()) {
        constraints = policy.constraints
        acceptance = policy.acceptance
        requiredCheck = policy.requiredCheck
        continuations = policy.continuations
        parallelism = policy.parallelism
    }

    public var policy: VPThreadPolicy {
        .with {
            $0.constraints = constraints
            $0.acceptance = acceptance
            $0.requiredCheck = requiredCheck.trimmingCharacters(in: .whitespacesAndNewlines)
            $0.continuations = continuations
            $0.parallelism = parallelism
        }
    }

    public var isValid: Bool {
        constraints.utf8.count <= Self.byteLimit && acceptance.utf8.count <= Self.byteLimit
            && requiredCheck.utf8.count <= Self.byteLimit && !requiredCheck.contains(where: \.isNewline)
            && continuations <= 16 && parallelism <= 16
    }

    public var isEmpty: Bool {
        constraints.isEmpty && acceptance.isEmpty && requiredCheck.isEmpty && continuations == 0 && parallelism == 0
    }

    public func changesCriteria(of current: VPThreadPolicy) -> Bool {
        constraints != current.constraints || acceptance != current.acceptance || policy.requiredCheck != current.requiredCheck
    }
}
