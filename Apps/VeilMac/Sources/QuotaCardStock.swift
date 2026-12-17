import SwiftUI
import VeilProtocol

/// Keep the illuminated portion behind the logo, even when there are many usage windows.
struct QuotaCardStock: View {
    private let layout: VPAccountInfo.UsageLayout
    private let ink: Color
    private let dye: Color
    let foil: Color

    init(account: VPAccountInfo) {
        layout = account.layout
        let colors: (UInt32, UInt32, UInt32) = switch (account.layout, account.accent) {
        case (.horizonTracks, .emerald): (0x061F39, 0x1262C8, 0x6DF5DF)
        case (_, .emerald): (0x052628, 0x007C71, 0x7DFEE2)
        case (_, .terracotta): (0x361A1A, 0xBD4927, 0xFFCD96)
        case (_, .violet): (0x23143F, 0x8033C1, 0xF0ABFF)
        case (_, .indigo): (0x191B50, 0x5546C2, 0x95DFFF)
        case (_, .cyan): (0x06283F, 0x027CAD, 0x81EAFF)
        case (_, .amber): (0x171614, 0x75614A, 0xFFE4A9)
        case (.tieredRail, .cobalt): (0x0B1842, 0x1E48D8, 0xA1CAFF)
        case (_, .cobalt): (0x161921, 0x4A5B75, 0xCCE1F9)
        default: (0x202128, 0x615869, 0xF0E3D9)
        }
        func rgb(_ hex: UInt32) -> Color {
            Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
        }
        ink = rgb(colors.0)
        dye = rgb(colors.1)
        foil = rgb(colors.2)
    }

    var body: some View {
        Canvas { context, size in
            let card = Path(CGRect(origin: .zero, size: size))
            context.fill(card, with: .color(ink))
            let surface = Gradient(colors: [dye.opacity(0.48), .clear, .black.opacity(0.22)])
            context.fill(card, with: .linearGradient(surface, startPoint: .zero, endPoint: CGPoint(x: 72, y: 174)))
            let light = Gradient(colors: [.white, foil, dye, dye.opacity(0)])
            context.fill(card, with: .radialGradient(light, center: CGPoint(x: size.width - 24, y: 6),
                                                     startRadius: 0, endRadius: 151))
            context.translateBy(x: size.width - 44, y: 39)
            let sheen = Gradient(colors: [foil.opacity(0.52), .white.opacity(0.95), foil.opacity(0.8), .white.opacity(0.8)])
            context.fill(inlay, with: .linearGradient(sheen, startPoint: CGPoint(x: -73, y: 0), endPoint: CGPoint(x: 39, y: 43)))
            let reflection = Gradient(colors: [.clear, foil.opacity(0.82), .white.opacity(0.48), .clear])
            context.stroke(engraving, with: .linearGradient(reflection, startPoint: CGPoint(x: -124, y: -18),
                                                           endPoint: CGPoint(x: 36, y: 60)), lineWidth: 0.48)
        }
        .accessibilityHidden(true)
    }

    private var inlay: Path {
        var path = Path()
        path.move(to: CGPoint(x: -82, y: -39))
        path.addCurve(to: CGPoint(x: 44, y: 42), control1: CGPoint(x: -44, y: -17), control2: CGPoint(x: -69, y: 76))
        path.addLine(to: CGPoint(x: 44, y: -39))
        path.closeSubpath()
        return path
    }

