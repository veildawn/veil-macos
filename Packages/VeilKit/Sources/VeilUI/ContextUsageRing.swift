import SwiftUI

/// Shared by the composer and the timeline's context usage notice.
public struct ContextUsageRing: View {
    private let fraction: Double
    private let tint: Color
    private let lineWidth: CGFloat

    public init(_ fraction: Double, tint: Color, lineWidth: CGFloat = 2.2) {
        self.fraction = fraction
        self.tint = tint
        self.lineWidth = lineWidth
    }

    public var body: some View {
        Circle()
            .stroke(VeilTheme.primaryText.opacity(0.13), lineWidth: lineWidth)
            .overlay {
                if fraction > 0 {
                    Circle().trim(from: 0, to: min(1, fraction))
                        .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
    }
}
