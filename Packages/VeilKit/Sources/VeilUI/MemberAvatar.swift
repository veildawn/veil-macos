import AppKit
import QuartzCore
import SwiftUI

/// Compact enough for the existing 32-character VPTeamMember.avatar field.
public struct MemberAvatarStyle: Equatable, Sendable {
    public enum Form: String, CaseIterable, Sendable {
        case circle, triangle, diamond, squircle, capsule, hexagon, pebble
        case puff, droplet, spirit, spark, pentagon, octopus, blossom
        case bean, cat, cloud, drop, bunny, blob, tile, peak
        case star, ghost, bear, sprout, heart, flame, fish, flower, mushroom, planet, bat, crown

        /// Narrow heads need a shorter glance, including when the eyes lift.
        var travel: CGFloat {
            switch self {
            case .drop, .peak, .star, .planet, .bat, .spark, .blossom, .triangle: 0.04
            case .diamond, .droplet, .octopus, .pentagon, .cat, .sprout, .heart, .flame, .fish, .flower, .mushroom, .crown: 0.06
            case .circle, .squircle, .capsule, .hexagon, .pebble, .puff, .spirit,
                 .bean, .cloud, .bunny, .blob, .tile, .ghost, .bear: 0.09
            }
        }
    }

    public enum Eyes: String, CaseIterable, Sendable {
        case natural, intent, curious, unsure, smile, surprise, concern, firm, drowsy
        case glance, round, grin, focus, wink, sleepy, calm, squeeze, sparkle, love
    }

    public enum Material: String, CaseIterable, Sendable {
        case flat, plush, jelly, sticker, matrix

        var inset: CGFloat {
            switch self {
            case .flat: 0
            case .plush: 0.06
            case .jelly: 0.025
            case .sticker: 0.065
            case .matrix: 0.025
            }
        }
    }

    public enum Gaze: String, CaseIterable, Sendable {
        case auto = "a", center = "c", up = "u", side = "s"
    }

    public var form: Form
    public var eyes: Eyes
    public var material: Material
    public var gaze: Gaze
    public var animated: Bool

    /// A fixed gaze is already displaced. Move back towards the centre on
    /// that axis so the animated eyes stay inside the silhouette.
    var eyeMotion: CGSize {
        let distance = form.travel
        let dx = gaze == .side ? distance : -distance
        let dy = gaze == .up ? distance : (gaze == .side ? -distance / 2 : -distance)
        return CGSize(width: dx, height: dy)
    }

    public init(form: Form, eyes: Eyes = .glance, material: Material = .flat, gaze: Gaze = .auto, animated: Bool = true) {
        self.form = form
        self.eyes = eyes
        self.material = material
        self.gaze = gaze
        self.animated = animated
    }

    public var token: String {
        let face = "\(form.rawValue).\(eyes.rawValue)"
        let flag = animated ? "1" : "0"
        // Keep the original spelling for existing avatars, even after editing.
        if material == .flat && gaze == .auto { return "v1.\(face).\(flag)" }
        return "v2.\(face).\(material.rawValue).\(gaze.rawValue).\(flag)"
    }

    public init(token: String) {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 4, let form = Form(rawValue: String(parts[1])),
              let eyes = Eyes(rawValue: String(parts[2])), parts.last == "0" || parts.last == "1" else {
            self.init(form: .bean)
            return
        }
        if parts.count == 4, parts[0] == "v1" {
            self.init(form: form, eyes: eyes, animated: parts.last == "1")
        } else if parts.count == 6, parts[0] == "v2",
                  let material = Material(rawValue: String(parts[3])), let gaze = Gaze(rawValue: String(parts[4])) {
            self.init(form: form, eyes: eyes, material: material, gaze: gaze, animated: parts.last == "1")
        } else {
            self.init(form: .bean)
        }
    }
}

public struct MemberAvatarView: View {
    let author: MessageAuthor
    let size: CGFloat
    let active: Bool
    let animate: Bool
    let brushable: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    public init(_ author: MessageAuthor, size: CGFloat, active: Bool = false, animate: Bool = true, brushable: Bool = false) {
        self.author = author
        self.size = size
        self.active = active
        self.animate = animate
        self.brushable = brushable
    }

    public var body: some View {
        let style = MemberAvatarStyle(token: author.glyph)
        let tint = author.tintColor ?? VeilTheme.chatAccent
        let moving = animate && style.animated && !reduceMotion && !author.removed
        let ink = eyeColor(on: tint, material: style.material)
        let outline = AvatarOutline(form: style.form)
        let shadow = AvatarEyeShadow(material: style.material, ink: ink, size: size)
        let inset = size * style.material.inset
        ZStack {
            switch style.material {
            case .flat:
                outline.fill(tint)
                    .overlay(outline.stroke(VeilTheme.primaryText.opacity(0.13), lineWidth: 0.65))
            case .plush:
                AvatarPlush(outline: outline, tint: tint, size: size, brushable: brushable)
                    .padding(-inset)
            case .jelly:
                AvatarJelly(outline: outline, tint: tint, size: size)
            case .sticker:
                AvatarSticker(outline: outline, tint: tint, moving: moving && size >= 48, bleed: inset)
            case .matrix:
                AvatarMatrix(outline: outline, tint: tint)
            }
            if style.form == .cat { CatWhiskers().fill(Color(nsColor: ink)).allowsHitTesting(false) }
            if moving {
                AnimationLayer(make: { AvatarEyesLayer(frame: .zero) }) { view, _ in
                    view.configure(style, ink: ink, shadow: shadow, active: active, hovered: hovered)
                }
                .allowsHitTesting(false)
            } else {
                AvatarEyes(style: style).fill(Color(nsColor: ink))
                    .shadow(color: Color(nsColor: shadow.color), radius: shadow.radius, y: shadow.dy)
                    .allowsHitTesting(false)
            }
        }
        .padding(inset)
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .onHover { if moving { hovered = $0 } }
        .accessibilityHidden(true)
    }