    // Engrave around the mark in its own coordinate space, away from the account data.
    private var engraving: Path {
        var lines = Path()
        for i in 0...42 {
            let t = CGFloat(i) / 42
            switch layout {
            case .cadenceArcs:
                lines.addEllipse(in: CGRect(x: -42 - 81 * t, y: -46 - 21 * t, width: 94 + 110 * t, height: 87 + 34 * t),
                                 transform: CGAffineTransform(rotationAngle: -0.36))
            case .structuredStack:
                lines.move(to: CGPoint(x: -114 - 60 * t, y: -50))
                lines.addQuadCurve(to: CGPoint(x: 58, y: 36 + 51 * t), control: CGPoint(x: -60 + 74 * t, y: 130 - 118 * t))
            case .creditVault:
                lines.addEllipse(in: CGRect(x: -68, y: -35, width: 136, height: 70),
                                 transform: CGAffineTransform(rotationAngle: .pi * t))
            case .burnPace:
                lines.addEllipse(in: CGRect(x: -90, y: -33 - t * 8, width: 196, height: 66 + t * 14),
                                 transform: CGAffineTransform(rotationAngle: -0.83 + 0.48 * t))
            case .tieredRail:
                lines.move(to: CGPoint(x: -143 + 63 * t, y: -42))
                lines.addLine(to: CGPoint(x: -62 + 42 * t, y: 43 + 28 * t))
                lines.addLine(to: CGPoint(x: 44, y: 34 + 37 * t))
            case .poolMatrix:
                lines.addRoundedRect(in: CGRect(x: -36 - t * 29, y: -36 - t * 29, width: 72 + t * 58, height: 72 + t * 58),
                                     cornerSize: CGSize(width: 25, height: 25),
                                     transform: CGAffineTransform(rotationAngle: -0.4 + 1.14 * t))
            default:
                lines.move(to: CGPoint(x: -190 + t * 130, y: -47))
                lines.addCurve(to: CGPoint(x: 55, y: 31 + t * 66),
                               control1: CGPoint(x: -54 - t * 76, y: -20 + t * 30),
                               control2: CGPoint(x: -141 + t * 160, y: 128 - t * 134))
            }
        }
        return lines
    }
}

struct QuotaCardChip: View {
    var body: some View {
        Canvas { context, _ in
            let metal = Gradient(colors: [
                Color(red: 0.78, green: 0.58, blue: 0.29),
                Color(red: 1, green: 0.92, blue: 0.69),
                Color(red: 1, green: 0.97, blue: 0.83),
                Color(red: 0.84, green: 0.65, blue: 0.37),
                Color(red: 1, green: 0.89, blue: 0.61),
            ])
            let chip = Path(roundedRect: CGRect(x: 0.5, y: 0.5, width: 33, height: 25), cornerRadius: 5)
            context.fill(chip, with: .linearGradient(metal, startPoint: CGPoint(x: 5, y: 0), endPoint: CGPoint(x: 29, y: 26)))
            context.stroke(chip, with: .color(.white.opacity(0.6)), lineWidth: 0.65)
            var channels = Path(roundedRect: CGRect(x: 10, y: 5, width: 14, height: 16), cornerRadius: 4)
            for x in [10.0, 24.0] {
                channels.move(to: CGPoint(x: x, y: 0))
                channels.addLine(to: CGPoint(x: x, y: 9))
                channels.move(to: CGPoint(x: x, y: 17))
                channels.addLine(to: CGPoint(x: x, y: 26))
            }
            for y in [8.5, 17.5] {
                channels.move(to: CGPoint(x: 0, y: y))
                channels.addLine(to: CGPoint(x: 10, y: y))
                channels.move(to: CGPoint(x: 24, y: y))
                channels.addLine(to: CGPoint(x: 34, y: y))
            }
            context.stroke(channels.offsetBy(dx: 0, dy: 0.65), with: .color(.white.opacity(0.62)), lineWidth: 0.65)
            context.stroke(channels, with: .color(.black.opacity(0.56)), lineWidth: 0.65)
            for radius in stride(from: 5.0, through: 17, by: 4) {
                var wave = Path()
                wave.addArc(center: CGPoint(x: 39, y: 13), radius: radius, startAngle: .degrees(-33),
                            endAngle: .degrees(33), clockwise: false)
                context.stroke(wave, with: .color(.white.opacity(0.82)), style: .init(lineWidth: 1.7, lineCap: .round))
            }
        }
        .frame(width: 57, height: 26)
        .accessibilityHidden(true)
    }
}
