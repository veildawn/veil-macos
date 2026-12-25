import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Card on the Usage & Balance page for a built-in model provider's Plan quota
/// and/or prepaid API balance.
struct ModelProviderUsageCard: View {
    let target: ProviderUsageTarget
    let record: UsageRecord?
    let now: Date
    let connected: Bool
    let onRefresh: () -> Void

    private var account: VPAccountInfo? { record?.response?.account }
    private var isLoading: Bool { record?.loading == true }
    private var severity: UsageSeverity {
        if record?.failure != nil { return .error }
        return UsageMetrics.severity(for: record, now: now)
    }

    private var title: String {
        target.modelProvider.hasCustom ? target.modelProvider.resolvedDisplayName : target.modelProvider.displayName
    }

    private var subtitle: String {
        let instanceName = VeilLabels.instance(target.instance)
        guard let account, account.kind == "provider_plan", !account.plan.isEmpty else { return instanceName }
        return "\(instanceName) · \(account.plan.uppercased())"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(VeilTheme.accent)
                .frame(height: 2.5)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 12) {
                header
                content
                Spacer(minLength: 0)
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
                .strokeBorder(VeilTheme.border)
        )
        .clipShape(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            ModelProviderIcon(id: target.modelProvider.id, size: 30)
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Text(verbatim: subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                UsageStatusBadge(severity: severity)
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .buttonStyle(.plain)
                .disabled(!connected || isLoading)
                .help("usage.action.retry")
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if record == nil || (isLoading && account == nil && record?.failure == nil) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("usage.loading")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .padding(.vertical, 8)
        } else if let failure = record?.failure {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(VeilTheme.danger)
                if failure == .notLoggedIn {
                    Text("usage.providerBalances.invalidKey")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(verbatim: failure.localizedMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VeilTheme.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else if let account, !account.usage.isEmpty || account.hasCredits {
            VStack(alignment: .leading, spacing: 10) {
                if account.hasCredits {
                    if account.usage.isEmpty {
                        balanceRow(account)
                    } else {
                        HStack {
                            Text("usage.providerBalances.balanceLabel")
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Spacer(minLength: 8)
                            let currency = account.workspaceName
                            if !currency.isEmpty {
                                Text(verbatim: currency)
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                            Text(verbatim: VeilLabels.creditBalance(account.credits))
                                .font(.system(size: 14, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(UsageMetrics.isZeroBalance(account.credits) ? VeilTheme.danger : VeilTheme.primaryText)
                        }
                    }
                }
                if !account.usage.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(account.usage.enumerated()), id: \.offset) { _, window in
                            UsageWindowRow(window: window, now: now)
                        }
                    }
                }
            }
        } else {
            Text("usage.unavailable")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
        }
    }

    private func balanceRow(_ account: VPAccountInfo) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            let currency = account.workspaceName.isEmpty
                ? (account.kind == "provider_balance" ? account.plan : "")
                : account.workspaceName
            if !currency.isEmpty {
                Text(verbatim: currency)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Text(verbatim: VeilLabels.creditBalance(account.credits))
                .font(.system(size: account.usage.isEmpty ? 24 : 18, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(UsageMetrics.isZeroBalance(account.credits) ? VeilTheme.danger : VeilTheme.primaryText)
        }
    }
}
