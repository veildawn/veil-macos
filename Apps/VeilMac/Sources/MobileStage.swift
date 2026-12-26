import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

/// Device canvas: thin optional bezel, aspect-preserving fit/zoom/pan, and
/// native mouse/trackpad routing that never confuses touch with zoom.
struct MobileStage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let image: CGImage?
    let usb: MobileUSBPreview?
    let frame: VPMobileFrame
    let device: VPMobileDevice
    let bezel: Bool
    let enabled: Bool
    let feedback: VPMobileActivity?
    let showsAgent: Bool
    let acting: Bool
    @Binding var zoom: CGFloat
    @Binding var pan: CGSize
    let onTouch: (VPMobileAction) -> Void

    private var source: CGSize {
        usb?.pixels ?? CGSize(width: CGFloat(frame.width), height: CGFloat(frame.height))
    }

    var body: some View {
        GeometryReader { proxy in
            let inset: CGFloat = bezel ? (device.tablet ? 9 : 6) : 0
            let insetX = inset + (proxy.size.width >= 520 ? 20 : 12)
            let insetY = inset + (proxy.size.height >= 540 ? 16 : 10)
            let inner = CGSize(width: max(1, proxy.size.width - insetX * 2), height: max(1, proxy.size.height - insetY * 2))
            let rect = MobileWorkspace.fit(source, in: inner, zoom: zoom, pan: pan).offsetBy(dx: insetX, dy: insetY)
            let radius = min(rect.width, rect.height) * (device.tablet ? 0.044 : device.android ? 0.077 : 0.12)
            let innerCorner: CGFloat = bezel ? radius : 0
            ZStack(alignment: .topLeading) {
                Color.clear.frame(width: proxy.size.width, height: proxy.size.height)
                if bezel {
                    RoundedRectangle(cornerRadius: innerCorner + inset, style: .continuous)
                        .fill(Color(white: 0.075))
                        .overlay {
                            RoundedRectangle(cornerRadius: innerCorner + inset, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.32), lineWidth: 1.25)
                        }
                        .frame(width: rect.width + inset * 2, height: rect.height + inset * 2)
                        .position(x: rect.midX, y: rect.midY)
                        .shadow(color: .black.opacity(0.14), radius: 6, y: 3)
                }
                Group {
                    if let usb {
                        MobileUSBLayer(preview: usb, radius: innerCorner).id(usb.id)
                    } else if frame.contextID != 0 {
                        MobilePreviewLayer(contextID: frame.contextID, pixels: source, radius: innerCorner)
                    } else if let image {
                        Image(decorative: image, scale: 1).resizable().interpolation(.medium)
                            .clipShape(RoundedRectangle(cornerRadius: innerCorner, style: .continuous))
                    }
                }
                .frame(width: max(0, rect.width), height: max(0, rect.height))
                .overlay {
                    if showsAgent {
                        AgentEdgeGlow(animated: !reduceMotion, acting: acting, cornerRadius: innerCorner)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .transition(.opacity.animation(reduceMotion ? nil : .easeInOut(duration: 0.35)))
                    }
                }
                .position(x: rect.midX, y: rect.midY)
                if let feedback, feedback.width == frame.width, feedback.height == frame.height,
                   feedback.width > 0, feedback.height > 0 {
                    MobileTouchFeedback(event: feedback, rect: rect, cornerRadius: innerCorner)
                        .id(feedback.timestampMs)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
                StageInputView(imageRect: rect, source: source, frameID: frame.frameID, enabled: enabled,
                               keyboard: frame.simulatorInput, zoom: zoom, pan: pan,
                               onZoom: { z, p in zoom = min(5, max(1, z)); pan = z <= 1 ? .zero : p },
                               onPan: { pan = CGSize(width: pan.width + $0, height: pan.height + $1) },
                               onReset: reset, onTouch: onTouch)
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .background {
            HStack {
                Button("devices.fit") { reset() }.keyboardShortcut("0", modifiers: .command).hidden()
                Button("devices.zoom") { zoom = min(5, zoom * 1.25) }.keyboardShortcut("+", modifiers: .command).hidden()
                Button("devices.zoomOut") { zoom = max(1, zoom / 1.25); if zoom == 1 { reset() } }.keyboardShortcut("-", modifiers: .command).hidden()
            }.frame(width: 0, height: 0).opacity(0)
        }
        .accessibilityLabel(Text(verbatim: device.displayName))
    }

    private func reset() { zoom = 1; pan = .zero }
}

/// Keep the animation clock local to one gesture across live preview updates.
private struct MobileTouchFeedback: View {
    let event: VPMobileActivity
    let rect: CGRect
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var received = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { tick in
            Canvas { context, _ in
                context.clip(to: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: rect))
                draw(in: &context, elapsed: max(0, tick.date.timeIntervalSince(received)))
            }
        }
    }

    private func draw(in context: inout GraphicsContext, elapsed: TimeInterval) {
        func point(_ x: UInt32, _ y: UInt32) -> CGPoint {
            CGPoint(x: rect.minX + CGFloat(x) / CGFloat(event.width) * rect.width,
                    y: rect.minY + CGFloat(y) / CGFloat(event.height) * rect.height)
        }

        let start = point(event.x, event.y)
        let swipe = event.operation == .swipe && !event.isHold
        let end = swipe ? point(event.endX, event.endY) : start
        let duration = Double(event.durationMs) / 1000
        let delay = max(0, received.timeIntervalSince1970 - Double(event.timestampMs) / 1000)
        // A short swipe may already be over when the first frame arrives.
        // Keep its direction readable without stretching a live long press.
        let lift: TimeInterval
        if swipe { lift = max(0.22, duration - delay) }
        else if event.isHold { lift = max(0.12, duration - delay) }
        else { lift = 0.28 }
        let release = reduceMotion ? 0 : max(0, min(1, (elapsed - lift) / 0.32))
        guard release < 1 else { return }

        let progress = reduceMotion ? 1 : min(1, elapsed / lift)
        let finger = CGPoint(x: start.x + (end.x - start.x) * progress,
                             y: start.y + (end.y - start.y) * progress)
        let ink = Color.accentColor
        context.opacity = 1 - release * release
        if swipe, start != finger {
            let tail = CGPoint(x: start.x + (finger.x - start.x) * release,
                               y: start.y + (finger.y - start.y) * release)
            let gradient = Gradient(colors: [ink.opacity(0.06), ink.opacity(0.32), ink.opacity(0.68)])
            var trail = Path()
            trail.move(to: tail)
            trail.addLine(to: finger)
            context.stroke(trail, with: .linearGradient(gradient, startPoint: tail, endPoint: finger),
                           style: StrokeStyle(lineWidth: 4, lineCap: .round))
        }

        func circle(_ radius: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: finger.x - radius, y: finger.y - radius, width: radius * 2, height: radius * 2))
        }

        let press = reduceMotion ? 1 : min(1, elapsed / 0.12)
        let radius = 16 - 4 * press
        context.fill(circle(radius), with: .color(ink.opacity(0.15)))
        context.stroke(circle(radius), with: .color(ink.opacity(0.35)), lineWidth: 1)
        let dot = circle(5 + 1.5 * press - 2 * release)
        context.fill(dot, with: .color(ink.opacity(0.78)))
        context.stroke(dot, with: .color(.white.opacity(0.9)), lineWidth: 1.5)

        if event.isHold {
            let fraction = reduceMotion ? 1 : min(1, (elapsed + delay) / duration)
            var ring = Path()
            ring.addArc(center: finger, radius: 17, startAngle: .degrees(-90),
                        endAngle: .degrees(360 * fraction - 90), clockwise: false)
            context.stroke(ring, with: .color(ink.opacity(0.8)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        } else if !reduceMotion {
            let wave = swipe ? release : min(1, elapsed / 0.5)
            let expansion = 1 - (1 - wave) * (1 - wave)
            context.stroke(circle(12 + 15 * expansion), with: .color(ink.opacity(0.55 * (1 - wave))), lineWidth: 1.5)
        }
    }
}

