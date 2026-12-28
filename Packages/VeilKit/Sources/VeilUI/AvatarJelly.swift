import Accelerate
import SwiftUI

/// Colour and lighting are separate so dragging the colour well only changes the tint.
struct AvatarJelly: View {
    let outline: AvatarOutline
    let tint: Color
    let size: CGFloat

    var body: some View {
        LinearGradient(colors: [tint.opacity(0.72), tint.opacity(0.97), tint.opacity(0.72)],
                       startPoint: .top, endPoint: .bottom)
            .overlay {
                if let light = JellyLight.image(outline, side: size < 48 ? 84 : 240) {
                    Image(decorative: light, scale: 1).resizable().interpolation(.high)
                }
            }
            .overlay {
                if size >= 48 { bubbles }
            }
            .clipShape(outline)
            .overlay(outline.stroke(.black.opacity(0.13), lineWidth: max(0.5, size * 0.006)))
            .shadow(color: tint.opacity(0.24), radius: size * 0.027, y: size * 0.026)
    }

    private var bubbles: some View {
        Canvas { context, box in
            let face = outline.path(in: CGRect(origin: .zero, size: box))
            for (x, y, r): (CGFloat, CGFloat, CGFloat) in [(0.33, 0.745, 0.021), (0.28, 0.70, 0.011),
                                                          (0.71, 0.26, 0.015), (0.665, 0.22, 0.008)] {
                let radius = r * box.width
                let mid = CGPoint(x: x * box.width, y: y * box.height)
                let bounds = CGRect(origin: mid, size: .zero).insetBy(dx: -radius, dy: -radius)
                guard face.contains(bounds.origin), face.contains(CGPoint(x: bounds.maxX, y: bounds.maxY)) else { continue }
                let bubble = Path(ellipseIn: bounds)
                let gloss = Gradient(colors: [.white.opacity(0.9), .white.opacity(0.08), .black.opacity(0.13), .white.opacity(0.72)])
                context.fill(bubble, with: .linearGradient(gloss, startPoint: CGPoint(x: mid.x, y: mid.y - radius),
                                                          endPoint: CGPoint(x: mid.x, y: mid.y + radius)))
                context.stroke(bubble, with: .color(.white.opacity(0.45)), lineWidth: radius * 0.2)
            }
        }
    }
}

@MainActor
private enum JellyLight {
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 6 * 1024 * 1024
        return cache
    }()

    static func image(_ outline: AvatarOutline, side: Int) -> CGImage? {
        let key = "\(outline.form.rawValue).\(side)" as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let height = relief(outline, side: side) else { return nil }
        let stride = side + 2
        let slope = Float(side) * 0.26
        var pixels = [UInt32](repeating: 0, count: side * side)
        for y in 0..<side {
            for x in 0..<side {
                let i = (y + 1) * stride + x + 1
                let u = (Float(x) + 0.5) / Float(side) - 0.5
                let v = (Float(y) + 0.5) / Float(side) - 0.5
                // Surface normals follow the soft edge as well as the larger dome.
                let dx = (height[i - 1] - height[i + 1]) * slope + u * 0.86
                let dy = (height[i - stride] - height[i + stride]) * slope + v * 0.86
                let z = 1 / sqrt(1 + dx * dx + dy * dy)
                let nx = dx * z, ny = dy * z
                let keyLight = max(0, -0.44 * nx - 0.58 * ny + 0.685 * z)
                let rim = max(0, 0.76 * nx - 0.23 * ny + 0.608 * z)
                let glint = min(1, pow(keyLight, 84) * 1.9) + pow(rim, 110) * 0.82
                // Light pools along the lower inside edge of the translucent surface.
                let glow = max(0, ny) * z * 1.24
                let edge = exp(-pow((height[i] - 0.56) / 0.052, 2)) * (0.24 + 0.16 * ny)
                let shade = glint + edge + glow + pow(keyLight, 5) * 0.26 - 0.45 * (1 - z) - v * 0.28
                let alpha = UInt32(min(1, abs(shade)) * 255)
                let white = shade > 0 ? alpha : 0
                pixels[y * side + x] = ((white << 24) | (white << 16) | (white << 8) | alpha).bigEndian
            }
        }
        let bytes = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: bytes as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                                  space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        cache.setObject(image, forKey: key, cost: bytes.count)
        return image
    }

    /// Floating-point heights keep the reflected highlights smooth as the surface bends.
    private static func relief(_ outline: AvatarOutline, side: Int) -> [Float]? {
        let n = side + 2
        let format: CGBitmapInfo = [.floatComponents, .byteOrder32Little]
        guard let mask = CGContext(data: nil, width: n, height: n, bitsPerComponent: 32, bytesPerRow: n * 4,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: format.rawValue),
              let data = mask.data else { return nil }
        mask.translateBy(x: 0, y: CGFloat(n))
        mask.scaleBy(x: 1, y: -1)
        mask.setFillColor(gray: 1, alpha: 1)
        mask.addPath(outline.path(in: CGRect(x: 1, y: 1, width: side, height: side)).cgPath)
        mask.fillPath()
        let sigma = Float(side) * 0.1
        let radius = Int(ceil(sigma * 3))
        let weights = (-radius...radius).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let total = weights.reduce(0, +)
        let kernel = weights.map { $0 / total }
        let count = UInt32(kernel.count)
        let length = vImagePixelCount(n)
        var result = [Float](repeating: 0, count: n * n)
        let error = withExtendedLifetime(mask) {
            result.withUnsafeMutableBytes { output in
                var source = vImage_Buffer(data: data, height: length, width: length, rowBytes: n * 4)
                var target = vImage_Buffer(data: output.baseAddress, height: length, width: length, rowBytes: n * 4)
                return vImageSepConvolve_PlanarF(&source, &target, nil, 0, 0, kernel, count, kernel, count,
                                                0, 0, vImage_Flags(kvImageBackgroundColorFill))
            }
        }
        return error == kvImageNoError ? result : nil
    }
}
