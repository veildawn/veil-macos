import SwiftUI

/// Sidebar controls share a 16 pt grid. Secondary marks use less of the
/// grid so their stroke weight stays the same as the surrounding icons.
struct InspectorGlyph: View {
    enum Symbol {
        case changes, globe, subagents, terminal, phone, branch, document, incognito
        case compose, bell, alarm, clock, checklist, pin, reopen, update, go, clear, external
        case completed, failed, stopped, unknown, pause, message, wrench
        case folder, search, refresh, preview, more, plus, close
        case back, forward, down, expand, restore, leftPanel, rightPanel
    }

    let symbol: Symbol
    let size: CGFloat
    let filled: Bool

    init(_ symbol: Symbol, size: CGFloat = 16, filled: Bool = false) {
        self.size = size
        self.filled = filled
        self.symbol = symbol
    }

    var body: some View {
        let scale = size / 16
        let path = drawing.applying(CGAffineTransform(scaleX: scale, y: scale))
        let stroke = StrokeStyle(lineWidth: max(1, scale * 1.1), lineCap: .round, lineJoin: .round)
        (filled ? path : path.strokedPath(stroke))
            .fill()
            .frame(width: size, height: size)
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

        func segment(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat) {
            line(.init(x: x, y: y), .init(x: endX, y: endY))
        }
        func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat) {
            path.addRoundedRect(in: CGRect(x: x, y: y, width: width, height: height),
                                cornerSize: CGSize(width: radius, height: radius))
        }