/// AppKit input surface: pinch-to-zoom, ⌘+scroll zoom, Space+drag pan,
/// background double-click reset, and tap/swipe touch in source pixels.
private struct StageInputView: NSViewRepresentable {
    var imageRect: CGRect
    var source: CGSize
    var frameID: String
    var enabled: Bool
    var keyboard: Bool
    var zoom: CGFloat
    var pan: CGSize
    var onZoom: (CGFloat, CGSize) -> Void
    var onPan: (CGFloat, CGFloat) -> Void
    var onReset: () -> Void
    var onTouch: (VPMobileAction) -> Void

    func makeNSView(context: Context) -> InputNSView {
        let view = InputNSView()
        sync(view)
        return view
    }

    func updateNSView(_ view: InputNSView, context: Context) { sync(view) }

    private func sync(_ view: InputNSView) {
        view.imageRect = imageRect
        view.source = source
        view.frameID = frameID
        view.enabled = enabled
        view.keyboard = keyboard
        view.zoom = zoom
        view.pan = pan
        view.onZoom = onZoom
        view.onPan = onPan
        view.onReset = onReset
        view.onTouch = onTouch
    }

    final class InputNSView: NSView {
        var imageRect: CGRect = .zero
        var source: CGSize = .zero
        var frameID = "" {
            didSet { if oldValue != frameID { resetInput() } }
        }
        var enabled = false {
            didSet { if oldValue && !enabled { resetInput() } }
        }
        var keyboard = false
        var zoom: CGFloat = 1
        var pan = CGSize.zero
        var onZoom: ((CGFloat, CGSize) -> Void)?
        var onPan: ((CGFloat, CGFloat) -> Void)?
        var onReset: (() -> Void)?
        var onTouch: ((VPMobileAction) -> Void)?

