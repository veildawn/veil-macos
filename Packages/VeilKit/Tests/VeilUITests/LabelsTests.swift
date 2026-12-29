import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilUI

@Suite struct LabelsTests {
    @Test func modelRatesKeepZeroSeparateFromUnknownAndPreserveSmallPrices() {
        var model = VPModelInfo()
        #expect(VeilLabels.creditMultiplier(model) == nil)
        for (value, expected) in [(0.0, "0.00x"), (0.1, "0.10x"), (1.56, "1.56x"), (0.002, "0.002x")] {
            model.creditMultiplier = value
            #expect(VeilLabels.creditMultiplier(model) == expected)
        }
        model.creditMultiplier = -1
        #expect(VeilLabels.creditMultiplier(model) == nil)
    }

    @Test func usageShowsTheCurrentMembershipWithoutInternalAccountCodes() {
        var instance = VPProviderInstance.with {
            $0.account.kind = "chatgpt"
            $0.account.plan = "plus"
            $0.account.accountName = "first"
        }
        #expect(VeilLabels.usagePlan(nil, instance: instance) == "ChatGPT Plus")
        var account = VPAccountInfo.with { $0.kind = "chatgpt"; $0.plan = "PRO" }
        #expect(VeilLabels.usagePlan(account, instance: instance) == "ChatGPT Pro")
        account.plan = ""
        account.accountName = "second"
        #expect(VeilLabels.usagePlan(account, instance: instance) == VeilLabels.string("usage.plan.unreported"))
        instance = VPProviderInstance()
        account.kind = ""
        account.plan = "x_premium"
        #expect(VeilLabels.usagePlan(account, instance: instance) == "X Premium")
        account.plan = "x_premium_plus"
        #expect(VeilLabels.usagePlan(account, instance: instance) == "X Premium+")
        account.kind = "opencode_go"
        account.plan = "go"
        #expect(VeilLabels.usagePlan(account, instance: instance) == "Go")
        account.kind = "api_key"
        account.plan = ""
        #expect(VeilLabels.usagePlan(account, instance: instance) == VeilLabels.string("account.kind.api_key"))
    }

    @Test func membershipLabelsHideLoginCodesAndRedundantPlanNames() {
        for (kind, oldPlan) in [
            ("trae_personal", "Personal"), ("trae_enterprise", "Enterprise"),
            ("trae_employee", "Employee"), ("trae_private_deployment", "Private Deployment"), ("trae", "")
        ] {
            let title = VeilLabels.dynamic("account.membership.\(kind)", fallback: "")
            #expect(!title.isEmpty && !title.contains(kind))
            let account = VPAccountInfo.with { $0.kind = kind }
            let instance = VPProviderInstance.with { $0.account.kind = kind; $0.account.plan = oldPlan }
            #expect(VeilLabels.account(account) == title)
            #expect(VeilLabels.account(instance.account) == title)
            #expect(VeilLabels.usagePlan(nil, instance: instance) == title)
            #expect(VeilLabels.usagePlan(account, instance: instance) == title)
        }
    }

    @Test func usageProviderShowsReportedTitleOrProductWithoutCurrency() {
        var account = VPAccountInfo.with { $0.kind = "provider_plan"; $0.plan = "  Max Plus  " }
        #expect(VeilLabels.usagePlan(account, kind: .minimaxPlanCN) == "Max Plus")
        account.plan = "pro_plus"
        #expect(VeilLabels.usagePlan(account, kind: .zhipuCN) == "Pro+")
        account.plan = ""
        #expect(VeilLabels.usagePlan(account, kind: .minimaxPlanGlobal) == "Coding Plan")
        #expect(VeilLabels.usagePlan(account, kind: .mimoTokenPlan) == "Token Plan")
        #expect(VeilLabels.usagePlan(account, kind: .kimiCodingPlanCN) == "Kimi Code")
        account.kind = "provider_balance"
        account.plan = "CNY"
        let wallet = VeilLabels.string("usage.plan.payAsYouGo")
        #expect(VeilLabels.usagePlan(account, kind: .zhipuCN) == wallet)
        #expect(VeilLabels.usagePlan(account, kind: .deepseekAPI) == wallet)
        #expect(!wallet.hasPrefix("usage."))
    }

