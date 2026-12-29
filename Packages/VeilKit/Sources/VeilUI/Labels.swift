import Foundation
import SwiftUI
import VeilClientRuntime
import VeilProtocol

/// Localized labels for host enums and codes. The host sends only codes and
/// arguments; every word the user reads is chosen here, on the client (§19).
public enum VeilLabels {
    public static func string(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }

    /// Lookup for keys built from codes. Missing keys never show the raw key.
    public static func dynamic(_ key: String, fallback: @autoclosure () -> String) -> String {
        let value = Bundle.module.localizedString(forKey: key, value: "\u{0}", table: nil)
        return value == "\u{0}" ? fallback() : value
    }

    /// The same installer phase can belong to a fresh install or an update.
    public static func installingAgent(isInstall: Bool) -> String {
        isInstall ? string("install.installing") : string("update.installing")
    }

    public static func reportedVersion(isInstall: Bool) -> String {
        isInstall ? string("install.reported") : string("update.reported")
    }

    public static func status(_ status: VPThreadStatus) -> String {
        switch status {
        case .idle: string("thread.status.idle")
        case .queued: string("thread.status.queued")
        case .preparing: string("thread.status.preparing")
        case .starting: string("thread.status.starting")
        case .running: string("thread.status.running")
        case .waitingApproval: string("thread.status.waiting_approval")
        case .waitingAnswer: string("thread.status.waiting_answer")
        case .waitingGate: string("thread.status.waiting_gate")
        case .failed: string("thread.status.failed")
        case .limited: string("thread.status.limited")
        case .cannotRun: string("thread.status.cannot_run")
        case .waitingHandback: string("thread.status.waiting_handback")
        case .interrupted: string("thread.status.interrupted")
        default: string("thread.status.unknown")
        }
    }

    public static func group(_ group: VPThreadGroup) -> String {
        switch group {
        case .pinned: string("group.pinned")
        case .needsYou: string("group.needs_you")
        case .inProgress: string("group.in_progress")
        case .done: string("group.done")
        case .later: string("group.later")
        case .archived: string("group.archived")
        default: string("thread.status.unknown")
        }
    }

    public static func provider(_ state: VPProviderSetupState) -> String {
        switch state {
        case .checking: string("provider.state.checking")
        case .notInstalled: string("provider.state.not_installed")
        case .installing: string("provider.state.installing")
        case .notLoggedIn: string("provider.state.not_logged_in")
        case .loggingIn: string("provider.state.logging_in")
        case .ready: string("provider.state.ready")
        case .updateAvailable: string("provider.state.update_available")
        case .versionTooLow: string("provider.state.version_too_low")
        case .cannotAutoUpdate: string("provider.state.cannot_auto_update")
        case .error: string("provider.state.error")
        case .unsupported: string("provider.state.unsupported")
        default: string("thread.status.unknown")
        }
    }

    public static func providerState(_ instance: VPProviderInstance) -> String {
        if instance.state == .notLoggedIn, instance.capabilities.loginTargetKind == .modelProvider {
            return string("provider.state.needs_model_provider")
        }
        return provider(instance.state)
    }

    /// Who manages an installed CLI (§7.8).
    public static func installSource(_ source: VPInstallSource) -> String? {
        switch source {
        case .standalone: string("install_source.standalone")
        case .homebrew: string("install_source.homebrew")
        case .packageManager: string("install_source.package_manager")
        case .versionManager: string("install_source.version_manager")
        case .unknown: string("install_source.unknown")
        default: nil
        }
    }

    /// Some login kinds already identify the full membership. Older probes
    /// repeated the same information as an English plan name.
    private static func membershipTitle(_ kind: String) -> String? {
        let title = dynamic("account.membership.\(kind)", fallback: "")
        return title.isEmpty ? nil : title
    }