        private var start = CGPoint.zero
        private var last = CGPoint.zero
        private var beganAt: TimeInterval = 0
        private var dragging = false
        private var panMode = false
        private var spaceDown = false
        private var usedSpaceForPan = false

        override var acceptsFirstResponder: Bool { true }

        private func resetInput() {
            dragging = false
            spaceDown = false
            usedSpaceForPan = false
        }

        override func resignFirstResponder() -> Bool {
            resetInput()
            return super.resignFirstResponder()
        }

        private func type(_ operation: VPMobileOperation, _ value: String) {
            guard keyboard, enabled, !frameID.isEmpty else { return }
            onTouch?(.with { $0.frameID = frameID; $0.operation = operation; $0.argument = value })
        }

        // Only the focused canvas accepts typing. Leave the thread composer,
        // application shortcuts and all other device windows alone.
        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                super.keyDown(with: event); return
            }
            if event.keyCode == 49 {
                if !spaceDown { usedSpaceForPan = false }
                spaceDown = true
                return
            }
            guard keyboard, enabled else { super.keyDown(with: event); return }
            let special: [UInt16: String] = [36: "enter", 76: "enter", 48: "tab", 51: "delete", 53: "escape",
                                             123: "left", 124: "right", 125: "down", 126: "up"]
            if let key = special[event.keyCode] { type(.hardwareKey, key) }
            else if let value = event.characters, !value.isEmpty, value.utf8.allSatisfy({ (32...126).contains($0) }) {
                type(.text, value)
            } else { super.keyDown(with: event) }
        }

        override func keyUp(with event: NSEvent) {
            if event.keyCode == 49 && spaceDown {
                spaceDown = false
                if !usedSpaceForPan { type(.text, " ") }
            } else { super.keyUp(with: event) }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self, keyboard, enabled,
                  event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
                  event.charactersIgnoringModifiers == "v" else { return super.performKeyEquivalent(with: event) }
            guard let text = NSPasteboard.general.string(forType: .string),
                  VPMobileArguments.validPaste(text) else { NSSound.beep(); return true }
            type(.pasteText, text)
            return true
        }

        private func local(_ event: NSEvent) -> CGPoint {
            let p = convert(event.locationInWindow, from: nil)
            return CGPoint(x: p.x, y: bounds.height - p.y)
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            let p = local(event)
            if event.clickCount == 2, !imageRect.contains(p) {
                onReset?(); return
            }
            start = p; last = p
            beganAt = event.timestamp
            dragging = true
            if spaceDown { usedSpaceForPan = true }
            panMode = spaceDown || !enabled || !imageRect.contains(p) || (event.modifierFlags.contains(.command) && zoom > 1)
        }

        override func mouseDragged(with event: NSEvent) {
            guard dragging else { return }
            let p = local(event)
            if panMode && zoom > 1 {
                onPan?(p.x - last.x, p.y - last.y)
            }
            last = p
        }

        override func mouseUp(with event: NSEvent) {
            defer { dragging = false }
            guard dragging, !panMode, enabled,
                  let action = MobileWorkspace.gesture(from: start, to: local(event), seconds: event.timestamp - beganAt,
                                                       in: imageRect, pixels: source, frameID: frameID) else { return }
            onTouch?(action)
        }

        override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.command) {
                let factor = exp(Double(event.scrollingDeltaY) * 0.01)
                let next = min(5, max(1, zoom * factor))
                onZoom?(next, pan)
            } else if zoom > 1 {
                onPan?(Double(-event.scrollingDeltaX), Double(-event.scrollingDeltaY))
            } else {
                super.scrollWheel(with: event)
            }
        }

        override func magnify(with event: NSEvent) {
            let next = min(5, max(1, zoom * (1 + event.magnification)))
            onZoom?(next, pan)
        }
    }
}
