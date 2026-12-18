import AppKit
import CoreImage.CIFilterBuiltins

/// Render the exact, single-use wire payload locally. Never send invite text
/// to a QR service or to the accessibility tree.
enum PhoneInviteQR {
    static func render(_ invite: String) -> NSImage? {
        guard invite.hasPrefix("veilpair1:"), invite.utf8.count <= 2331 else { return nil }
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(invite.utf8)
        generator.correctionLevel = "M"
        guard let matrix = generator.outputImage else { return nil }
        // Preserve a four-module white quiet zone even when the UI is in dark mode.
        let bounds = matrix.extent.insetBy(dx: -4, dy: -4)
        let backdrop = CIImage(color: .white).cropped(to: bounds)
        let scaled = matrix.composited(over: backdrop).transformed(by: .init(scaleX: 8, y: 8))
        guard let pixels = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
    }
}