        switch symbol {
        case .message:
            path.move(to: .init(x: 4, y: 11.5))
            path.addQuadCurve(to: .init(x: 1.5, y: 9), control: .init(x: 1.5, y: 11.5))
            path.addLine(to: .init(x: 1.5, y: 4.5))
            path.addQuadCurve(to: .init(x: 4, y: 2), control: .init(x: 1.5, y: 2))
            path.addLine(to: .init(x: 12, y: 2))
            path.addQuadCurve(to: .init(x: 14.5, y: 4.5), control: .init(x: 14.5, y: 2))
            path.addLine(to: .init(x: 14.5, y: 9))
            path.addQuadCurve(to: .init(x: 12, y: 11.5), control: .init(x: 14.5, y: 11.5))
            path.addLine(to: .init(x: 8, y: 11.5))
            path.addLine(to: .init(x: 4, y: 14.5))
            path.closeSubpath()
            segment(5, 6.5, 11, 6.5)
        case .wrench:
            path.move(to: .init(x: 11, y: 1.5))
            path.addQuadCurve(to: .init(x: 6.5, y: 7), control: .init(x: 5.5, y: 1.5))
            path.addLine(to: .init(x: 2, y: 11.5))
            path.addCurve(to: .init(x: 4.5, y: 14), control1: .init(x: 0.5, y: 13), control2: .init(x: 3, y: 15.5))
            path.addLine(to: .init(x: 9, y: 9.5))
            path.addQuadCurve(to: .init(x: 14.5, y: 5), control: .init(x: 14.5, y: 10.5))
            path.addLine(to: .init(x: 12, y: 7))
            path.addLine(to: .init(x: 9, y: 4))
            path.closeSubpath()
        case .subagents:
            // A robot delegating to two children, legible even in a 14 pt tab.
            box(4, 1.5, 8, 5, 1.5)
            for x: CGFloat in [6.5, 9.5] { segment(x, 3.6, x, 4.4) }
            segment(8, 6.5, 8, 9)
            line(.init(x: 3.5, y: 11), .init(x: 3.5, y: 9), .init(x: 12.5, y: 9), .init(x: 12.5, y: 11))
            for x: CGFloat in [3.5, 12.5] { circle(x, 12.75, 1.75) }
        case .changes:
            segment(2, 4.5, 7, 4.5)
            segment(4.5, 2, 4.5, 7)
            segment(4, 14, 12, 2)
            segment(9, 11.5, 14, 11.5)
        case .globe:
            circle(8, 8, 6.5)
            path.addEllipse(in: CGRect(x: 5, y: 1.5, width: 6, height: 13))
            segment(1.5, 8, 14.5, 8)
        case .terminal:
            box(1, 2.5, 14, 11, 2)
            line(.init(x: 4, y: 5.5), .init(x: 6.5, y: 8), .init(x: 4, y: 10.5))
            segment(8.5, 10.5, 11.5, 10.5)
        case .phone:
            box(4, 1, 8, 14, 2)
            segment(7, 3, 9, 3)
            segment(7, 13, 9, 13)
        case .branch:
            circle(4, 3, 1.75)
            circle(4, 13, 1.75)
            circle(12, 3, 1.75)
            segment(4, 4.75, 4, 11.25)
            path.move(to: .init(x: 12, y: 4.75))
            path.addCurve(to: .init(x: 4, y: 11), control1: .init(x: 12, y: 10), control2: .init(x: 4, y: 6))
        case .document:
            box(3, 1.5, 10, 13, 1.5)
            for y: CGFloat in [5, 8, 11] { segment(5.5, y, y == 11 ? 8 : 10.5, y) }
        case .incognito:
            circle(4, 11, 2.5)
            circle(12, 11, 2.5)
            segment(6.5, 11, 9.5, 11)
            segment(1.5, 6.5, 14.5, 6.5)
            line(.init(x: 4, y: 6.5), .init(x: 5.5, y: 2.5), .init(x: 10.5, y: 2.5), .init(x: 12, y: 6.5))
        case .compose:
            path.move(to: .init(x: 8, y: 3))
            path.addLine(to: .init(x: 4, y: 3))
            path.addQuadCurve(to: .init(x: 2, y: 5), control: .init(x: 2, y: 3))
            path.addLine(to: .init(x: 2, y: 12))
            path.addQuadCurve(to: .init(x: 4, y: 14), control: .init(x: 2, y: 14))
            path.addLine(to: .init(x: 11, y: 14))
            path.addQuadCurve(to: .init(x: 13, y: 12), control: .init(x: 13, y: 14))
            path.addLine(to: .init(x: 13, y: 8))
            line(.init(x: 6, y: 10), .init(x: 6.5, y: 7.5), .init(x: 13, y: 1), .init(x: 15, y: 3), .init(x: 8.5, y: 9.5))
            path.closeSubpath()
        case .bell:
            path.move(to: .init(x: 2, y: 11.5))
            path.addCurve(to: .init(x: 8, y: 2), control1: .init(x: 5, y: 8), control2: .init(x: 2, y: 2))
            path.addCurve(to: .init(x: 14, y: 11.5), control1: .init(x: 14, y: 2), control2: .init(x: 11, y: 8))
            path.closeSubpath()
            segment(7, 14, 9, 14)
        case .alarm, .clock:
            circle(8, 8, symbol == .alarm ? 5.5 : 6.5)
            line(.init(x: 8, y: 4.5), .init(x: 8, y: 8), .init(x: 10.5, y: 9.5))
            if symbol == .alarm {
                segment(1, 4, 4, 1)
                segment(12, 1, 15, 4)
                segment(4.5, 12.5, 3, 14.5)
                segment(11.5, 12.5, 13, 14.5)
            }
        case .checklist:
            for y: CGFloat in [4.5, 11.5] {
                line(.init(x: 1, y: y), .init(x: 2.5, y: y + 1.5), .init(x: 5.5, y: y - 2))
                segment(8, y, 15, y)
            }
        case .pin:
            line(.init(x: 3, y: 2), .init(x: 13, y: 2), .init(x: 11, y: 4),
                 .init(x: 11, y: 7), .init(x: 14, y: 10), .init(x: 2, y: 10),
                 .init(x: 5, y: 7), .init(x: 5, y: 4))
            path.closeSubpath()
            path.addRect(CGRect(x: 7.2, y: 10, width: 1.6, height: 5))
        case .reopen:
            path.move(to: .init(x: 2, y: 5))
            path.addLine(to: .init(x: 10, y: 5))
            path.addCurve(to: .init(x: 10, y: 13), control1: .init(x: 15.5, y: 5), control2: .init(x: 15.5, y: 13))
            path.addLine(to: .init(x: 6, y: 13))
            line(.init(x: 5, y: 2), .init(x: 2, y: 5), .init(x: 5, y: 8))
        case .update, .go:
            circle(8, 8, 6.5)
            segment(8, 4.5, 8, 11.5)
            line(.init(x: 5, y: 7.5), .init(x: 8, y: 4.5), .init(x: 11, y: 7.5))
            if symbol == .go { path = path.applying(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 16, ty: 0)) }
        case .clear:
            circle(8, 8, 6.5)
            segment(5.5, 5.5, 10.5, 10.5)
            segment(5.5, 10.5, 10.5, 5.5)
        case .external:
            segment(3, 13, 13, 3)
            line(.init(x: 5, y: 3), .init(x: 13, y: 3), .init(x: 13, y: 11))
        case .completed:
            circle(8, 8, 6.5)
            line(.init(x: 4.5, y: 8), .init(x: 7, y: 10.5), .init(x: 11.5, y: 5.5))
        case .failed, .unknown:
            circle(8, 8, 6.5)
            if symbol == .unknown {
                path.move(to: .init(x: 6, y: 6))
                path.addCurve(to: .init(x: 10, y: 6), control1: .init(x: 6, y: 3.5), control2: .init(x: 10, y: 3.5))
                path.addCurve(to: .init(x: 8, y: 9), control1: .init(x: 10, y: 7.5), control2: .init(x: 8, y: 7.5))
            } else { segment(8, 4.5, 8, 9) }
            segment(8, 11.5, 8, 11.7)
        case .stopped, .pause:
            circle(8, 8, 6.5)
            if symbol == .stopped { box(5.5, 5.5, 5, 5, 0.5) }
            else { for x: CGFloat in [6.5, 9.5] { segment(x, 5.5, x, 10.5) } }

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
