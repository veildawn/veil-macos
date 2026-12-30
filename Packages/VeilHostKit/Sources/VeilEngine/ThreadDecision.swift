import Foundation

/// Only these categories and counts can cross the external decision boundary.
/// No thread identifiers, user strings or repository-controlled text are encoded.
package struct ThreadDecision: Encodable, Equatable, Sendable {
    package enum Action: String, Sendable {
        case primary, proceed, clarify, split, wait, synthesize, investigate

        package var instruction: String {
            switch self {
            case .primary: "Use your own judgment."
            case .proceed: "Handle the current request yourself."
            case .clarify: "Ask for missing information if it blocks the task."
            case .split: "Consider delegating independent work if the user permits it."
            case .wait: "End the turn to wait for remaining results if needed."
            case .synthesize: "Review the returned evidence and summarize the outcome if complete."
            case .investigate: "Check what is missing from the returned evidence before concluding."
            }
        }
    }

    package enum Trigger: String, Codable, Sendable { case user, child, continuation }
    enum Feature: String, Encodable, Sendable {
        case analysisOnly, planning, implementation, diagnosis, review, testing, parallel, solo, multiStep, brief
    }

    package let trigger: Trigger
    let features: [Feature]
    let previousFeatures: [Feature]?
    let pendingChildren: Int
    let returnedFailure: Bool
    let hasChanges: Bool
    package var unfinishedSteps: Int?
    package var verificationFailures: Int?
    package var remainingContinuations: Int?
    package var hasAcceptanceCriteria: Bool?

    package init(trigger: Trigger, goal: String, previousGoal: String? = nil, constraints: String = "",
                 pendingChildren: Int, returnedFailure: Bool, hasChanges: Bool) {
        self.trigger = trigger
        self.pendingChildren = pendingChildren
        self.returnedFailure = returnedFailure
        self.hasChanges = hasChanges
        let goalFeatures = Self.classify(goal)
        let restrictions = Self.classify(constraints).filter { $0 == .solo || $0 == .analysisOnly }
        features = goalFeatures + restrictions.filter { !goalFeatures.contains($0) }
        previousFeatures = previousGoal.map(Self.classify)
    }

    private static func classify(_ goal: String) -> [Feature] {
        let text = (goal.utf8.count > 4096 ? String(goal.prefix(2048)) + " " + goal.suffix(2048) : goal).lowercased()
        let rules: [(Feature, [String])] = [
            (.analysisOnly, ["只分析", "只读", "别改", "不要改", "仅分析", "只看", "不修改", "read only", "read-only", "don't edit", "do not edit", "analysis only"]),
            (.planning, ["计划", "方案", "梳理", "plan", "design"]),
            (.implementation, ["实现", "重构", "修改", "开发", "implement", "refactor", "build"]),
            (.diagnosis, ["排查", "故障", "修复", "复现", "报错", "bug", "fix", "diagnose"]),
            (.review, ["审阅", "审核", "审查", "review", "audit"]),
            (.testing, ["验证", "测试", "test", "verify"]),
            (.parallel, ["并行", "并发执行", "并发处理", "分工", "委派", "in parallel", "parallelize", "delegate"]),
            (.solo, ["不要委派", "不委派", "禁止委派", "不要并行", "不要分派", "不要用子", "不使用子", "不要使用子", "自己做", "独立完成",
                     "do not delegate", "don't delegate", "no delegation", "no subagents", "no sub-agents",
                     "do not use subagents", "don't use subagents", "without subagents"]),
            (.multiStep, ["然后", "同时", "并且", "接着", "再", " and ", " then ", "\n"])
        ]
        var flags = rules.compactMap { feature, terms in terms.contains(where: text.contains) ? feature : nil }
        if text.count < 16 { flags.append(.brief) }
        return flags
    }

    package var actions: [Action] {
        var available: [Action] = [.primary, .proceed, .clarify]
        if trigger == .child {
            available += [.investigate]
            if pendingChildren == 0 && !returnedFailure && (verificationFailures ?? 0) == 0 && (unfinishedSteps ?? 0) == 0 {
                available.append(.synthesize)
            }
        } else if pendingChildren == 0 && (verificationFailures ?? 0) == 0 {
            // A short follow-up like "continue" can still be subject to a prior constraint.
            let constraints = features + (previousFeatures ?? [])
            if !constraints.contains(.solo) && !constraints.contains(.analysisOnly) { available.append(.split) }
        }
        if pendingChildren > 0 { available.append(.wait) }
        return available
    }

    package var localChoice: Action {
        if trigger == .child && (returnedFailure || (verificationFailures ?? 0) > 0) { return .investigate }
        if actions.contains(.wait) { return .wait }
        if trigger == .child { return actions.contains(.synthesize) ? .synthesize : .investigate }
        if actions.contains(.split), features.contains(.parallel) { return .split }
        return .proceed
    }

    /// The provider never grants permission. Even a high-confidence suggestion
    /// must belong to the options allowed for this particular turn.
    package func resolve(_ choice: Action?, confidence: Double?) -> (label: String, advice: String?) {
        guard let choice, actions.contains(choice), let confidence, (0...1).contains(confidence) else {
            return ("unavailable", nil)
        }
        guard confidence >= 0.7 else { return ("uncertain", nil) }
        return (choice.rawValue, advisory(choice))
    }

    package func advisory(_ action: Action, local: Bool = false) -> String? {
        guard action != .primary, actions.contains(action) else { return nil }
        let constraint = features.contains(.analysisOnly) ? " Honor any read-only scope in the user request." : ""
        let source = local ? "Local rule" : "Jev"
        return "[Veil · \(source) suggestion for this turn only. Follow the user's latest constraints and all approvals first.\(constraint) \(action.instruction)]"
    }
}

extension DecisionContext {
    func decisionTrigger(_ thread: ThreadRecord, _ turn: TurnRecord, _ inputs: [TurnInput],
                         previous: TurnRecord?) -> ThreadDecision.Trigger? {
        guard thread.supportsOrchestration, !turn.isRouted, turn.role == nil,
              !turn.compaction, let input = inputs.first, input.skillInput == nil,
              !Self.isSlashCommand(input.text), let item = state.items[input.itemID] else { return nil }
        if item.notice?.code == "orchestration.continue" { return .continuation }
        if item.notice?.code == "role.returned" { return .child }
        if item.notice?.code == "turn.resumed" || item.notice?.code == "quota.continue" {
            // Only recover an ordinary primary evaluation. A routed request,
            // slash command or maintenance turn must not revive a prior goal.
            guard let previous, previous.status == .limited || previous.status == .interrupted,
                  previous.decisions?.isEmpty == false, !previous.isRouted, !previous.compaction,
                  let run = thread.orchestration, !run.objective.isEmpty, !run.stopped else { return nil }
            return .continuation
        }
        return item.kind == .userMessage && item.notice == nil ? .user : nil
    }
}
