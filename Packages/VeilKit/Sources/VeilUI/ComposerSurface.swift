import SwiftUI
import VeilClientRuntime
import VeilProtocol

/// The agent mark identifies the picker. Keep account and upstream details
/// available to VoiceOver and on hover without taking space in the toolbar.
public struct ComposerModelLabel: View {
    private let driver: String?
    let name: String
    let effort: String?
    let tier: String?
    public let detail: String

    public init(selection: VPModelSelection, provider: VPProviderInstance?, placeholder: String = "") {
        driver = provider?.driver
        let model = ModelCatalog.model(of: selection, in: provider)
        let agent = provider.map(VeilLabels.instance) ?? ""
        let raw = selection.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = model.map(VeilLabels.compactModelName) ?? raw
        name = title.isEmpty ? (provider == nil ? placeholder : VeilLabels.string("model.default")) : title

        let level = ModelCatalog.effort(of: selection, model: model).flatMap { $0.isEmpty ? nil : $0 }
        let effortName = level.map { VeilLabels.effort($0, model: model, in: provider) }
        effort = level == "default" ? nil : effortName
        let tierID = ModelCatalog.serviceTier(of: selection, model: model)
        tier = tierID.isEmpty ? nil : model?.serviceTiers.first { $0.id == tierID }.map(VeilLabels.serviceTier)

        let driverName = driver.map(VeilLabels.driver)
        let fullName = model.map(VeilLabels.modelWithProvider) ?? name
        detail = [driverName == agent ? nil : driverName, agent, fullName, effortName, tier]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    public var body: some View {
        HStack(spacing: 5) {
            if let driver { AgentLogo(driver, size: 13).foregroundStyle(VeilTheme.primaryText) }
            TextWidth(limit: 164) {
                Text(verbatim: name).foregroundStyle(VeilTheme.primaryText).truncationMode(.middle)
            }
            if let effort { option(effort) }
            if let tier { option(tier) }
        }
        .lineLimit(1)
    }

    private func option(_ text: String) -> some View {
        TextWidth(limit: 64) {
            Text(verbatim: text).foregroundStyle(VeilTheme.composerSecondaryText)
        }
        .layoutPriority(1)
    }

    /// A flexible frame would also expand short names and move the icon away.
    private struct TextWidth: Layout {
        let limit: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let width = min(limit, proposal.width ?? limit)
            return subviews.first?.sizeThatFits(.init(width: width, height: proposal.height)) ?? .zero
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
        }
    }
}

/// Keep the material and shadow behind the text view, so changing focus
/// never remounts the editor or animates its selection and completion panels.
public struct ComposerSurface: View {
    @Binding private var focused: Bool
    public init(focused: Binding<Bool>) { _focused = focused }
    public init(focused: Bool) { _focused = .constant(focused) }
    @Environment(\.appearsActive) private var active
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: VeilTheme.Metrics.composerRadius, style: .continuous)
        let highlighted = focused && active
        let increasedContrast = contrast == .increased
        let dark = scheme == .dark
        Group {
            if reduceTransparency || increasedContrast {
                shape.fill(VeilTheme.surfaceRaised)
            } else if #available(macOS 26, *) {
                shape.fill(VeilTheme.surfaceRaised.opacity(0.5))
                    .glassEffect(.regular, in: shape)
            } else {
                shape.fill(.regularMaterial)
                    .overlay(shape.fill(VeilTheme.surfaceRaised.opacity(0.72)))
            }
        }
        .shadow(color: .black.opacity(dark ? 0.24 : 0.09), radius: 12, y: 4)
        .shadow(color: .black.opacity(dark ? 0.18 : 0.06), radius: 2, y: 1)
        .overlay {
            if highlighted || increasedContrast {
                shape.strokeBorder(highlighted ? VeilTheme.link : VeilTheme.primaryText,
                                   lineWidth: increasedContrast ? 2 : 1)
                    .opacity(increasedContrast ? 1 : 0.48)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: highlighted)
        .contentShape(shape)
    }
}

/// Wrap only the controls. The editor keeps focus and marked text when the
/// available width changes, including when a task opens beside the chat.
public struct ComposerToolbar<Options: View, Status: View, Picker: View, Send: View>: View {
    let options: Options
    let status: Status
    let picker: Picker
    let send: Send

    public init(@ViewBuilder options: () -> Options, @ViewBuilder status: () -> Status,
                @ViewBuilder picker: () -> Picker, @ViewBuilder send: () -> Send) {
        self.options = options()
        self.status = status()
        self.picker = picker()
        self.send = send()
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                options
                Spacer(minLength: 8)
                status
                picker
                send
            }
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    options
                    Spacer(minLength: 4)
                }
                HStack(spacing: 8) {
                    picker
                    Spacer(minLength: 0)
                    status
                    send
                }
            }
        }
    }
}

private struct ComposerOptionLabel: ViewModifier {
    let active: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .font(.system(size: 12.5, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(Color.primary.opacity(active ? 0.1 : hovering ? 0.06 : 0), in: Capsule())
            .contentShape(Capsule())
            .onHover { hovering = $0 }
    }
}

public extension View {
    func composerOptionLabel(active: Bool = false) -> some View {
        modifier(ComposerOptionLabel(active: active))
    }
}
