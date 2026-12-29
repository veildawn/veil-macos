import SwiftUI
import VeilProtocol
import VeilUI

extension UsageMetrics {
    static func composerPercent(_ remaining: Double) -> String {
        if remaining > 0 && remaining < 1 {
            return String(localized: "composer.context.less_than \(formatPercent(1))")
        }
        return formatPercent(remaining, maxFractionDigits: 1)
    }
}

/// A single account in the composer. The menu bar keeps its denser, multi-account layout.
struct ComposerQuotaCard: View {
    let provider: VPProviderInstance
    let account: VPAccountInfo
    let now: Date
    let showingBack: Bool

    private var name: String { VeilLabels.instance(provider) }

    private static let danger = Color(red: 1, green: 0.66, blue: 0.64)
    private static let caution = Color(red: 1, green: 0.83, blue: 0.52)

    var body: some View {
        let stock = QuotaCardStock(account: account)
        QuotaCardViewport(active: !showingBack) {
            details(accent: stock.foil).background { stock }
        }
        .modifier(QuotaCardSurface(foil: stock.foil, showingBack: showingBack) {
            reverse(stock: stock)
        })
    }

    private func reverse(stock: QuotaCardStock) -> some View {
        let breakdown = VStack(alignment: .leading, spacing: 12) {
            if account.usage.isEmpty { holder }
            ForEach(account.usage.indices, id: \.self) { index in
                if index > 0 { Rectangle().fill(.white.opacity(0.16)).frame(height: 0.5) }
                usageBreakdown(account.usage[index], foil: stock.foil)
            }
            balance(tint: stock.foil)
        }
        .font(.system(size: 12, weight: .medium))
        .monospacedDigit()
        .padding(17)
        .fixedSize(horizontal: false, vertical: true)

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(verbatim: name).font(.system(size: 13, weight: .bold))
                Spacer(minLength: 0)
                subtitle
            }
            .lineLimit(1)
            .padding(.horizontal, 17)
            .frame(height: 34)
            .background(LinearGradient(colors: [.black, .black.opacity(0.65), .black],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            .padding(.top, 14)
            .accessibilityElement(children: .combine)
            QuotaCardViewport(active: showingBack) { breakdown }
                .frame(maxHeight: .infinity)
        }
        .foregroundStyle(.white)
        .background { stock.reverse }
    }

