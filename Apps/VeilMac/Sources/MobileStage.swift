import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

/// Device canvas: thin optional bezel, aspect-preserving fit/zoom/pan, and
/// native mouse/trackpad routing that never confuses touch with zoom.
struct MobileStage: View {
    let image: NSImage
    let frame: VPMobileFrame
    let device: VPMobileDevice
    let bezel: Bool
    let enabled: Bool
    let feedback: VPMobileActivity?
    @Binding var zoom: CGFloat
    @Binding var pan: CGSize
    let onTouch: (VPMobileAction) -> Void

    private var source: CGSize {
        frame.width > 0 && frame.height > 0 ? CGSize(width: CGFloat(frame.width), height: CGFloat(frame.height)) : image.size
    }

    private var inset: CGFloat { bezel ? (device.tablet ? 13 : device.android ? 9 : 11) : 2 }

    private var innerCorner: CGFloat {
        guard bezel else { return 2 }
        return device.tablet ? 18 : device.android ? 22 : 34
    }

    var body: some View {
        GeometryReader { proxy in
            // Breathing room between the outer bezel and stage edges. Touch mapping
            // uses `rect` (the screen content), so margin never affects tap accuracy.
            let marginX: CGFloat = proxy.size.width >= 520 ? 36 : 24
            let marginY: CGFloat = 20
            let insetX = inset + marginX
            let insetY = inset + marginY
            let inner = CGSize(width: max(1, proxy.size.width - insetX * 2), height: max(1, proxy.size.height - insetY * 2))
            let rect = MobileWorkspace.fit(source, in: inner, zoom: zoom, pan: pan).offsetBy(dx: insetX, dy: insetY)
            ZStack(alignment: .topLeading) {
                Color.clear.frame(width: proxy.size.width, height: proxy.size.height)
                if bezel {
                    RoundedRectangle(cornerRadius: innerCorner + inset, style: .continuous)
                        .fill(Color(red: 0.11, green: 0.11, blue: 0.12))
                        .overlay {
                            RoundedRectangle(cornerRadius: innerCorner + inset, style: .continuous)
                                .stroke(Color.white.opacity(0.22), lineWidth: 1)
                        }
                        .frame(width: rect.width + inset * 2, height: rect.height + inset * 2)
                        .position(x: rect.midX, y: rect.midY)
                        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                }
                Image(nsImage: image)
                    .resizable().interpolation(.high)
                    .frame(width: max(0, rect.width), height: max(0, rect.height))
                    .clipShape(RoundedRectangle(cornerRadius: innerCorner, style: .continuous))
                    .position(x: rect.midX, y: rect.midY)
                if let feedback, feedback.width > 0, feedback.height > 0 {
                    feedbackOverlay(feedback, rect: rect)
                }
                StageInputView(imageRect: rect, source: source, frameID: frame.frameID, enabled: enabled, zoom: zoom, pan: pan,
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
                Button("devices.zoomOut") { zoom = max(1, zoom / 1.25) }.keyboardShortcut("-", modifiers: .command).hidden()
            }.frame(width: 0, height: 0).opacity(0)
        }
        .accessibilityLabel(Text(verbatim: device.displayName))
    }

    private func reset() { zoom = 1; pan = .zero }

    private func feedbackOverlay(_ event: VPMobileActivity, rect: CGRect) -> some View {
        let start = CGPoint(x: rect.minX + CGFloat(event.x) / CGFloat(event.width) * rect.width,
                            y: rect.minY + CGFloat(event.y) / CGFloat(event.height) * rect.height)
        if event.operation == .swipe {
            let end = CGPoint(x: rect.minX + CGFloat(event.endX) / CGFloat(event.width) * rect.width,
                              y: rect.minY + CGFloat(event.endY) / CGFloat(event.height) * rect.height)
            return AnyView(Path { p in
                p.move(to: start); p.addLine(to: end)
            }.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
            .background(Circle().fill(Color.accentColor).frame(width: 12, height: 12).position(end))
            .overlay(Circle().fill(Color.accentColor.opacity(0.85)).frame(width: 18, height: 18).position(start)))
        }
        return AnyView(Circle().fill(Color.accentColor.opacity(0.24))
            .frame(width: 34, height: 34).overlay(Circle().stroke(Color.accentColor, lineWidth: 2.5))
            .position(start))
    }
}

/// AppKit input surface: pinch-to-zoom, ⌘+scroll zoom, Space+drag pan,
/// background double-click reset, and tap/swipe touch in source pixels.
private struct StageInputView: NSViewRepresentable {
    var imageRect: CGRect
    var source: CGSize
    var frameID: String
    var enabled: Bool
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
        var frameID = ""
        var enabled = false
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
        nonisolated(unsafe) private var monitor: Any?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                    guard let self, event.window === self.window, event.keyCode == 49 else { return event }
                    if event.window?.firstResponder is NSTextView || event.window?.firstResponder is NSTextField { return event }
                    self.spaceDown = event.type == .keyDown
                    return nil
                }
            } else if window == nil, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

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
            panMode = spaceDown || !enabled || (event.modifierFlags.contains(.command) && zoom > 1)
        }

        override func mouseDragged(with event: NSEvent) {
            guard dragging else { return }
            let p = local(event)
            if panMode {
                onPan?(p.x - last.x, p.y - last.y)
            }
            last = p
        }

        override func mouseUp(with event: NSEvent) {
            defer { dragging = false }
            guard dragging, !panMode, enabled else { return }
            let end = local(event)
            let rect = imageRect
            let px = source.width > 0 ? source.width : CGFloat(1)
            let ph = source.height > 0 ? source.height : CGFloat(1)
            guard rect.width > 0, rect.height > 0, rect.contains(start) else { return }
            func fx(_ x: CGFloat) -> CGFloat { max(0, min(px - 1, floor((x - rect.minX) / rect.width * px))) }
            func fy(_ y: CGFloat) -> CGFloat { max(0, min(ph - 1, floor((y - rect.minY) / rect.height * ph))) }
            let x1 = fx(start.x), y1 = fy(start.y), x2 = fx(end.x), y2 = fy(end.y)
            let ms = UInt32(max(50, min(3000, (event.timestamp - beganAt) * 1000)))
            let tap = hypot(x2 - x1, y2 - y1) < 4 * (px / max(1, rect.width)) && ms < 450
            let x = UInt32(x1), y = UInt32(y1), ex = UInt32(x2), ey = UInt32(y2)
            let action = VPMobileAction.with {
                $0.frameID = frameID
                $0.operation = tap ? .tap : .swipe
                $0.x = x; $0.y = y
                $0.endX = tap ? x : ex; $0.endY = tap ? y : ey
                $0.durationMs = tap ? max(50, ms) : ms
            }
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
