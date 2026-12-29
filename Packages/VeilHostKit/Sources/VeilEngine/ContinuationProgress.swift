import Foundation

/// One uninterrupted sequence of primary turns. Count attempts at settlement,
/// so repeated tool events in the same turn never consume a retry.
struct ContinuationProgress: Codable, Equatable, Sendable {
    enum Pause: String { case repeatedFailure, stalled }

    private var checkResults: [Data: Bool] = [:]
    private var failureStreaks: [Data: Int] = [:]
    private var passedChecks: Set<Data> = []
    private var mostCompleted: Int?
    private var fewestRemaining: Int?
    private var stalledTurns = 0

    mutating func recordCheck(_ key: Data, passed: Bool) {
        checkResults[key] = passed
    }

    mutating func evaluate(completedSteps: Int, remaining: Int?, changedFiles: Int) -> Pause? {
        // An unresolved failure carried forward from a prior turn is not a new attempt.
        var newPass = false
        var streaks: [Data: Int] = [:]
        for (key, passed) in checkResults {
            if passed {
                if passedChecks.insert(key).inserted { newPass = true }
            } else {
                streaks[key] = (failureStreaks[key] ?? 0) + 1
            }
        }
        failureStreaks = streaks
        checkResults.removeAll()
        if failureStreaks.values.contains(where: { $0 >= 3 }) { return .repeatedFailure }

        // Compare against the best observed counts. Rewording a report or
        // toggling the same step cannot keep the loop running indefinitely.
        if let mostCompleted {
            let fewer = remaining.map { $0 < (fewestRemaining ?? $0) } ?? false
            let advanced = completedSteps > mostCompleted || fewer || newPass || changedFiles > 0
            stalledTurns = advanced ? 0 : stalledTurns + 1
        }
        mostCompleted = max(mostCompleted ?? 0, completedSteps)
        if let remaining { fewestRemaining = min(fewestRemaining ?? remaining, remaining) }
        return stalledTurns >= 2 ? .stalled : nil
    }
}
