import SwiftUI
import VeilProtocol
import VeilUI

struct PlanPanel: View {
    let item: VPItem
    let threadStatus: VPThreadStatus?
    /// The thread's newest started turn. Once another turn has taken over,
    /// how the plan's own turn ended no longer describes the thread.
    var currentTurnID: String? = nil
    let maxHeight: CGFloat
    @Binding var expandedPlanID: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    private var isExpanded: Bool { expandedPlanID == item.id }
    private var inset: CGFloat { 15 }
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
    }

    var body: some View {
        let presentation = PlanPresentation(item: item, threadStatus: threadStatus, currentTurnID: currentTurnID)
        CappedHeightLayout(maxHeight: maxHeight) {
            VStack(spacing: 0) {
                if isExpanded { details(presentation) }
                disclosure(presentation)
            }
        }
        .background {
            shape.fill(VeilTheme.background)
                .overlay(shape.fill(VeilTheme.primaryText.opacity(0.03)))
                .overlay(shape.strokeBorder(VeilTheme.primaryText.opacity(contrast == .increased ? 0.40 : 0.10)))
        }
        // Keep the inner detail and disclosure layers inside the card's single
        // continuous outline. A second rounded background on the disclosure
        // creates a visible notch where the bottom corners meet the card.
        .clipShape(shape)
        .onChange(of: presentation.phase) { _, phase in
            if phase == .completed && isExpanded { setExpanded(false) }
        }
        .onKeyPress(.escape) {
            guard isExpanded else { return .ignored }
            setExpanded(false)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread.floating_plan")
    }

    private func setExpanded(_ expanded: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            expandedPlanID = expanded ? item.id : nil
        }
    }

    private func disclosure(_ presentation: PlanPresentation) -> some View {
        let action = isExpanded ? Text("plan.floating.collapse") : Text("plan.floating.expand")
        let preview = isExpanded ? "" : presentation.pillPreviewText
        let status = presentation.phase.badgeText
        return Button {
            setExpanded(!isExpanded)
        } label: {
            HStack(spacing: 10) {
                PlanSummaryView(presentation: presentation, expanded: isExpanded)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovered ? VeilTheme.primaryText : VeilTheme.composerSecondaryText)
                    .rotationEffect(.degrees(isExpanded ? 0 : 180))
            }
            .padding(.horizontal, inset)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background {
                // This row is a straight-edged interaction layer. The outer
                // card supplies the only rounded outline.
                if hovered {
                    Rectangle().fill(VeilTheme.primaryText.opacity(0.05))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: false, vertical: true)
        .onHover { hovered = $0 }
        .help(action)
        .accessibilityLabel(presentation.totalCount > 0
            ? Text("plan.floating.progress \(presentation.completedCount) \(presentation.totalCount)")
            : Text("plan.floating.title"))
        .accessibilityValue(preview.isEmpty || presentation.phase == .completed
            ? Text(verbatim: status)
            : Text("plan.floating.status \(status) \(preview)"))
        .accessibilityHint(action)
        .accessibilityIdentifier("thread.floating_plan.toggle")
    }

    private func details(_ presentation: PlanPresentation) -> some View {
        PlanExpandedBody(presentation: presentation, itemID: item.id)
            .padding(.vertical, 13)
            .overlay(alignment: .bottom) {
                Rectangle().fill(VeilTheme.primaryText.opacity(0.10)).frame(height: 1)
            }
            .padding(.horizontal, inset)
            .transition(.opacity)
    }
}
