import SwiftUI

/// Inspector controls share a 16 pt grid. Secondary marks use less of the
/// grid so their stroke weight stays the same as the surrounding icons.
struct InspectorGlyph: View {
    enum Symbol {
        case folder, search, refresh, preview, more, plus, close
        case back, forward, down, expand, restore, leftPanel, rightPanel
    }

    let symbol: Symbol

    init(_ symbol: Symbol) {
        self.symbol = symbol
    }

    var body: some View {
        drawing
            .stroke(style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }

    private var drawing: Path {
        var path = Path()
        func line(_ points: CGPoint...) {
            path.addLines(points)
        }
        func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
            path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
        }

        switch symbol {
        case .folder:
            path.move(to: CGPoint(x: 1.5, y: 5.5))
            path.addQuadCurve(to: CGPoint(x: 3, y: 3), control: CGPoint(x: 1.5, y: 3))
            path.addLine(to: CGPoint(x: 6, y: 3))
            path.addLine(to: CGPoint(x: 8, y: 4.5))
            path.addLine(to: CGPoint(x: 13, y: 4.5))
            path.addQuadCurve(to: CGPoint(x: 14.5, y: 6), control: CGPoint(x: 14.5, y: 4.5))
            path.addLine(to: CGPoint(x: 14.5, y: 11.5))
            path.addQuadCurve(to: CGPoint(x: 13, y: 13), control: CGPoint(x: 14.5, y: 13))
            path.addLine(to: CGPoint(x: 3, y: 13))
            path.addQuadCurve(to: CGPoint(x: 1.5, y: 11.5), control: CGPoint(x: 1.5, y: 13))
            path.closeSubpath()
        case .search:
            circle(7, 7, 5)
            line(.init(x: 10.5, y: 10.5), .init(x: 14, y: 14))
        case .refresh:
            path.addArc(center: .init(x: 8, y: 8.5), radius: 5.5,
                        startAngle: .degrees(0), endAngle: .degrees(270), clockwise: false)
            line(.init(x: 6, y: 1), .init(x: 8, y: 3), .init(x: 6, y: 5))
        case .preview:
            path.move(to: CGPoint(x: 1, y: 8))
            path.addCurve(to: .init(x: 15, y: 8), control1: .init(x: 4, y: 2), control2: .init(x: 12, y: 2))
            path.addCurve(to: .init(x: 1, y: 8), control1: .init(x: 12, y: 14), control2: .init(x: 4, y: 14))
            path.closeSubpath()
            circle(8, 8, 2)
        case .more:
            circle(8, 8, 6)
            for x: CGFloat in [5, 8, 11] { circle(x, 8, 0.25) }
        case .plus:
            line(.init(x: 8, y: 2.5), .init(x: 8, y: 13.5))
            line(.init(x: 2.5, y: 8), .init(x: 13.5, y: 8))
        case .close:
            line(.init(x: 4.5, y: 4.5), .init(x: 11.5, y: 11.5))
            line(.init(x: 4.5, y: 11.5), .init(x: 11.5, y: 4.5))
        case .back, .forward:
            let dx: CGFloat = symbol == .back ? 1.75 : -1.75
            line(.init(x: 8 + dx, y: 4.5), .init(x: 8 - dx, y: 8), .init(x: 8 + dx, y: 11.5))
        case .down:
            line(.init(x: 4.5, y: 6.25), .init(x: 8, y: 9.75), .init(x: 11.5, y: 6.25))
        case .expand, .restore:
            for sign: CGFloat in [-1, 1] {
                let near = 8 + sign * 1.5
                let far = 8 + sign * 5.5
                let tip = symbol == .expand ? far : near
                let tail = symbol == .expand ? near : far
                line(.init(x: near, y: near), .init(x: far, y: far))
                line(.init(x: tail, y: tip), .init(x: tip, y: tip), .init(x: tip, y: tail))
            }
        case .leftPanel, .rightPanel:
            path.addRoundedRect(in: CGRect(x: 1.5, y: 2.5, width: 13, height: 11),
                                cornerSize: CGSize(width: 2, height: 2))
            let x: CGFloat = symbol == .leftPanel ? 6 : 10
            line(.init(x: x, y: 2.5), .init(x: x, y: 13.5))
        }
        return path
    }
}

struct InspectorButton: View {
    let icon: InspectorGlyph.Symbol
    let help: LocalizedStringKey
    var diameter: CGFloat = 28
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            InspectorGlyph(icon)
                .frame(width: diameter, height: max(26, diameter))
                .contentShape(Rectangle())
        }
        .buttonStyle(RoundToolbarButtonStyle(selected: selected))
        .help(Text(help))
        .accessibilityLabel(Text(help))
    }
}
