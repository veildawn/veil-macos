import SwiftUI

struct AvatarEyes: Shape {
    let style: MemberAvatarStyle

    // Keep the familiar off-centre poses of the original Veil faces.
    private var originalCenter: CGPoint {
        switch style.form {
        case .circle, .diamond, .squircle, .capsule, .hexagon, .pebble, .puff, .spark, .pentagon:
            CGPoint(x: 36, y: 29)
        case .triangle, .droplet, .blossom: CGPoint(x: 34, y: 35)
        case .spirit, .octopus: CGPoint(x: 36, y: 26)
        case .cat: CGPoint(x: 38, y: 27)
        case .drop, .peak: CGPoint(x: 33, y: 36)
        case .bunny: CGPoint(x: 38, y: 35)
        case .cloud: CGPoint(x: 41, y: 26)
        case .bean, .blob, .tile: CGPoint(x: 42, y: 21)
        case .star, .flower: CGPoint(x: 34, y: 31)
        case .ghost: CGPoint(x: 37, y: 24)
        case .bear: CGPoint(x: 36, y: 32)
        case .sprout, .crown: CGPoint(x: 37, y: 38)
        case .heart: CGPoint(x: 37, y: 28)
        case .flame: CGPoint(x: 35, y: 39)
        case .fish: CGPoint(x: 46, y: 30)
        case .mushroom: CGPoint(x: 36, y: 26)
        case .planet: CGPoint(x: 32, y: 24)
        case .bat: CGPoint(x: 32, y: 32)
        }
    }

    private var origin: CGPoint {
        switch style.form {
        case .cat: CGPoint(x: 31, y: 25)
        case .drop, .peak, .triangle, .droplet: CGPoint(x: 32, y: 39)
        case .bunny, .sprout, .flame, .crown: CGPoint(x: 32, y: 40)
        case .heart, .ghost, .octopus, .spirit: CGPoint(x: 32, y: 29)
        case .fish: CGPoint(x: 41, y: 32)
        case .mushroom: CGPoint(x: 32, y: 26)
        case .planet: CGPoint(x: 30, y: 24)
        case .bear, .blossom, .pentagon: CGPoint(x: 32, y: 35)
        default: CGPoint(x: 32, y: 32)
        }
    }

    private var faceScale: CGFloat {
        switch style.form {
        case .planet, .bat, .drop, .peak, .star, .spark: 0.74
        case .droplet, .triangle, .heart, .flame, .blossom, .fish, .cat, .mushroom, .bunny, .crown: 0.86
        default: 1
        }
    }

    var center: CGPoint {
        let reach = style.form.travel * 64
        switch style.gaze {
        case .center: return origin
        case .up: return CGPoint(x: origin.x + reach, y: origin.y - reach)
        case .side: return CGPoint(x: origin.x - reach * 1.2, y: origin.y)
        case .auto:
            switch style.eyes {
            case .natural, .curious: return CGPoint(x: origin.x + reach * 0.72, y: origin.y - reach * 0.5)
            case .unsure, .drowsy: return CGPoint(x: origin.x - reach * 0.4, y: origin.y + 1)
            case .intent, .smile, .surprise, .concern, .firm: return origin
            default: return originalCenter
            }
        }
    }

    private var roll: CGFloat {
        switch style.gaze {
        case .up: -0.21
        case .side: 0.07
        case .center: 0
        case .auto:
            switch style.eyes {
            case .natural, .curious: -0.1
            case .unsure, .drowsy: 0.07
            default: 0
            }
        }
    }

    func path(in rect: CGRect) -> Path {
        let center = center
        let transform = CGAffineTransform(scaleX: rect.width / 64, y: rect.height / 64)
            .translatedBy(x: center.x, y: center.y).rotated(by: roll)
        let face = contours.applying(transform)
        guard style.material == .matrix, rect.width >= 44 else { return face }
        return AvatarMatrix.emitters(in: face, size: rect.width)
    }

