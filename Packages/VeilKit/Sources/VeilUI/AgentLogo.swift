import SwiftUI
import AppKit

extension Image {
    /// Veil's symbol for agents in general: a robot head, drawn as a custom
    /// symbol so it sizes and weighs like the system symbols beside it.
    public static var agent: Image { Image("robot", bundle: .module) }
}

/// Display the driver's mark unless the user prefers neutral icons or the
/// catalog has no matching asset. See `Scripts/gen-agent-icons.py` for sources.
public struct AgentLogo: View {
    public static let neutralIconsKey = "appearance.neutralAgentIcons"
    public static let defaultNeutralIcons = false

    @AppStorage(Self.neutralIconsKey) private var neutralIcons = Self.defaultNeutralIcons
    let driver: String
    let size: CGFloat

    public init(_ driver: String, size: CGFloat) {
        self.driver = driver
        self.size = size
    }

    public var body: some View {
        if !neutralIcons && Self.hasMark(driver) {
            Image("agent.\(driver)", bundle: .module)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image.agent
                .font(.system(size: size * 0.8))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    @MainActor private static var marks: [String: Bool] = [:]

    @MainActor static func hasMark(_ driver: String) -> Bool {
        if let known = marks[driver] { return known }
        let found = Bundle.module.image(forResource: "agent.\(driver)") != nil
        marks[driver] = found
        return found
    }
}

/// The mark on a rounded tile, as agent cards show it.
public struct AgentTile: View {
    let driver: String
    let size: CGFloat

    public init(_ driver: String, size: CGFloat = 40) {
        self.driver = driver
        self.size = size
    }

    public var body: some View {
        AgentLogo(driver, size: size * 0.56)
            .foregroundStyle(VeilTheme.primaryText)
            .frame(width: size, height: size)
            .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
    }
}