    private func usageBreakdown(_ window: VPUsageWindow, foil: Color) -> some View {
        let used = UsageMetrics.usedPercent(window)
        let tint = used >= 100 ? Self.danger : used >= 85 ? Self.caution : foil
        let reset = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                let period = Text(verbatim: VeilLabels.usagePeriod(window)).fontWeight(.semibold)
                if reset > now, let elapsed = UsageMetrics.cycleElapsedPercent(window, now: now) {
                    let cycle = Text("usage.pace.elapsed \(UsageMetrics.formatPercent(elapsed, maxFractionDigits: 0))")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.78))
                    periodLabel(period, detail: cycle)
                } else {
                    period
                }
                Spacer(minLength: 4)
                Text("usage.used \(UsageMetrics.formatPercent(used, maxFractionDigits: 2))")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .fixedSize()
            }
            let hasUsedAmount = !window.usedAmount.isEmpty
            let amount = hasUsedAmount ? window.usedAmount : window.remainingAmount
            if !amount.isEmpty {
                let ratio = [amount, window.limitAmount].filter { !$0.isEmpty }.joined(separator: " / ")
                let formatted = VeilLabels.creditAmount(ratio)
                if hasUsedAmount {
                    Text("usage.used \(formatted)")
                } else {
                    Text("usage.remaining \(formatted)")
                }
            }
            ForEach(window.details.indices, id: \.self) { index in
                let detail = window.details[index]
                HStack {
                    Text(verbatim: VeilLabels.creditPool(detail.label))
                    Spacer()
                    if account.layout == .creditVault {
                        Text("usage.remaining \(VeilLabels.creditAmount(detail.value))")
                    } else {
                        Text(verbatim: detail.value)
                    }
                }
            }
            if window.resetsAtMs > 0 {
                let timestamp = reset.formatted(.dateTime.month().day().hour().minute())
                Label("usage.resets \(timestamp)", systemImage: "clock")
                    .foregroundStyle(reset <= now ? Self.caution : .white.opacity(0.82))
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func balance(tint: Color) -> some View {
        if account.hasCredits {
            HStack(alignment: .firstTextBaseline) {
                Text("usage.balance")
                Spacer()
                Text(verbatim: VeilLabels.creditBalance(account.credits))
                    .font(.system(size: account.usage.isEmpty ? 21 : 14, weight: .semibold))
                    .foregroundStyle(UsageMetrics.isZeroBalance(account.credits) ? Self.danger : tint)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func details(accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            issuer
            holder
            VStack(alignment: .leading, spacing: 10) {
                balance(tint: .white)
                ForEach(account.usage.indices, id: \.self) { index in
                    windowRow(account.usage[index], accent: accent)
                }
            }
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .bottomLeading)
            .padding(.top, 18)
        }
        .padding(17)
        .foregroundStyle(.white)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var issuer: some View {
        VStack(alignment: .leading, spacing: 0) {
            let title = Text(verbatim: name).font(.system(size: 19, weight: .bold))
            ViewThatFits(in: .horizontal) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        title
                        status
                    }
                    subtitle
                }
                .fixedSize()
                VStack(alignment: .leading, spacing: 3) {
                    title
                    subtitle
                    status
                }
            }
            .padding(.trailing, 100)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .topLeading)

            HStack(spacing: 12) {
                QuotaCardChip()
                if account.resetCredits.availableCount > 0 {
                    Text("usage.reset_credits.count \(Int(account.resetCredits.availableCount))")
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .padding(.trailing, 100)
            .padding(.top, 13)
        }
        .overlay(alignment: .topTrailing) {
            AgentLogo(provider.driver, size: 44)
                .foregroundStyle(.black)
                .shadow(color: .white.opacity(0.65), radius: 0, y: 0.5)
                .modifier(QuotaCardRelief(depth: 2.4))
                .padding(.trailing, 5)
        }
        .accessibilityElement(children: .combine)
    }

    private var subtitle: some View {
        Text(verbatim: VeilLabels.usagePlan(account, instance: provider))
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.85))
    }

    @ViewBuilder private var status: some View {
        let label: Text? = switch UsageMetrics.severity(for: account, now: now) {
        case .noSubscription: Text("usage.status.no_subscription")
        case .exhausted: Text("usage.status.exhausted").foregroundStyle(Self.danger)
        case .warning: Text("usage.status.warning").foregroundStyle(Self.caution)
        case .pastReset: Text("usage.status.past_reset").foregroundStyle(Self.caution)
        default: nil
        }
        if let label {
            label.font(.system(size: 10.5, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.black.opacity(0.45), in: Capsule())
                .fixedSize()
        }
    }

    @ViewBuilder private var holder: some View {
        let identity = account.accountName
        let workspace = account.workspaceName
        let fields = [identity == name ? "" : identity, workspace == identity ? "" : workspace].filter { !$0.isEmpty }
        if !fields.isEmpty {
            ViewThatFits(in: .horizontal) {
                Text(verbatim: fields.joined(separator: " · "))
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .tracking(0.55)
                    .fixedSize()
                Text(verbatim: fields.joined(separator: "\n"))
                    .font(.system(size: 12, weight: .medium))
            }
            .shadow(color: .black.opacity(0.5), radius: 0.5, y: 1)
            .padding(.top, 13)
        }
    }

    private func periodLabel(_ period: Text, detail: Text) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                period
                detail
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 3) {
                period
                detail
            }
        }
    }

    private func windowRow(_ window: VPUsageWindow, accent: Color) -> some View {
        let remaining = UsageMetrics.remainingPercent(window)
        let tint = remaining == 0 ? Self.danger : remaining <= 15 ? Self.caution : Color.white
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                let period = Text(verbatim: VeilLabels.usagePeriod(window))
                if window.resetsAtMs > 0 {
                    let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                    let formatted = UsageMetrics.formatShortReset(date, now: now)
                    let reset = (date <= now ? Text(verbatim: formatted) : Text("usage.resets \(formatted)"))
                        .font(.system(size: 11))
                        .foregroundStyle(date <= now ? Self.caution : .white.opacity(0.8))
                    periodLabel(period, detail: reset)
                } else {
                    period
                }
                Spacer(minLength: 0)
                Text("usage.remaining \(UsageMetrics.composerPercent(remaining))")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .fixedSize()
            }
            Capsule().fill(.white.opacity(0.2))
                .frame(height: 5)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule().fill(remaining <= 15 ? tint : accent)
                            .frame(width: remaining > 0 ? max(1.5, proxy.size.width * min(remaining / 100, 1)) : 0)
                    }
                }
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}