    /// The kind of login and, when the plan is known, the plan: "ChatGPT Plus", "API key".
    public static func account(_ account: VPAccountInfo) -> String {
        if let title = membershipTitle(account.kind) { return title }
        let kind = dynamic("account.kind.\(account.kind)", fallback: account.kind)
        let plan = account.plan.isEmpty ? "" : dynamic("account.plan.\(account.plan)", fallback: account.plan)
        if kind.isEmpty { return plan }
        return plan.isEmpty ? kind : string("account.with_plan \(kind) \(plan)")
    }

    private static func planTitle(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.lowercased() != "unknown" else { return nil }
        return dynamic("account.plan.\(name.lowercased())", fallback: name)
    }

    /// The live usage response may contain limits only, while the instance
    /// already knows the plan from its account probe.
    public static func usagePlan(_ account: VPAccountInfo?, instance: VPProviderInstance) -> String {
        let live = account ?? VPAccountInfo()
        let probed = instance.account
        let sameIdentity = live.accountName.isEmpty || probed.accountName.isEmpty || live.accountName == probed.accountName
        let fallback = sameIdentity && (live.kind.isEmpty || live.kind == probed.kind) ? probed : VPAccountInfo()
        let kind = live.kind.isEmpty ? fallback.kind : live.kind
        if let title = membershipTitle(kind) { return title }
        if let plan = planTitle(live.plan) ?? planTitle(fallback.plan) {
            if kind == "chatgpt", !plan.localizedCaseInsensitiveContains("ChatGPT") {
                let issuer = string("account.kind.chatgpt")
                return string("account.with_plan \(issuer) \(plan)")
            }
            return plan
        }
        if kind == "api_key" || instance.authMode == .apiKey { return string("account.kind.api_key") }
        return string("usage.plan.unreported")
    }

    public static func usagePlan(_ account: VPAccountInfo?, kind: ModelProviderQuotaKind) -> String {
        // Wallet responses use the plan field for their currency.
        if account?.kind == "provider_balance" { return string("usage.plan.payAsYouGo") }
        if let name = planTitle(account?.plan ?? "") { return name }
        switch kind {
        case .minimaxPlanCN, .minimaxPlanGlobal: return "Coding Plan"
        case .kimiCodingPlanCN, .kimiCodingPlanGlobal: return "Kimi Code"
        case .mimoTokenPlan: return "Token Plan"
        case .openCodeGoPlan: return "Go"
        case .zhipuCN, .zhipuGlobal:
            return account?.kind == "provider_plan" ? "Coding Plan" : string("usage.plan.unreported")
        default: return string("usage.plan.payAsYouGo")
        }
    }

    /// Localized source label for the resolved account identity (`email` > `username` > `id`).
    public static func accountNameKind(_ kind: VPAccountInfo.AccountNameKind) -> String {
        switch kind {
        case .email: string("account.identity.email")
        case .username: string("account.identity.username")
        case .id: string("account.identity.id")
        default: ""
        }
    }

    public static func creditBalance(_ credits: VPCreditBalance) -> String {
        if credits.unlimited { return string("usage.credit.unlimited") }
        if let value = formattedCredit(credits.amount) { return value }
        return credits.available ? string("usage.credit.available") : string("usage.credit.none")
    }

    private static func formattedCredit(_ raw: String) -> String? {
        guard !raw.isEmpty, let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return value.formatted(.number.precision(.fractionLength(0...38)))
    }

    /// A pool detail contains a remaining / total pair. Keep both amounts
    /// in the same locale as the balance, leaving non-numeric units intact.
    public static func creditAmount(_ raw: String) -> String {
        raw.components(separatedBy: " / ").map { part in
            guard part.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil else { return part }
            return formattedCredit(part) ?? part
        }.joined(separator: " / ")
    }

    public static func creditPool(_ label: String) -> String {
        switch label {
        case "plan_credits": string("usage.vault.plan_credits")
        case "bonus_credits": string("usage.vault.bonus_credits")
        default: label
        }
    }

