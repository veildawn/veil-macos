import SwiftUI

/// Holographic ink on white stock. The cut and its reflection use the actual
/// outline, so the peeled corner follows the ears, petals or tentacles.
struct AvatarSticker: View {
    let outline: AvatarOutline
    let tint: Color
    let moving: Bool
    let bleed: CGFloat

    private static let ink = Color(red: 0.11, green: 0.08, blue: 0.22)

    var body: some View {
        Canvas { context, size in
            // Leave space outside the contour for the paper, including ear tips.
            let side = size.width - 2 * bleed
            context.translateBy(x: bleed, y: bleed)
            let face = outline.path(in: CGRect(x: 0, y: 0, width: side, height: side))
            let paper = side * 0.052
            let line = max(0.62, side * 0.012)
            // Project onto the lower-right diagonal, then cut perpendicular to it.
            let diagonal = CGAffineTransform(a: 1, b: -1, c: 1, d: 1, tx: 0, ty: 0)
            let cut = face.applying(diagonal).boundingRect.maxX - side * 0.085
            if side >= 32 {
                var keep = Path()
                keep.move(to: CGPoint(x: -side, y: -side))
                keep.addLine(to: CGPoint(x: cut + side, y: -side))
                keep.addLine(to: CGPoint(x: -side, y: cut + side))
                keep.closeSubpath()
                context.clip(to: keep)
            }
            context.stroke(face, with: .color(.white), style: StrokeStyle(lineWidth: 2 * paper, lineJoin: .round))
            context.fill(face, with: .linearGradient(spectrum, startPoint: CGPoint(x: 0, y: side * 0.22),
                                                     endPoint: CGPoint(x: side, y: side * 0.78)))
            let reflection = Gradient(stops: [
                .init(color: .clear, location: 0.18),
                .init(color: .white.opacity(0.55), location: 0.25),
                .init(color: .clear, location: 0.275),
                .init(color: .clear, location: 0.43),
                .init(color: .white.opacity(0.38), location: 0.45),
                .init(color: .clear, location: 0.55)
            ])
            context.fill(face, with: .linearGradient(reflection, startPoint: .zero, endPoint: CGPoint(x: side, y: side * 0.36)))
            if side >= 48 {
                context.drawLayer { print in
                    print.clip(to: face)
                    decorations(in: &print, size: side)
                }
            }
            context.stroke(face, with: .color(Self.ink), style: StrokeStyle(lineWidth: line, lineJoin: .round))
            if side >= 32 {
                let back = face.applying(CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: cut, ty: cut))
                let fold = Gradient(colors: [.gray, .white, Color(red: 0.78, green: 0.75, blue: 0.94), .white])
                context.drawLayer { curl in
                    curl.addFilter(.shadow(color: Self.ink.opacity(0.55), radius: paper * 0.6))
                    let start = CGPoint(x: cut / 2, y: cut / 2)
                    let end = CGPoint(x: start.x - paper * 1.4, y: start.y - paper * 1.4)
                    curl.fill(back, with: .linearGradient(fold, startPoint: start, endPoint: end))
                    curl.stroke(back, with: .color(.white.opacity(0.9)), lineWidth: line)
                }
            }
        }
        .padding(-bleed)
        .shadow(color: Self.ink.opacity(0.46), radius: 1.1, y: 0.8)
        .overlay {
            if moving {
                ShimmerSweep(color: .white.opacity(0.27))
                    .rotationEffect(.degrees(18))
                    .mask(outline)
                    .allowsHitTesting(false)
            }
        }
    }

    private var spectrum: Gradient {
        let color = NSColor(tint).usingColorSpace(.sRGB) ?? .systemBlue
        let hue = Double(color.hueComponent)
        let chroma = Double(color.saturationComponent)
        return Gradient(colors: [0.32, 0.14, 0, -0.16, -0.46, -0.65].map { delta in
            Color(hue: (hue + delta + 1).truncatingRemainder(dividingBy: 1),
                  saturation: 0.12 + 0.36 * chroma, brightness: 0.98)
        })
    }

    private func decorations(in context: inout GraphicsContext, size: CGFloat) {
        let pitch = size / 40
        var dots = Path()
        for row in 22...39 {
            let radius = pitch * CGFloat(row - 21) / 56
            for col in 0..<40 {
                let point = CGPoint(x: pitch * (CGFloat(col) + (row.isMultiple(of: 2) ? 0 : 0.5)), y: pitch * CGFloat(row))
                dots.addEllipse(in: CGRect(origin: point, size: .zero).insetBy(dx: -radius, dy: -radius))
            }
        }
        context.fill(dots, with: .color(Self.ink.opacity(0.18)))
        for (x, y, r): (CGFloat, CGFloat, CGFloat) in [(0.26, 0.26, 0.037), (0.305, 0.18, 0.018), (0.44, 0.79, 0.033)] {
            var star = Path()
            star.move(to: CGPoint(x: 0, y: -1.2))
            for (dx, dy): (CGFloat, CGFloat) in [(1, 0), (0, 1.2), (-1, 0), (0, -1.2)] {
                star.addQuadCurve(to: CGPoint(x: dx, y: dy), control: .zero)
            }
            star = star.applying(CGAffineTransform(translationX: x * size, y: y * size)
                .rotated(by: -0.2).scaledBy(x: r * size, y: r * size))
            context.fill(star, with: .color(.white))
            context.stroke(star, with: .color(Self.ink), style: StrokeStyle(lineWidth: size * 0.005, lineJoin: .round))
        }
    }
}