    private var contours: Path {
        var path = Path()
        for side: CGFloat in [-1, 1] {
            let x = side * 6.6, y = style.eyes == .glance ? -side * 1.6 : 0
            var stroke = Path()
            switch style.eyes {
            case .natural, .intent, .curious, .unsure, .smile, .surprise, .concern, .firm, .drowsy:
                let eye = expression(side: side)
                path.addPath(eye, transform: CGAffineTransform(scaleX: faceScale, y: faceScale))
                continue
            case .calm:
                stroke.move(to: CGPoint(x: x - 3, y: y))
                stroke.addLine(to: CGPoint(x: x + 3, y: y))
            case .squeeze:
                stroke.move(to: CGPoint(x: x + side * 2.5, y: y - 3.5))
                stroke.addLine(to: CGPoint(x: x - side * 2.5, y: y))
                stroke.addLine(to: CGPoint(x: x + side * 2.5, y: y + 3.5))
            case .sparkle:
                path.move(to: CGPoint(x: x, y: y - 6))
                for (dx, dy): (CGFloat, CGFloat) in [(1.8,-1.8), (5.5,0), (1.8,1.8), (0,6),
                                                     (-1.8,1.8), (-5.5,0), (-1.8,-1.8)] {
                    path.addLine(to: CGPoint(x: x + dx, y: y + dy))
                }
                path.closeSubpath()
                continue
            case .love:
                path.move(to: CGPoint(x: x, y: y + 5))
                path.addCurve(to: CGPoint(x: x, y: y - 2), control1: CGPoint(x: x - 10, y: y - 3),
                              control2: CGPoint(x: x - 3, y: y - 7))
                path.addCurve(to: CGPoint(x: x, y: y + 5), control1: CGPoint(x: x + 3, y: y - 7),
                              control2: CGPoint(x: x + 10, y: y - 3))
                path.closeSubpath()
                continue
            case .wink where side > 0, .grin, .sleepy:
                let sign: CGFloat = style.eyes == .sleepy ? -1 : 1
                stroke.move(to: CGPoint(x: x - 3.3, y: y + sign))
                stroke.addQuadCurve(to: CGPoint(x: x + 3.3, y: y + sign),
                                    control: CGPoint(x: x, y: y - sign * 5.5))
            case .glance, .round, .focus, .wink:
                let round = style.eyes == .round || style.eyes == .wink
                let width: CGFloat = round ? 6.6 : 5
                let height: CGFloat = round ? 7.6 : 11
                let eye = Path(roundedRect: CGRect(x: -width / 2, y: -height / 2, width: width, height: height), cornerRadius: width / 2)
                let angle: CGFloat = style.eyes == .focus ? side * 0.4 : (round ? 0 : -0.42)
                path.addPath(eye, transform: CGAffineTransform(translationX: x, y: y).rotated(by: angle))
                continue
            }
            path.addPath(stroke.strokedPath(StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round)))
        }
        return path
    }

    // Resting expressions adapted from Bloub. Coordinates are relative to the face pivot.
    private func expression(side: CGFloat) -> Path {
        func oval(_ offset: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: side * offset - width / 2, y: y - height / 2, width: width, height: height))
        }
        func lid(_ offset: CGFloat, _ y: CGFloat, _ span: CGFloat, _ thickness: CGFloat,
                 tilt: CGFloat = 0, bend: CGFloat = 0) -> Path {
            var arc = Path()
            arc.move(to: CGPoint(x: -span / 2, y: 0))
            arc.addQuadCurve(to: CGPoint(x: span / 2, y: 0), control: CGPoint(x: 0, y: -2 * bend))
            return arc.strokedPath(StrokeStyle(lineWidth: thickness, lineCap: .round))
                .applying(CGAffineTransform(translationX: side * offset, y: y).rotated(by: tilt))
        }
        switch style.eyes {
        case .natural: return lid(7.8, 0, 7, 6.5, tilt: .pi / 2)
        case .intent: return oval(6.5, 1, 7.3, 6.3)
        case .curious: return side < 0 ? oval(8.3, 0, 10.8, 15) : oval(8.3, -1.6, 6, 7)
        case .unsure: return side < 0 ? lid(8.4, -3, 7, 4.4, tilt: -0.32) : oval(8.4, 1.6, 7.3, 11.2)
        case .smile: return lid(9, 1.5, 9.4, 4.6, bend: 4.4)
        case .surprise: return oval(10.2, 0, 11.8, 11.8)
        case .concern: return lid(8.4, 1.4, 7.8, 4.3, tilt: side * 0.59, bend: -0.7)
        case .firm: return lid(10, 0, 7.8, 4.6, tilt: -side * 0.58)
        case .drowsy: return lid(9, 1, 8, 4.2, bend: -1.6)
        default: return Path()
        }
    }
}