    @Test func installationAndUpdateUseDistinctLabels() {
        let installing = VeilLabels.installingAgent(isInstall: true)
        let updating = VeilLabels.installingAgent(isInstall: false)
        let installer = VeilLabels.reportedVersion(isInstall: true)
        let updater = VeilLabels.reportedVersion(isInstall: false)
        #expect(installing == VeilLabels.string("install.installing"))
        #expect(updating == VeilLabels.string("update.installing"))
        #expect(installer == VeilLabels.string("install.reported"))
        #expect(updater == VeilLabels.string("update.reported"))
        #expect(installing != updating && installer != updater)
        for label in [installing, updating, installer, updater] {
            #expect(!label.isEmpty && !label.hasPrefix("install.") && !label.hasPrefix("update."))
        }
    }

    @Test func receiptKindsAreLabelsInsteadOfPrompts() {
        for kind in VPRequestKind.allCases {
            let label = VeilLabels.receiptKind(kind)
            #expect(!label.isEmpty && !label.contains(".kind."))
            #expect(!label.contains("?") && !label.contains("？"))
        }
    }

    @Test func handoffSummaryNamesOnlyTheResultsActuallyCarried() {
        let errors = VeilLabels.string("switch.part.errors \(1)")
        let commands = VeilLabels.string("switch.part.commands \(2)")
        #expect(!errors.contains("switch.part.") && !errors.contains("%"))
        let failure = AgentSwitchRowView.handoffSummary(["mode": "full", "commands": "0", "errors": "1"])
        #expect(failure == VeilLabels.string("switch.carried \(errors)"))
        let mixed = AgentSwitchRowView.handoffSummary(["mode": "resumed", "commands": "2", "errors": "1"])
        #expect(mixed == VeilLabels.string("switch.resumed \(VeilLabels.list([commands, errors]))"))
        let ordinary = AgentSwitchRowView.handoffSummary(["mode": "full", "commands": "2", "errors": "0"])
        #expect(ordinary == VeilLabels.string("switch.carried \(commands)"))
        let withFiles = AgentSwitchRowView.handoffSummary(["mode": "full", "attachments": "2", "attachments_omitted": "1"])
        #expect(withFiles.contains(VeilLabels.string("switch.part.attachments \(2)")))
        #expect(withFiles.contains(VeilLabels.string("switch.part.attachments_omitted \(1)")))
        #expect(!withFiles.contains("switch.part."))
        let partial = VeilLabels.string("switch.part.partial \(2)")
        #expect(!partial.contains("switch.part.") && !partial.contains("%"))
        let preview = AgentSwitchRowView.handoffSummary(["mode": "resumed", "messages": "3", "partial": "2", "omitted": "1"])
        #expect(preview.contains(partial))
        #expect(preview.contains(VeilLabels.string("switch.part.omitted \(1)")))
    }

    @Test func deferredHandoffSummaryExplainsTheNextMessage() {
        let text = AgentSwitchRowView.handoffSummary(["deferred": "1"])
        #expect(text == VeilLabels.string("switch.deferred"))
        #expect(!text.isEmpty && !text.contains("switch.deferred"))
    }

    @Test func everyThreadStatusHasALabel() {
        let unknown = VeilLabels.string("thread.status.unknown")
        for status in VPThreadStatus.allCases where status != .unspecified {
            #expect(VeilLabels.status(status) != unknown, "\(status)")
            #expect(!VeilLabels.status(status).contains("."), "\(status) shows a raw key")
        }
    }

    @Test func everyErrorCodeIsLocalized() {
        let generic = VeilLabels.string("error.unknown")
        for code in ["thread.not_found", "provider.not_logged_in", "turn.interrupted_by_restart", "auth.not_authorized"] {
            #expect(VeilLabels.error(VPVeilError(code: code)) != generic, "\(code)")
        }
        #expect(VeilLabels.error(VPVeilError(code: "future.code")) == generic)
    }

    @Test func errorArgumentsFillTheirTemplateAndNeverLeakPlaceholders() {
        let named = VeilLabels.error(VPVeilError(code: "provider.model_unavailable", args: ["driver": "codex", "model": "gpt-6.2-astra"]))
        #expect(named.contains("gpt-6.2-astra"))
        let plain = VeilLabels.error(VPVeilError(code: "provider.model_unavailable", args: ["driver": "codex", "model": ""]))
        #expect(!plain.contains("%"))
        #expect(plain != VeilLabels.string("error.unknown"))
    }

