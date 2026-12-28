import AppKit
import SwiftUI

/// The coat is independent of the eyes. A chat full of the same member only
/// needs one small bitmap, and blinking never regenerates the fibres.
struct AvatarPlush: View {
    let outline: AvatarOutline
    let tint: Color
    let size: CGFloat
    let brushable: Bool

    @GestureState private var brush: DragGesture.Value?

    var body: some View {
        let coat = PlushCoat.image(outline: outline, tint: tint, size: size, brush: brush)
        if let coat {
            let image = Image(decorative: coat, scale: 1)
                .resizable()
                .interpolation(.high)
            if brushable {
                image.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).updating($brush) { value, state, _ in state = value })
            } else {
                image
            }
        } else {
            outline.fill(tint)
        }
    }
}

@MainActor
private enum PlushCoat {
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static func image(outline: AvatarOutline, tint: Color, size: CGFloat, brush: DragGesture.Value?) -> CGImage? {
        guard size > 0, let color = NSColor(tint).usingColorSpace(.sRGB) else { return nil }
        let n = size < 48 ? 96 : 336
        let key = "\(outline.form.rawValue).\(n).\(color.redComponent).\(color.greenComponent).\(color.blueComponent)" as NSString
        if brush == nil, let cached = cache.object(forKey: key) { return cached }
        let contact = brush.map { CGPoint(x: $0.location.x / size, y: $0.location.y / size) }
        let comb = brush.map { atan2($0.translation.height, $0.translation.width) } ?? 0
        guard let coat = texture(outline: outline, n: n, contact: contact, comb: comb) else { return nil }
        let palette = shades(of: color)
        let pixels = coat.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in buffer.map { palette[Int($0)] } }
        let bytes = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: bytes as CFData), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                                  space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        if brush == nil { cache.setObject(image, forKey: key, cost: n * n * 4) }
        return image
    }

    // One byte per texel. Zero is transparent and the other values index
    // the tint ramp. Keep the neutral coat when the colour picker changes.
    private static let textures: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private static func texture(outline: AvatarOutline, n: Int, contact: CGPoint?, comb: CGFloat) -> Data? {
        let key = "\(outline.form.rawValue).\(n)" as NSString
        if contact == nil, let cached = textures.object(forKey: key) { return cached as Data }
        let side = CGFloat(n)
        let box = CGRect(x: 0, y: 0, width: side, height: side)
        let inset = side * MemberAvatarStyle.Material.plush.inset
        let shape = outline.path(in: box.insetBy(dx: inset, dy: inset))
        guard let mask = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        mask.translateBy(x: 0, y: side)
        mask.scaleBy(x: 1, y: -1)
        mask.setShouldAntialias(false)
        mask.setFillColor(gray: 0.5, alpha: 1)
        mask.addPath(shape.cgPath)
        mask.fillPath()
        guard let bytes = mask.data else { return nil }
        let roots = withExtendedLifetime(mask) {
            Array(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: n * n))
        }
        var coat = roots
        var random = FibreNoise()
        for _ in 0..<(n * n / 2) {
            let x = random.next(), y = random.next()
            guard roots[Int(y * side) * n + Int(x * side)] != 0 else { continue }
            // Part the pile just above the face. Small tufts share an angle,
            // while individual fibres differ in length, light and curl.
            let dx = x - 0.45, dy = y - 0.29
            let tuft = sin(53 * x + cos(39 * y)) * 0.22 + cos(63 * y - 20 * x) * 0.17
            var angle = atan2(dy, dx) + tuft + (random.next() - 0.5) * 1.25
            var light = 0.77 - y * 0.44 - 0.15 * x - (dx * dx + dy * dy) * 0.22
            light += tuft * 0.08 + (random.next() - 0.5) * 0.39
            if let contact {
                let weight = max(0, 1 - hypot(x - contact.x, y - contact.y) * 5.6)
                if weight > 0 {
                    angle += atan2(sin(comb - angle), cos(comb - angle)) * weight
                    light -= weight * 0.33
                }
            }
            let shade = min(255, max(1, Int(light * 255)))
            let length = Int(side * (0.016 + 0.043 * random.next()))
            let curl = (random.next() - 0.5) * 0.4 / CGFloat(length)
            var u = x * side, v = y * side
            var vx = cos(angle), vy = sin(angle)
            for _ in 0..<length {
                let col = Int(u), row = Int(v)
                guard col >= 0, col < n, row >= 0, row < n else { break }
                let index = row * n + col
                let previous = Int(coat[index])
                coat[index] = UInt8(previous == 0 ? shade : (previous + shade * 2) / 3)
                u += vx
                v += vy
                vx -= vy * curl
                vy += vx * curl
            }
        }
        let data = Data(coat)
        if contact == nil { textures.setObject(data as NSData, forKey: key, cost: data.count) }
        return data
    }

    private static func shades(of color: NSColor) -> [UInt32] {
        (0...255).map { i in
            if i == 0 { return 0 }
            let value = CGFloat(i) / 255 - 0.5
            func channel(_ c: CGFloat) -> UInt32 {
                let base = 0.04 + c * 0.94
                let level = value < 0 ? base * (1 + value * 1.15) : base + (1 - base) * value * 0.87
                return UInt32(min(255, max(0, level * 255)))
            }
            let red = channel(color.redComponent), green = channel(color.greenComponent), blue = channel(color.blueComponent)
            return ((red << 24) | (green << 16) | (blue << 8) | 255).bigEndian
        }
    }
}

/// A fixed seed keeps every strand in place when the tint changes.
private struct FibreNoise {
    private var seed: UInt32 = 0x6a09e667

    mutating func next() -> CGFloat {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return CGFloat(seed) / 4_294_967_296
    }
}
