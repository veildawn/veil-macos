import AppKit
import ImageIO
import SwiftUI

/// The worker owns the pixel-sized root layer. Only the transform changes
/// during a window resize, zoom or pan. No per-frame SwiftUI updates.
public struct MobilePreviewLayer: NSViewRepresentable {
    public static var available: Bool { RemoteLayer.isAvailable && !DebugFrameMirror.enabled }

    let contextID: UInt32
    let pixels: CGSize
    let radius: CGFloat

    public init(contextID: UInt32, pixels: CGSize, radius: CGFloat) {
        self.contextID = contextID
        self.pixels = pixels
        self.radius = radius
    }

    public func makeNSView(context: Context) -> NSView {
        let view = DisplayView()
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        view.layer?.cornerCurve = .continuous
        return view
    }

    public func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? DisplayView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if view.contextID != contextID {
            view.host?.removeFromSuperlayer()
            view.host = RemoteLayer.host(contextID)
            if let host = view.host { view.layer?.addSublayer(host) }
            view.contextID = contextID
        }
        view.layer?.cornerRadius = radius
        view.pixels = pixels
        view.fit()
        CATransaction.commit()
    }

    private final class DisplayView: NSView {
        var host: CALayer?
        var contextID: UInt32 = 0
        var pixels = CGSize.zero
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            fit()
        }

        func fit() {
            guard pixels.width > 0, pixels.height > 0, !bounds.isEmpty else { return }
            host?.setAffineTransform(CGAffineTransform(scaleX: bounds.width / pixels.width,
                                                       y: bounds.height / pixels.height))
        }
    }
}

/// Devices without a native context deliver standalone PNGs. Decode eagerly
/// on a separate executor while the subscription keeps only the latest frame.
public actor MobilePreviewDecoder {
    public init() {}

    public func decode(_ data: Data) -> CGImage? {
        guard !Task.isCancelled, !data.isEmpty else { return nil }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
    }
}