    /// The host attaches what a CLI said before it died; the label shows it on
    /// one line and falls back to the plain text when there is nothing.
    @Test func exitAndProtocolErrorsShowTheAgentsOwnWords() {
        let plainExit = VeilLabels.error(VPVeilError(code: "provider.process_exited", args: ["driver": "kimi", "status": "1"]))
        #expect(plainExit == VeilLabels.string("error.provider.process_exited"))

        let exit = VeilLabels.error(VPVeilError(code: "provider.process_exited",
                                                args: ["driver": "kimi", "status": "1", "detail": "Error: config is not valid TOML\n  at line 3"]))
        #expect(exit.contains("Error: config is not valid TOML at line 3"))
        #expect(!exit.contains("%") && !exit.contains("\n"))
        #expect(exit != plainExit)

        let handshake = VeilLabels.error(VPVeilError(code: "provider.protocol_error",
                                                     args: ["driver": "grok", "step": "initialize", "detail": "unknown subcommand 'acp'"]))
        #expect(handshake.contains("unknown subcommand 'acp'"))
        #expect(VeilLabels.error(VPVeilError(code: "provider.protocol_error", args: ["detail": "   "]))
            == VeilLabels.string("error.provider.protocol_error"))

        let long = VeilLabels.error(VPVeilError(code: "provider.process_exited", args: ["detail": String(repeating: "x", count: 900)]))
        #expect(long.count < 400)
    }

    @Test func driversArePlainNames() {
        #expect(VeilLabels.driver("codex") == "Codex")
        #expect(VeilLabels.driver("someday") == "someday")
    }

    @Test func creditsDistinguishZeroUnlimitedAndAvailabilityOnly() {
        var credits = VPCreditBalance.with { $0.amount = "0" }
        #expect(VeilLabels.creditBalance(credits) == "0")
        credits.unlimited = true
        #expect(VeilLabels.creditBalance(credits) == VeilLabels.string("usage.credit.unlimited"))
        credits = .init()
        #expect(VeilLabels.creditBalance(credits) == VeilLabels.string("usage.credit.none"))
        credits.available = true
        #expect(VeilLabels.creditBalance(credits) == VeilLabels.string("usage.credit.available"))
    }

    @Test func creditPoolsAndMembershipHaveDisplayLabels() {
        let account = VPAccountInfo.with { $0.kind = "workbuddy"; $0.plan = "flagship" }
        #expect(VeilLabels.account(account).contains("WorkBuddy"))
        #expect(VeilLabels.account(account).contains(VeilLabels.string("account.plan.flagship")))
        for code in ["plan_credits", "bonus_credits"] {
            let window = VPUsageWindow.with { $0.details = [.with { $0.label = code }] }
            #expect(VeilLabels.usagePeriod(window) == VeilLabels.string("usage.period.credits"))
            #expect(VeilLabels.creditPool(code) != code)
            #expect(!VeilLabels.creditPool(code).hasPrefix("usage."))
        }
        #expect(VeilLabels.creditPool("Other") == "Other")
        let left = VeilLabels.creditBalance(.with { $0.amount = "1234.56" })
        let right = VeilLabels.creditBalance(.with { $0.amount = "4000" })
        #expect(VeilLabels.creditAmount("1234.56 / 4000") == "\(left) / \(right)")
        #expect(VeilLabels.creditAmount("5 ACU") == "5 ACU")
    }

    @Test func quotaLabelsIncludeScopeAndCalendarPeriods() {
        var window = VPUsageWindow.with { $0.windowMinutes = 30; $0.scope = "Fast" }
        #expect(VeilLabels.usagePeriod(window).contains("30"))
        #expect(VeilLabels.usage(window).contains("Fast"))
        window.kind = .monthly
        #expect(VeilLabels.usagePeriod(window).contains(VeilLabels.string("usage.period.month")))
        window.kind = .spending
        #expect(VeilLabels.usagePeriod(window).contains(VeilLabels.string("usage.period.spending")))
        #expect(VeilLabels.usageReset(window) == nil)
    }

    @Test func versionManagerAndUpstreamRetryWithoutArgsFormatCleanly() {
        #expect(VeilLabels.installSource(.versionManager) == VeilLabels.string("install_source.version_manager"))
        let retry = VeilLabels.error(VPVeilError(code: "provider.upstream_retrying"))
        #expect(!retry.contains("(/)"))
        #expect(!retry.contains("%"))
    }

    @Test func durationFormatsSecondsSubSecondsAndMinutes() {
        let zero = VeilLabels.duration(milliseconds: 0)
        let subSecond = VeilLabels.duration(milliseconds: 200, minimumOneSecond: true)
        let fiveSec = VeilLabels.duration(milliseconds: 5_200)
        let overMinute = VeilLabels.duration(milliseconds: 75_000)
        #expect(!zero.isEmpty)
        #expect(subSecond != zero)
        #expect(fiveSec.contains("5"))
        #expect(overMinute.contains("1") && overMinute.contains("15"))
    }

    @Test func knownEffortsAreLocalized() {
        for level in ["default", "none", "off", "on", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"] {
            let label = VeilLabels.effort(level)
            #expect(!label.isEmpty && label != level && !label.hasPrefix("effort."), "Expected localization for effort.\(level)")
        }
        #expect(VeilLabels.effort("custom_level") == "custom_level")
    }

    @Test(arguments: ["veil-test/vendor/model", #"["veil-test","vendor/model"]"#])
    func effortNamesAreScopedToTheSelectedModel(_ id: String) {
        let model = VPModelInfo.with {
            $0.id = id
            $0.providerID = "veil-test"
            $0.displayName = "Demo"
            $0.efforts = ["low", "high"]
        }
        let provider = VPProviderInstance.with {
            $0.models = [model]
            $0.capabilities.modelProviders = [.with {
                $0.id = "veil-test"
                $0.custom.models = [.with {
                    $0.id = "vendor/model"
                    $0.effortNames = ["high": "深度推理"]
                    $0.effortValues = ["high": "deep"]
                }]
            }]
        }
        let selection = VPModelSelection.with {
            $0.model = id
            $0.options = [VPSelectionOption.effort: "high"]
        }
        #expect(VeilLabels.selectionModel(selection, in: provider) == "Demo 深度推理")
        var preset = provider
        preset.capabilities.modelProviders[0].custom.presets = [.with {
            $0.settings.id = "vendor/model"
            $0.settings.effortNames = ["high": "preset", "low": "extra"]
        }]
        #expect(VeilLabels.effort("high", model: model, in: preset) == "深度推理")
        #expect(VeilLabels.effort("low", model: model, in: preset) == VeilLabels.effort("low"))
        preset.capabilities.modelProviders[0].custom.models = []
        #expect(VeilLabels.effort("high", model: model, in: preset) == "preset")
        #expect(VeilLabels.effort("low", model: model, in: provider) == VeilLabels.effort("low"))
        var other = model
        other.id = "veil-test/other"
        #expect(VeilLabels.effort("high", model: other, in: provider) == VeilLabels.effort("high"))
    }

    @Test func selectionModelUsesDisplayNameAndEffortInsteadOfRawVariantID() {
        let tier = VPServiceTier.with {
            $0.id = "priority"
            $0.displayName = "Fast"
        }
        let model = VPModelInfo.with {
            $0.id = "swe-2-1-medium"
            $0.displayName = "SWE-2.1"
            $0.efforts = ["low", "medium", "high", "xhigh", "max"]
            $0.defaultEffort = "medium"
            $0.serviceTiers = [tier]
        }
        let provider = VPProviderInstance.with {
            $0.id = "pin_devin"
            $0.driver = "devin"
            $0.models = [model]
        }
        let selection = VPModelSelection.with {
            $0.instanceID = "pin_devin"
            $0.model = "swe-2-1-medium"
            $0.options = [VPSelectionOption.effort: "max"]
        }
        let formatted = VeilLabels.selectionModel(selection, in: provider)
        #expect(formatted == "SWE-2.1 \(VeilLabels.effort("max"))")
        #expect(!formatted.contains("medium"))

        let withTier = VPModelSelection.with {
            $0.instanceID = "pin_devin"
            $0.model = "swe-2-1-medium"
            $0.options = [VPSelectionOption.effort: "max", VPSelectionOption.serviceTier: "priority"]
        }
        #expect(VeilLabels.selectionModel(withTier, in: provider) == "SWE-2.1 \(VeilLabels.effort("max")) \(VeilLabels.serviceTier(tier))")

        // Missing provider falls back to raw model + effort.
        #expect(VeilLabels.selectionModel(selection, in: nil) == "swe-2-1-medium \(VeilLabels.effort("max"))")

        // Empty model falls back to driver label when fallbackDriver is provided.
        let empty = VPModelSelection.with { $0.instanceID = "pin_devin" }
        #expect(VeilLabels.selectionModel(empty, in: nil, fallbackDriver: "devin") == VeilLabels.driver("devin"))
    }

    @Test func chosenModelDropsTheUpstreamProviderSuffix() {
        let model = VPModelInfo.with {
            $0.id = "veil-test/gpt-6"
            $0.displayName = "GPT-6 · veil-test"
            $0.providerID = "veil-test"
            $0.providerName = "veil-test"
        }
        let provider = VPProviderInstance.with { $0.id = "pin_pi"; $0.driver = "pi"; $0.models = [model] }
        let selection = VPModelSelection.with { $0.instanceID = "pin_pi"; $0.model = model.id }
        #expect(VeilLabels.model(model) == "GPT-6 · veil-test")
        #expect(VeilLabels.modelName(model) == "GPT-6")
        #expect(VeilLabels.selectionModel(selection, in: provider) == "GPT-6")
        let plain = VPModelInfo.with { $0.id = "gpt-6"; $0.displayName = "GPT-6" }
        #expect(VeilLabels.modelName(plain) == "GPT-6")
    }

    @Test func savedOpenCodeRefusalUsesTheContentFilterLabel() {
        let saved = VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["driver": "opencode", "reason": "refusal"])
        #expect(VeilLabels.error(saved) == VeilLabels.string("error.provider.turn_failed.content_filter"))
    }

    @Test func workspaceRoutingFailureUsesLocalizedConnectionError() {
        let message = "workspace routing discovery failed"
        let expected = VeilLabels.string("error.provider.turn_failed.connection_failed")
        for args in [
            ["driver": "codex", "reason": "other", "message": message],
            ["detail": " Workspace routing\n discovery failed. "],
            ["reason": message]
        ] {
            #expect(VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: args)) == expected)
        }

        let diagnostic = "\(message): HTTP 403"
        let error = VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["message": diagnostic])
        #expect(VeilLabels.error(error).contains(diagnostic))
    }

    @Test func agentsShareLocalizedRequestFailuresAndPreserveCodes() {
        let disconnected = VeilLabels.string("error.provider.turn_failed.disconnected")
        let connection = VeilLabels.string("error.provider.turn_failed.connection_failed")
        let unavailable = VeilLabels.string("error.provider.turn_failed.unavailable")
        let timeout = VeilLabels.string("error.provider.turn_failed.timeout")
        let cases = [
            ("opencode", "reason", "Cannot connect to API: ECONNRESET", "\(disconnected) (ECONNRESET)"),
            ("opencode", "reason", "Cannot connect to API: ECONNRESET: The socket connection was closed unexpectedly.", "\(disconnected) (ECONNRESET)"),
            ("opencode", "message", "Internal server error (500)", "\(unavailable) (HTTP 500)"),
            ("opencode", "reason", "The model provider failed the request (HTTP 502).", "\(unavailable) (HTTP 502)"),
            ("pi", "reason", "529 overloaded", "\(unavailable) (HTTP 529)"),
            ("pi", "reason", "TypeError: fetch failed", connection),
            ("claude", "reason", "API Error: Connection error.", connection),
            ("claude", "reason", "API Error: Request timed out.", timeout),
            ("kimi", "message", "All connection attempts failed", connection),
            ("grok", "message", "request error: error sending request for url (https://api.example.com): client error (Connect): Broken pipe (os error 32)", disconnected),
            ("kiro", "message", "Internal error — connect ETIMEDOUT", "\(timeout) (ETIMEDOUT)"),
            ("zcode", "message", "getaddrinfo ENOTFOUND api.example.com", "\(VeilLabels.string("error.provider.turn_failed.dns_failed")) (ENOTFOUND)"),
            ("dsh", "message", "HTTP 403 Forbidden", "\(VeilLabels.string("error.provider.turn_failed.forbidden")) (HTTP 403)"),
            ("devin", "detail", "Invalid API key", VeilLabels.string("error.provider.turn_failed.authentication")),
            ("codex", "message", "error sending request for url (https://api.example.com/v1)", connection)
        ]
        for (driver, field, raw, expected) in cases {
            let error = VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["driver": driver, field: raw])
            #expect(VeilLabels.error(error) == expected, "\(driver) \(raw)")
        }
    }

    @Test func requestErrorsKeepUnrecognizedDiagnostics() {
        for raw in ["Tool failed: fetch failed", "HTTP 403: access denied by policy", "timeout in build script",
                    "Error: config is not valid TOML", "Cannot connect to API: custom proxy rejected the request"] {
            let error = VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["message": raw])
            #expect(VeilLabels.error(error).contains(raw))
            #expect(VeilLabels.retryDetail(raw) == raw)
        }
    }

    @Test func turnFailedIncludesDetailAndTranslatesKnownReasons() {
        let prefersMessage = VeilLabels.error(VPVeilError(
            code: VPErrorCode.providerTurnFailed,
            args: ["driver": "codex", "reason": "httpConnectionFailed", "message": "TLS handshake failed"]
        ))
        #expect(prefersMessage == VeilLabels.string("error.provider.turn_failed.tls_failed"))
        #expect(!prefersMessage.contains("httpConnectionFailed"))

        let base = VeilLabels.string("error.provider.turn_failed")
        for noise in ["error", "unknown", "unknown_error", "opencode_error"] {
            #expect(VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": noise])) == base)
        }

        let refusal = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": "refusal"]))
        #expect(refusal == VeilLabels.string("error.provider.turn_failed.refusal"))
        let filtered = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": "content_filter"]))
        #expect(filtered == VeilLabels.string("error.provider.turn_failed.content_filter"))
        #expect(filtered != base && filtered != refusal)
        let maxTokens = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": "max_tokens"]))
        #expect(maxTokens == VeilLabels.string("error.provider.turn_failed.max_tokens"))
        let compact = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": "compact_failed"]))
        #expect(compact == VeilLabels.string("error.provider.turn_failed.compact_failed"))
        let conn = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": "httpConnectionFailed"]))
        #expect(conn == VeilLabels.string("error.provider.turn_failed.connection_failed"))

        let longMsg = String(repeating: "a", count: 350)
        let clamped = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": longMsg]))
        #expect(clamped.contains("…"))
        #expect(!clamped.contains(longMsg))
    }

    @Test func upstreamRetryingFormatsWithOrWithoutMax() {
        let zeroMax = VeilLabels.error(VPVeilError(
            code: "provider.upstream_retrying",
            args: ["attempt": "2", "max": "0", "detail": "ECONNRESET"]
        ))
        #expect(!zeroMax.contains("/0"))
        #expect(zeroMax.contains("2"))
        #expect(zeroMax.contains("ECONNRESET"))
        #expect(zeroMax.contains(VeilLabels.string("error.provider.turn_failed.disconnected")))

        let noMax = VeilLabels.error(VPVeilError(
            code: "provider.upstream_retrying",
            args: ["attempt": "2", "detail": "ECONNRESET"]
        ))
        #expect(noMax.contains("2"))
        #expect(!noMax.contains("/"))

        let bounded = VeilLabels.error(VPVeilError(
            code: "provider.upstream_retrying",
            args: ["attempt": "2", "max": "3", "detail": "timeout"]
        ))
        #expect(bounded.contains("(2/3)"))
        #expect(bounded.contains(VeilLabels.string("retry.timeout")))
        #expect(VeilLabels.retryDetail("API Error: Connection error.") == VeilLabels.string("retry.connection_failed"))
        #expect(VeilLabels.retryDetail("429 Too Many Requests") == "\(VeilLabels.string("error.provider.turn_failed.throttled")) (HTTP 429)")
    }
}
