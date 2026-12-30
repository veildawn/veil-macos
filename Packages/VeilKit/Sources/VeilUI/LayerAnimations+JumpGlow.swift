import AppKit
import QuartzCore
import SwiftUI

// MARK: Scroll-to-bottom light rim & sonar halo

/// A phase animator on this small symbol can make the entire transcript
/// lay out continuously. Let the compositor play the nudge and its pause.
final class JumpArrowLayerView: AnimationLayerView {
    let icon = NSImageView()

    init() {
        super.init(frame: .zero)
        icon.image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        icon.wantsLayer = true
        addSubview(icon)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutLayers() { icon.frame = bounds }

    override func movedToWindow() {
        guard window != nil else { return teardown() }
        let nudge = CAKeyframeAnimation(keyPath: "transform.translation.y")
        nudge.values = [0, 0, 2.4, 0]
        nudge.keyTimes = [0, 0.75, 0.85, 1]
        nudge.timingFunctions = [.init(name: .linear), .init(name: .easeIn), .init(name: .easeOut)]
        nudge.duration = 2.8
        nudge.repeatCount = .infinity
        nudge.preferredFrameRateRange = DecorationFrameRate.range
        icon.layer?.add(nudge, forKey: "nudge")
    }

    override func teardown() { icon.layer?.removeAnimation(forKey: "nudge") }
}

/// Ambient light ring for the timeline jump-to-bottom button: a slow conic light
/// comet hugging the outer bezel plus an intermittent outward halo wave, drawn on
/// the GPU (30 fps) with no SwiftUI re-evaluation.
struct JumpButtonGlow: View {
    let animated: Bool
    let hovering: Bool

