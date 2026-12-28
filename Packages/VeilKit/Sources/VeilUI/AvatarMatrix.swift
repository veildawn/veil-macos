import SwiftUI

/// Both the lamps in the glass and the lit eyes use this grid. At chat sizes
/// the eyes become continuous shapes so that thin expressions stay legible.
struct AvatarMatrix: View {
    let outline: AvatarOutline
    let tint: Color

    nonisolated static func emitters(in path: Path, size: CGFloat) -> Path {
        let pitch = max(1.5, size / 42)
        let bounds = path.boundingRect
        let radius = pitch * 0.41
        var dots = Path()
        for y in stride(from: floor(bounds.minY / pitch) * pitch, through: bounds.maxY, by: pitch) {
            for x in stride(from: floor(bounds.minX / pitch) * pitch, through: bounds.maxX, by: pitch) {
                guard path.contains(CGPoint(x: x, y: y)) else { continue }
                dots.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
            }
        }
        return dots
    }

    var body: some View {
        Canvas { context, size in
            let side = size.width
            let face = outline.path(in: CGRect(origin: .zero, size: size))
            let rim = max(0.7, side * 0.019)
            let lower = CGPoint(x: side * 0.68, y: side)
            let metal = Gradient(colors: [.white, .gray, .black, .gray, Color(white: 0.12)])
            context.stroke(face.offsetBy(dx: 0, dy: rim * 0.72), with: .color(.black),
                           style: StrokeStyle(lineWidth: rim * 1.6, lineJoin: .round))
            context.stroke(face, with: .linearGradient(metal, startPoint: .zero, endPoint: lower),
                           style: StrokeStyle(lineWidth: rim * 2, lineJoin: .round))
            context.stroke(face, with: .color(tint.opacity(0.32)), lineWidth: rim)
            context.clip(to: face)
            context.fill(face, with: .color(Color(red: 0.032, green: 0.036, blue: 0.067)))
            context.fill(face, with: .color(tint.opacity(0.095)))
            let sheen = Gradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .white.opacity(0.115), location: 0.23),
                .init(color: .clear, location: 0.52),
                .init(color: .white.opacity(0.05), location: 1)
            ])
            context.fill(face, with: .linearGradient(sheen, startPoint: .zero, endPoint: lower))
            if side >= 24 {
                let pitch = max(1.5, side / 42)
                var grid = Path()
                for y in stride(from: 0, through: side, by: pitch) {
                    for x in stride(from: 0, through: side, by: pitch) {
                        let point = CGPoint(x: x, y: y)
                        grid.addEllipse(in: CGRect(origin: point, size: .zero).insetBy(dx: -pitch * 0.33, dy: -pitch * 0.33))
                    }
                }
                context.fill(grid, with: .color(tint.opacity(0.12)))
                context.fill(grid, with: .color(.white.opacity(0.06)))
            }
            context.stroke(face, with: .color(.black.opacity(0.4)), lineWidth: rim * 2.2)
        }
        .shadow(color: .black.opacity(0.22), radius: 0.7, y: 0.6)
    }
}