    public static func usagePeriod(_ window: VPUsageWindow) -> String {
        if window.details.contains(where: { $0.label == "plan_credits" || $0.label == "bonus_credits" }) {
            return string("usage.period.credits")
        }
        let label = switch window.kind {
        case .monthly: string("usage.period.month")
        case .spending: string("usage.period.spending")
        default: period(minutes: window.windowMinutes) ?? string("usage.period.plan")
        }
        return window.scope.isEmpty ? label : [window.scope, label].joined(separator: " · ")
    }

    /// "Weekly limit 31% used" for one usage window the agent reports (PRV-09).
    public static func usage(_ window: VPUsageWindow) -> String {
        let used = Int(window.usedPercent)
        if window.kind == .spending || (window.kind == .regular && window.windowMinutes <= 0) {
            return [usagePeriod(window), string("usage.used.plain \(used)")].joined(separator: " · ")
        }
        return string("usage.used \(usagePeriod(window)) \(used)")
    }

    /// When a usage window starts over: the time today, else the day.
    public static func usageReset(_ window: VPUsageWindow) -> String? {
        guard window.resetsAtMs > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(window.resetsAtMs) / 1000)
        let text = Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.month().day())
        return string("usage.resets \(text)")
    }

    private static func period(minutes: Int64) -> String? {
        switch minutes {
        case 10080: string("usage.period.week")
        case 1440: string("usage.period.day")
        case let value where value > 0 && value % 1440 == 0: string("usage.period.days \(Int(value / 1440))")
        case let value where value >= 60 && value % 60 == 0: string("usage.period.hours \(Int(value / 60))")
        case let value where value > 0: string("usage.period.minutes \(Int(value))")
        default: nil
        }
    }

    /// Localized display name for an agent.
    public static func driver(_ driver: String) -> String { dynamic("driver.\(driver)", fallback: driver) }

    /// One sentence about an agent, for its card (requirements §5.4).
    public static func agentIntro(_ driver: String) -> String? { optional("agent.intro.\(driver)") }

    /// The subscription or account an agent needs (requirements §5.4).
    public static func agentNeeds(_ driver: String) -> String? { optional("agent.needs.\(driver)") }

    private static func optional(_ key: String) -> String? {
        let value = dynamic(key, fallback: "")
        return value.isEmpty ? nil : value
    }

    public static func mode(_ mode: VPRuntimeMode) -> String {
        switch mode {
        case .supervised: string("mode.supervised")
        case .autoAcceptEdits: string("mode.auto_accept_edits")
        case .auto: string("mode.auto")
        case .fullAccess: string("mode.full_access")
        default: string("mode.supervised")
        }
    }

    public static func risk(_ risk: VPRisk) -> String {
        switch risk {
        case .low: string("risk.low")
        case .medium: string("risk.medium")
        default: string("risk.high")
        }
    }

    /// The default caption beside the agent cursor when the agent gave none (design §5.2.2).
    public static func overlayAction(_ kind: String) -> String {
        switch kind {
        case "click", "dblclick": string("overlay.action.click")
        case "fill", "type": string("overlay.action.fill")
        case "scroll": string("overlay.action.scroll")
        case "drag": string("overlay.action.drag")
        case "select": string("overlay.action.select")
        case "hover": string("overlay.action.hover")
        default: string("overlay.action.pointer")
        }
    }

    public static func requestKind(_ kind: VPRequestKind) -> String {
        switch kind {
        case .commandApproval: string("request.kind.command")
        case .fileChangeApproval: string("request.kind.file_change")
        case .permissionApproval: string("request.kind.permission")
        case .mcpElicitation: string("request.kind.mcp")
        case .question: string("request.kind.question")
        case .gate: string("request.kind.gate")
        case .switchSuggestion: string("request.kind.switch")
        case .browserHandoff: string("request.kind.handoff")
        case .browserSite: string("request.kind.browser_site")
        case .browserPermission: string("request.kind.browser_permission")
        case .surfaceAccess: string("request.kind.surface_access")
        default: string("request.kind.command")
        }
    }

    public static func browserHandoffReason(_ raw: String) -> String {
        switch raw {
        case "signin": string("request.handoff.reason.signin")
        case "captcha": string("request.handoff.reason.captcha")
        case "two_factor": string("request.handoff.reason.two_factor")
        case "device_chooser": string("request.handoff.reason.device_chooser")
        case "confirmation": string("request.handoff.reason.confirmation")
        default: string("request.handoff.reason.other")
        }
    }

    public static func pipelineGate(_ request: VPRuntimeRequest) -> String? {
        guard request.kind == .gate else { return nil }
        switch request.reason {
        case "pipeline.plan": return string("request.pipeline.plan")
        case "pipeline.delivery": return string("request.pipeline.delivery")
        case "pipeline.retry": return string("request.pipeline.retry")
        default: return nil
        }
    }

    public static func decision(_ option: VPDecisionOption) -> String {
        // APR-02. One normalized kind can represent different native scopes,
        // including a persistent grant or a mode switch. Keep the agent's wording.
        let label = option.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty { return HiddenControlVisuals.visualize(label) }
        return switch option.kind {
        case .accept: string("decision.accept")
        case .acceptForSession: string("decision.accept_for_session")
        case .decline: string("decision.decline")
        case .declineForSession: string("decision.decline_for_session")
        case .cancel: string("decision.cancel")
        case .answer: string("decision.answer")
        default: option.id.isEmpty ? string("decision.answer") : HiddenControlVisuals.visualize(option.id)
        }
    }

    /// "What happened" for an error code, with a generic fallback (ONB-14).
    /// Codes whose text names an argument have a variant used when the host
    /// sent that argument; the plain key never contains a placeholder.
    public static func error(_ error: VPVeilError) -> String {
        let detail = error.args["detail"] ?? ""
        let attempt = error.args["attempt"] ?? ""
        let max = error.args["max"] ?? ""
        switch error.code {
        case VPErrorCode.providerNotLoggedIn where error.args["need"] == "model_provider":
            return string("error.provider.model_provider_required")
        case VPErrorCode.providerModelUnavailable where !(error.args["model"] ?? "").isEmpty:
            return string("error.provider.model_unavailable.named \(error.args["model"] ?? "")")
        case VPErrorCode.providerTurnFailed:
            return turnFailedError(error.args)
        // What the CLI wrote to stderr before it went away, when it said anything.
        case VPErrorCode.providerProcessExited where !clamped(detail).isEmpty:
            return string("error.provider.process_exited.detail \(clamped(detail))")
        case VPErrorCode.providerProtocolError where !clamped(detail).isEmpty:
            return string("error.provider.protocol_error.detail \(clamped(detail))")
        case "provider.upstream_retrying":
            let base = detail.isEmpty ? string("error.provider.upstream_retrying") : string("error.provider.upstream_retrying \(detail)")
            let attemptNum = Int(attempt) ?? 0
            let maxNum = Int(max) ?? 0
            if attemptNum > 0 && maxNum > 0 {
                return base + " (\(attemptNum)/\(maxNum))"
            } else if attemptNum > 0 {
                return base + " (" + string("error.provider.upstream_retrying.attempt \(String(attemptNum))") + ")"
            }
            return base
        default:
            return dynamic("error.\(error.code)", fallback: string("error.unknown"))
        }
    }

    private static func turnFailedError(_ args: [String: String]) -> String {
        let message = args["message"]?.replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = args["detail"]?.replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reason = args["reason"]?.replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let chosen: String
        let fromReason: Bool
        if !message.isEmpty {
            chosen = message
            fromReason = false
        } else if !detail.isEmpty {
            chosen = detail
            fromReason = false
        } else {
            chosen = reason
            fromReason = true
        }

        guard !chosen.isEmpty else { return string("error.provider.turn_failed") }
        if fromReason {
            switch chosen.lowercased() {
            case "error", "unknown", "unknown_error", "opencode_error":
                return string("error.provider.turn_failed")
            case "refusal":
                // Older hosts saved the raw ACP stop reason. Allow a more specific localized label.
                let driver = args["driver"] ?? ""
                return dynamic("error.provider.turn_failed.refusal.\(driver)", fallback: string("error.provider.turn_failed.refusal"))
            case "content_filter":
                return string("error.provider.turn_failed.content_filter")
            case "max_tokens", "contextwindowexceeded", "prompt_too_long":
                return string("error.provider.turn_failed.max_tokens")
            case "max_turn_requests", "budget_exhausted":
                return string("error.provider.turn_failed.max_turns")
            case "compact_failed":
                return string("error.provider.turn_failed.compact_failed")
            case "httpconnectionfailed":
                return string("error.provider.turn_failed.connection_failed")
            default:
                break
            }
        }
        return string("error.provider.turn_failed.detail \(clamped(chosen))")
    }

    /// Free text from an agent on one line, short enough for a timeline row.
    private static func clamped(_ text: String) -> String {
        let flat = text.replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > 300 ? String(flat.prefix(300)) + "…" : flat
    }

    public static func recovery(_ action: VPRecoveryAction) -> String? {
        switch action.kind {
        case let .runSetup(setup): string("recovery.run_setup \(driver(setup.driver))")
        case .retry: string("recovery.retry")
        case .doctorFix: string("recovery.doctor")
        default: nil
        }
    }

    /// The localized format for a key, placeholders left in, for views that
    /// lay out their own arguments.
    static func format(_ key: String) -> String { Bundle.module.localizedString(forKey: key, value: nil, table: nil) }

    /// A list joined the way the language of these labels joins lists, not the system's.
    public static func list(_ parts: [String]) -> String {
        let formatter = ListFormatter()
        formatter.locale = Locale(identifier: Bundle.module.preferredLocalizations.first ?? "en")
        return formatter.string(from: parts) ?? parts.joined(separator: ", ")
    }

    /// Reasoning effort as published by the agent; known values are localized.
    public static func effort(_ value: String) -> String { dynamic("effort.\(value)", fallback: value) }

    /// A custom name is scoped to one upstream model. Keep the agent ID in selections.
    public static func effort(_ value: String, model: VPModelInfo?, in provider: VPProviderInstance?) -> String {
        guard let model, !model.providerID.isEmpty,
              let option = provider?.capabilities.modelProviders.first(where: { $0.id == model.providerID && $0.hasCustom }),
              let id = VPModelInfo.upstreamID(model.id, provider: option.id) else { return effort(value) }
        let settings = ModelCapabilities(id: id, custom: option.custom).effective
        guard let name = settings?.effortNames[value], !name.isEmpty else { return effort(value) }
        return name
    }

    /// A processing tier: known ids are localized, others show the agent's name.
    public static func serviceTier(_ tier: VPServiceTier) -> String {
        dynamic("service_tier.\(tier.id)", fallback: tier.displayName.isEmpty ? tier.id : tier.displayName)
    }

    /// The model's agent-published name, or its id.
    public static func model(_ model: VPModelInfo) -> String { model.displayName.isEmpty ? model.id : model.displayName }

    public static func creditMultiplier(_ model: VPModelInfo) -> String? {
        let rate = model.creditMultiplier
        guard model.hasCreditMultiplier, rate.isFinite, rate >= 0 else { return nil }
        // A small positive rate must never appear to be free.
        return rate > 0 && rate < 0.01 ? "\(rate)x" : String(format: "%.2fx", rate)
    }

    /// The model's name without the upstream provider that catalogs append
    /// (`GPT-6 · gateway`). Use where a model is already chosen, so the
    /// provider is no longer needed to tell entries apart.
    public static func modelName(_ model: VPModelInfo) -> String {
        let name = self.model(model)
        if name == model.id, !model.providerID.isEmpty,
           let id = VPModelInfo.upstreamID(name, provider: model.providerID), !id.isEmpty { return id }
        for provider in [model.providerName, model.providerID] where !provider.isEmpty {
            let suffix = " · " + provider
            if name.hasSuffix(suffix), name.count > suffix.count { return String(name.dropLast(suffix.count)) }
        }
        return name
    }

    /// Catalogs may supply the source separately or include it in the title.
    public static func modelWithProvider(_ model: VPModelInfo) -> String {
        let name = modelName(model)
        let source = model.providerName.isEmpty ? model.providerID : model.providerName
        return source.isEmpty || name == source ? name : "\(name) · \(source)"
    }

    /// Short presentation for the composer. Never use this as a selection or search key.
    public static func compactModelName(_ model: VPModelInfo) -> String {
        if model.nonInteractiveApprovals, !model.providerID.isEmpty,
           let id = VPModelInfo.upstreamID(model.id, provider: model.providerID), !id.isEmpty { return id }
        let name = modelName(model)
        if model.id == "default", ["Default (recommended)", "Default", "default"].contains(name) {
            return string("model.default")
        }
        if model.id == "auto", name.lowercased() == "auto" { return string("model.auto") }
        // The multiplier is a usage cost, not a speed claim. Keep both visible.
        if name.hasSuffix("x Usage Cost"),
           let match = name.wholeMatch(of: /(.+) Highspeed ([0-9]+(?:\.[0-9]+)?)x Usage Cost/) {
            return string("model.highspeed_usage \(String(match.1)) \(String(match.2))")
        }
        return name
    }

    /// Human-readable model label for a turn or thread selection: uses the
    /// catalog's display name and appends any active effort and service tier
    /// so raw family-default IDs (such as Devin's `swe-2-1-medium`) never
    /// contradict the chosen effort.
    public static func selectionModel(_ selection: VPModelSelection, in provider: VPProviderInstance?, fallbackDriver: String = "") -> String {
        let catalogModel = ModelCatalog.model(of: selection, in: provider)
        let rawModel = selection.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName: String
        if let catalogModel {
            baseName = modelName(catalogModel)
        } else if !rawModel.isEmpty {
            baseName = rawModel
        } else if !fallbackDriver.isEmpty {
            return driver(fallbackDriver)
        } else {
            return ""
        }
        var parts = [baseName]
        if let effort = ModelCatalog.effort(of: selection, model: catalogModel), !effort.isEmpty {
            parts.append(self.effort(effort, model: catalogModel, in: provider))
        }
        let tierID = ModelCatalog.serviceTier(of: selection, model: catalogModel)
        if !tierID.isEmpty, let tier = catalogModel?.serviceTiers.first(where: { $0.id == tierID }) {
            parts.append(serviceTier(tier))
        }
        return parts.joined(separator: " ")
    }

    /// The user's name for an agent instance, else the agent's own name.
    public static func instance(_ provider: VPProviderInstance) -> String {
        provider.displayName.isEmpty ? driver(provider.driver) : provider.displayName
    }

    public static func title(_ thread: VPThreadSummary) -> String { thread.title.isEmpty ? string("thread.untitled") : thread.title }

    public static func duration(milliseconds: Int64, minimumOneSecond: Bool = false) -> String {
        let locale = Locale(identifier: Bundle.module.preferredLocalizations.first ?? "en")
        let seconds: Int64 = if minimumOneSecond && milliseconds > 0 {
            max(1, Int64((Double(milliseconds) / 1000).rounded()))
        } else {
            max(0, milliseconds / 1000)
        }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2).locale(locale))
    }

    /// Formats an elapsed recording clock as `MM:SS` (or `H:MM:SS` once an hour has elapsed).
    public static func recordingClock(startedAtMs: Int64, now: Date = Date()) -> String {
        guard startedAtMs > 0 else { return "00:00" }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let totalSeconds = max(0, Int((nowMs - startedAtMs) / 1000))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

extension VPThreadStatus {
    /// Display tint: attention, progress or rest.
    public var tint: Color {
        switch self {
        case .waitingApproval, .waitingAnswer, .waitingGate, .cannotRun, .interrupted: .orange
        case .failed, .limited: .red
        case .starting, .running, .queued, .preparing: .blue
        case .waitingHandback: .purple
        default: .secondary
        }
    }

    public var isActive: Bool {
        switch self {
        case .starting, .running, .queued, .preparing, .waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback: true
        default: false
        }
    }
}