    var body: some View {
        AnimationLayer(make: { JumpGlowLayerView() }) { view, environment in
            view.color = VeilTheme.badge.resolve(in: environment).cgColor
            view.animated = animated
            view.hovering = hovering
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

final class JumpGlowLayerView: AnimationLayerView {
    static let idlePeriod: CFTimeInterval = 4.8
    static let pulseCycle: CFTimeInterval = 3.6
    static let pulseDuration: CFTimeInterval = 1.3

    private static let haloSpecs: [(width: CGFloat, alpha: CGFloat)] = [
        (6, 0.22),
        (12, 0.10),
        (22, 0.045),
    ]
    private static let gradientLocations: [NSNumber] = [
        0.00, 0.10, 0.17, 0.22, 0.28, 0.38, 0.50, 0.64, 0.74, 0.88, 1.00,
    ]

    private let sonarRing = CAShapeLayer()
    private let haloRing = CALayer()
    private let haloGradient = CAGradientLayer()
    private let haloMask = CALayer()
    private var haloBands: [CAShapeLayer] = []

    private let rimRing = CALayer()
    private let rimGradient = CAGradientLayer()
    private let rimMask = CAShapeLayer()

    var color = CGColor(srgbRed: 0.20, green: 0.60, blue: 0.99, alpha: 1) {
        didSet { if color != oldValue { applyColor() } }
    }

    var animated = true {
        didSet {
            guard animated != oldValue else { return }
            applyOpacity(animated: true)
            updateAnimations()
        }
    }

    var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            applyOpacity(animated: true)
        }
    }

    init() {
        super.init(frame: .zero)

        sonarRing.fillColor = nil
        sonarRing.lineWidth = 1.5
        sonarRing.opacity = 0
        hostLayer.addSublayer(sonarRing)

        for gradient in [haloGradient, rimGradient] {
            gradient.type = .conic
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            gradient.locations = Self.gradientLocations
        }

        haloBands = Self.haloSpecs.map { spec in
            let band = CAShapeLayer()
            band.fillColor = nil
            band.strokeColor = CGColor(gray: 0, alpha: spec.alpha)
            band.lineWidth = spec.width
            haloMask.addSublayer(band)
            return band
        }
        haloRing.mask = haloMask
        haloRing.addSublayer(haloGradient)
        hostLayer.addSublayer(haloRing)

        rimMask.fillColor = nil
        rimMask.strokeColor = CGColor(gray: 0, alpha: 1)
        rimMask.lineWidth = 1.5
        rimRing.mask = rimMask
        rimRing.addSublayer(rimGradient)
        hostLayer.addSublayer(rimRing)

        applyColor()
        applyOpacity(animated: false)
    }

    required init?(coder: NSCoder) { nil }

    private func applyColor() {
        let clear = color.copy(alpha: 0.06) ?? color
        let dim = color.copy(alpha: 0.30) ?? color
        let mid = color.copy(alpha: 0.62) ?? color
        let cyan = CGColor(srgbRed: 0.24, green: 0.80, blue: 1.00, alpha: 0.98)
        let cometHead = CGColor(srgbRed: 0.86, green: 0.97, blue: 1.00, alpha: 1.0)
        let electricBlue = CGColor(srgbRed: 0.22, green: 0.56, blue: 0.99, alpha: 0.96)
        let indigoTail = CGColor(srgbRed: 0.46, green: 0.46, blue: 0.98, alpha: 0.72)
        let palette = [
            clear, dim, mid, cyan, cometHead, electricBlue,
            indigoTail, mid, dim, clear, clear,
        ]
        rimGradient.colors = palette
        haloGradient.colors = palette
        sonarRing.strokeColor = color.copy(alpha: 0.85) ?? color
    }

    private func targetOpacities() -> (halo: Float, rim: Float) {
        if !animated { return (0.32, 0.62) }
        return hovering ? (0.92, 1.0) : (0.56, 0.86)
    }

    private func applyOpacity(animated animate: Bool) {
        let target = targetOpacities()
        CATransaction.begin()
        CATransaction.setDisableActions(!animate)
        if animate {
            CATransaction.setAnimationDuration(0.22)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        }
        haloRing.opacity = target.halo
        rimRing.opacity = target.rim
        CATransaction.commit()
    }

    private func outerPath(outset: CGFloat) -> CGPath? {
        let rect = bounds.insetBy(dx: -outset, dy: -outset)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let radius = min(rect.width, rect.height) / 2
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func layoutLayers() {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)

        sonarRing.bounds = bounds
        sonarRing.position = center
        sonarRing.path = outerPath(outset: 0.5)

        let haloPath = outerPath(outset: 0)
        for band in haloBands {
            band.frame = bounds
            band.path = haloPath
        }
        haloMask.frame = bounds
        haloRing.frame = bounds

        rimMask.frame = bounds
        rimMask.path = outerPath(outset: -0.5)
        rimRing.frame = bounds

        // Oversized square around the button center so rotation never uncovers a side.
        let side = ceil(hypot(bounds.width, bounds.height)) + 32
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        for gradient in [haloGradient, rimGradient] {
            gradient.bounds = square
            gradient.position = center
        }

        if window != nil { updateAnimations() }
    }

    override func movedToWindow() {
        if window != nil {
            updateAnimations()
        } else {
            removeLoopingAnimations()
        }
    }

    override func teardown() {
        removeLoopingAnimations()
    }

    private func updateAnimations() {
        guard animated else {
            removeLoopingAnimations()
            return
        }
        if rimGradient.animation(forKey: "turn") == nil {
            for target in [rimGradient, haloGradient] {
                let turn = CABasicAnimation(keyPath: "transform.rotation.z")
                turn.fromValue = 0
                turn.toValue = 2 * Double.pi
                turn.duration = Self.idlePeriod
                turn.repeatCount = .infinity
                turn.timingFunction = CAMediaTimingFunction(name: .linear)
                turn.isRemovedOnCompletion = false
                turn.preferredFrameRateRange = DecorationFrameRate.range
                target.add(turn, forKey: "turn")
            }
        }
        if sonarRing.animation(forKey: "sonar") == nil {
            // Expand the rounded path uniformly on all sides (works for circle and pill).
            let expand = CABasicAnimation(keyPath: "path")
            expand.fromValue = outerPath(outset: 0.5)
            expand.toValue = outerPath(outset: 9)
            expand.duration = Self.pulseDuration
            expand.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.34
            fade.toValue = 0
            fade.duration = Self.pulseDuration

            let width = CABasicAnimation(keyPath: "lineWidth")
            width.fromValue = 1.3
            width.toValue = 0.6
            width.duration = Self.pulseDuration

            // Long group duration leaves a quiet pause between light waves.
            let group = CAAnimationGroup()
            group.animations = [expand, fade, width]
            group.duration = Self.pulseCycle
            group.repeatCount = .infinity
            group.isRemovedOnCompletion = false
            group.preferredFrameRateRange = DecorationFrameRate.range
            sonarRing.add(group, forKey: "sonar")
        }
    }

    private func removeLoopingAnimations() {
        for gradient in [rimGradient, haloGradient] { gradient.removeAnimation(forKey: "turn") }
        sonarRing.removeAnimation(forKey: "sonar")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sonarRing.opacity = 0
        CATransaction.commit()
    }
}
