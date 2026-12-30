import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

enum RunLabels {
    static func checkAction(_ snapshot: VPThreadProgress) -> String {
        if snapshot.checkPassed { return "checkPassed" }
        switch snapshot.requiredCheckStatus {
        case "failed": return "checkFailed"
        case "wrongWorkspace", "missingExit", "running": return snapshot.requiredCheckStatus
        default: return "pendingCheck"
        }
    }

    static func action(_ code: String) -> String {
        switch code {
        case "replaceGoal": String(localized: "run.replaceGoal")
        case "appendGoal": String(localized: "run.appendGoal")
        case "undoGoal": String(localized: "run.undoGoal")
        case "noRevision": String(localized: "run.noRevision")
        case "verified": String(localized: "run.verified")
        case "invalidated": String(localized: "run.invalidated")
        case "redirect": String(localized: "run.redirect")
        case "retryStart": String(localized: "run.retryStart")
        case "dependency": String(localized: "run.waitDependency")
        case "dependencyFailed": String(localized: "run.dependencyFailed")
        case "workspace": String(localized: "run.workspace")
        case "parallelism": String(localized: "run.waitSlot")
        case "projectLimit": String(localized: "run.waitProject")
        case "hostLimit": String(localized: "run.waitHost")
        case "roleLimit": String(localized: "run.waitRole")
        case "rateLimit": String(localized: "run.waitReset")
        case "preparing": String(localized: "run.waitWorkspace")
        case "user": String(localized: "run.user")
        case "steer": String(localized: "run.latest")
        case "continuation": String(localized: "run.continue")
        case "child": String(localized: "run.child")
        case "plan": String(localized: "run.plan")
        case "checkPassed": String(localized: "run.checkPassed")
        case "checkFailed": String(localized: "run.checkFailed")
        case "met": String(localized: "run.met")
        case "incomplete": String(localized: "run.incomplete")
        case "blocked": String(localized: "run.blocked")
        case "stalled": String(localized: "run.stalled")
        case "repeatedFailure": String(localized: "run.repeatedFailure")
        case "unverified": String(localized: "run.unverified")
        case "running": String(localized: "run.running")
        case "waiting": String(localized: "decision.wait")
        case "stopped": String(localized: "run.stopped")
        case "queued": String(localized: "run.queued")
        case "policy": String(localized: "run.policy")
        case "idle": String(localized: "run.idle")
        case "clarify": String(localized: "decision.clarify")
        case "split": String(localized: "decision.split")
        case "wait": String(localized: "decision.wait")
        case "investigate": String(localized: "decision.investigate")
        case "synthesize": String(localized: "decision.synthesize")
        case "proceed": String(localized: "decision.proceed")
        case "primary": String(localized: "decision.primary")
        case "uncertain": String(localized: "decision.uncertain")
        case "pendingCheck": String(localized: "run.pendingCheck")
        case "wrongWorkspace": String(localized: "run.wrongWorkspace")
        case "missingExit": String(localized: "run.missingExit")
        case "unavailable": String(localized: "decision.unavailable")
        default: HiddenControlVisuals.visualize(code)
        }
    }

    static func source(_ item: VPThreadDecisionEvent) -> String {
        switch item.source {
        case "rules": String(localized: "decision.local")
        case "local" where ["met", "verified", "unverified", "incomplete", "blocked", "stalled",
                           "repeatedFailure", "retryStart", "waiting", "queued", "stopped"].contains(item.action):
            String(localized: "decision.local")
        case "agent": String(localized: "run.agent")
        case "observe": String(localized: "decision.observe")
        case "assist": String(localized: "decision.assist")
        default: ""
        }
    }

    static func issue(_ code: String) -> Bool {
        ["checkFailed", "dependencyFailed", "blocked", "stalled", "repeatedFailure", "incomplete",
         "invalidated", "stopped", "unverified", "retryStart", "unavailable", "missingExit", "wrongWorkspace"].contains(code)
    }

    static func symbol(_ code: String) -> String {
        switch code {
        case "verified": "checkmark.seal.fill"
        case "met", "checkPassed": "checkmark.circle.fill"
        case "checkFailed", "dependencyFailed": "xmark.circle.fill"
        case "stalled", "repeatedFailure", "stopped": "pause.circle.fill"
        case "queued", "waiting", "dependency", "parallelism", "workspace", "pendingCheck": "clock"
        case "wrongWorkspace", "missingExit": "exclamationmark.circle.fill"
        case "running", "continuation", "retryStart": "arrow.triangle.2.circlepath"
        case "user", "steer", "replaceGoal", "appendGoal", "undoGoal": "person"
        case "plan": "checklist"
        case "child": "person.2"
        case "policy": "slider.horizontal.3"
        default: issue(code) ? "exclamationmark.circle.fill" : "circle.dotted"
        }
    }

    static func color(_ code: String) -> Color {
        switch code {
        case "verified", "checkPassed": VeilTheme.added
        case "checkFailed", "dependencyFailed": VeilTheme.danger
        case "pendingCheck": VeilTheme.secondaryText
        case "wrongWorkspace", "missingExit": VeilTheme.warning
        default: issue(code) ? VeilTheme.warning : VeilTheme.link
        }
    }

    static func summary(_ run: VPThreadProgress) -> String {
        var lines = [action(run.phase), run.objective]
        lines += run.updates
        if !run.policy.constraints.isEmpty { lines += [String(localized: "run.constraints"), run.policy.constraints] }
        if !run.policy.acceptance.isEmpty { lines += [String(localized: "run.acceptance"), run.policy.acceptance] }
        if !run.policy.requiredCheck.isEmpty {
            lines += [String(localized: "run.required"), run.policy.requiredCheck,
                      action(checkAction(run))]
        }
        if run.failedCheckCount > 0 { lines.append(String(localized: "run.checkFailed") + " × \(run.failedCheckCount)") }
        for (i, text) in run.steps.enumerated() {
            let done = run.stepDone.indices.contains(i) && run.stepDone[i]
            lines.append((done ? "- [x] " : "- [ ] ") + text)
        }
        if !run.evidence.isEmpty { lines += [String(localized: "run.evidence"), run.evidence] }
        return HiddenControlVisuals.visualize(lines.filter { !$0.isEmpty }.joined(separator: "\n"))
    }
}

extension DelegatedWorkStatus {
    var label: String {
        switch self {
        case .attention: String(localized: "run.attention")
        case .running: String(localized: "run.running")
        case .waiting: String(localized: "run.waiting")
        case .completed: String(localized: "run.delivered")
        case .cancelled: String(localized: "run.cancelled")
        }
    }

    var symbol: String {
        switch self {
        case .attention: "exclamationmark.circle.fill"
        case .running: "arrow.triangle.2.circlepath"
        case .waiting: "clock"
        case .completed: "checkmark.circle.fill"
        case .cancelled: "minus.circle"
        }
    }

    var color: Color {
        switch self {
        case .attention: VeilTheme.warning
        case .running: VeilTheme.link
        case .waiting, .cancelled: VeilTheme.secondaryText
        case .completed: VeilTheme.added
        }
    }
}

extension RunLabels {
    static func roleName(_ role: String) -> String {
        switch role {
        case "explore": String(localized: "orchestration.explore")
        case "code": String(localized: "orchestration.code")
        case "review": String(localized: "orchestration.review")
        case "verify": String(localized: "orchestration.verify")
        case "plan": String(localized: "orchestration.plan")
        case "docs": String(localized: "orchestration.docs")
        case "utility": String(localized: "orchestration.utility")
        case "explicit": ""
        default: role
        }
    }
}
