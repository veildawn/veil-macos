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

    private var name: String { VeilLabels.instance(provider) }

    private var plan: String {
        let driver = VeilLabels.driver(provider.driver)
        // Omit a raw kind code when the issuer and plan already say the same thing.
        var subscription = account
        if subscription.kind == "\(provider.driver)_\(subscription.plan)" {
            subscription.kind = ""
        }
        return [name.localizedStandardContains(driver) ? "" : driver, VeilLabels.account(subscription)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
    private static let danger = Color(red: 1, green: 0.66, blue: 0.64)
    private static let caution = Color(red: 1, green: 0.83, blue: 0.52)

    var body: some View {
        let stock = QuotaCardStock(account: account)
        VStack(alignment: .leading, spacing: 0) {
            issuer
            holder
            VStack(alignment: .leading, spacing: 10) {
                if account.hasCredits {
                    HStack(alignment: .firstTextBaseline) {
                        Text("usage.balance")
                        Spacer()
                        Text(verbatim: VeilLabels.creditBalance(account.credits))
                            .font(.system(size: account.usage.isEmpty ? 21 : 14, weight: .semibold))
                            .foregroundStyle(UsageMetrics.isZeroBalance(account.credits) ? Self.danger : .white)
                    }
                    .accessibilityElement(children: .combine)
                }
                ForEach(account.usage.indices, id: \.self) { index in
                    windowRow(account.usage[index], accent: stock.foil)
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
        .background { stock }
        .clipShape(Self.shape)
        .overlay {
            let rim = LinearGradient(colors: [.white.opacity(0.45), .clear, .white.opacity(0.2)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing)
            Self.shape.strokeBorder(rim, lineWidth: 0.8)
        }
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
                .padding(.trailing, 5)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var subtitle: some View {
        let text = plan
        if !text.isEmpty {
            Text(verbatim: text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
        }
    }

    @ViewBuilder private var status: some View {
        let label: Text? = switch UsageMetrics.severity(for: account, now: now) {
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
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            period
                            reset
                        }
                        .fixedSize()
                        VStack(alignment: .leading, spacing: 3) {
                            period
                            reset
                        }
                    }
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