    private func eyeColor(on tint: Color, material: MemberAvatarStyle.Material) -> NSColor {
        guard let rgb = NSColor(tint).usingColorSpace(.sRGB) else { return .white }
        if material == .sticker { return NSColor(srgbRed: 0.1, green: 0.07, blue: 0.23, alpha: 1) }
        if material == .matrix {
            let peak = max(rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
            guard peak > 0.12 else { return .white }
            let light: CGFloat = size < 40 ? 0.55 : 0.32
            func channel(_ value: CGFloat) -> CGFloat { light + (1 - light) * value / peak }
            return NSColor(srgbRed: channel(rgb.redComponent), green: channel(rgb.greenComponent),
                           blue: channel(rgb.blueComponent), alpha: 1)
        }
        let light = 0.21 * rgb.redComponent + 0.72 * rgb.greenComponent + 0.07 * rgb.blueComponent
        // The translucent surface lightens pastel tints around the eyes.
        if material == .jelly { return light > 0.75 ? NSColor(white: 0.22, alpha: 1) : .white }
        return light > 0.82 ? NSColor(white: 0.12, alpha: 1) : .white
    }
}

private struct AvatarEyeShadow {
    let color: NSColor
    let radius: CGFloat
    let dy: CGFloat

    init(material: MemberAvatarStyle.Material, ink: NSColor, size: CGFloat) {
        switch material {
        case .matrix: (color, radius, dy) = (ink.withAlphaComponent(0.9), size * 0.035, 0)
        case .plush: (color, radius, dy) = (.black.withAlphaComponent(0.46), size * 0.012, size * 0.013)
        case .jelly: (color, radius, dy) = (.black.withAlphaComponent(0.28), max(0.5, size * 0.016), size * 0.012)
        case .sticker, .flat: (color, radius, dy) = (.clear, 0, 0)
        }
    }
}

private struct CatWhiskers: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for offset in [CGFloat(0), 4, 8] {
            path.move(to: CGPoint(x: 35, y: 35 + offset * 0.3))
            path.addLine(to: CGPoint(x: 18, y: 35 + offset))
            path.addLine(to: CGPoint(x: 33, y: 37 + offset * 0.3))
            path.closeSubpath()
        }
        return path.applying(CGAffineTransform(scaleX: rect.width / 64, y: rect.height / 64))
    }
}

/// The render server plays both tracks. Nothing invalidates a SwiftUI row per frame.
private final class AvatarEyesLayer: AnimationLayerView {
    private let face = CAShapeLayer()
    private var style: MemberAvatarStyle?
    private var active = false
    private var hovered = false
    private let phase = Double.random(in: 0..<1)

    func configure(_ next: MemberAvatarStyle, ink: NSColor, shadow: AvatarEyeShadow, active: Bool, hovered: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if face.superlayer == nil { hostLayer.addSublayer(face) }
        face.fillColor = ink.cgColor
        face.shadowOpacity = Float(shadow.color.alphaComponent)
        face.shadowColor = shadow.color.withAlphaComponent(1).cgColor
        face.shadowRadius = shadow.radius
        face.shadowOffset = CGSize(width: 0, height: shadow.dy)
        guard style != next || self.active != active || self.hovered != hovered else { return }
        style = next
        self.active = active
        self.hovered = hovered
        face.path = nil
        layoutLayers()
    }

    override func layoutLayers() {
        guard let style, bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.backingScaleFactor ?? 2
        guard face.path == nil || face.bounds != bounds || face.contentsScale != scale else { return }
        let eyes = AvatarEyes(style: style)
        face.bounds = bounds
        face.anchorPoint = CGPoint(x: eyes.center.x / 64, y: eyes.center.y / 64)
        face.position = CGPoint(x: bounds.width * face.anchorPoint.x, y: bounds.height * face.anchorPoint.y)
        face.contentsScale = scale
        face.path = eyes.path(in: bounds).cgPath
        updateMotion()
    }

    override func movedToWindow() { updateMotion() }
    override func teardown() { face.removeAllAnimations() }

    private func updateMotion() {
        face.removeAllAnimations()
        guard window != nil, face.path != nil, let style else { return }
        let duration = (active ? 2.2 : 5.4) + phase * 1.1
        func track(_ key: String, _ values: [CGFloat], _ times: [NSNumber]) {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values
            animation.keyTimes = times
            animation.duration = duration
            animation.timeOffset = phase * duration
            animation.preferredFrameRateRange = DecorationFrameRate.range
            animation.repeatCount = .infinity
            face.add(animation, forKey: key)
        }
        track("transform.scale.y", [1, 1, 0.11, 1, 1], [0, 0.46, 0.48, 0.51, 1])
        let dx = bounds.width * style.eyeMotion.width
        track("transform.translation.x", [0, 0, dx, dx, 0, 0], [0, 0.16, 0.22, 0.47, 0.54, 1])
        if active || hovered {
            let dy = bounds.height * style.eyeMotion.height
            track("transform.translation.y", [0, dy, 0, dy / 2, 0, 0], [0, 0.1, 0.2, 0.28, 0.36, 1])
        }
    }
}
