import Foundation
import VeilProtocol

public enum MobileWorkspace {
    public static func initial(_ devices: [VPMobileDevice], thread: String, last: String) -> String? {
        let ready = devices.filter { $0.state == "ready" && [.simulator, .emulator].contains($0.kind) }
        return ready.first { !thread.isEmpty && $0.agentThreadID == thread }?.id
            ?? ready.first { $0.id == last }?.id
            ?? (ready.count == 1 ? ready[0].id : nil)
    }

    public static func successor(_ id: String, in devices: [VPMobileDevice]) -> String? {
        guard !id.isEmpty else { return nil }
        return devices.first { $0.kind == .emulator && $0.bootDeviceID == id }?.id
            ?? devices.first { $0.id == id }?.id
    }

    /// Maps a point in view space inside the fitted image rect to clamped
    /// device pixel coordinates. Works identically for portrait and landscape.
    public static func touch(_ point: CGPoint, in rect: CGRect, pixels: CGSize) -> CGPoint? {
        guard rect.width > 0, rect.height > 0, pixels.width >= 1, pixels.height >= 1,
              rect.contains(point) else { return nil }
        let x = ((point.x - rect.minX) / rect.width) * pixels.width
        let y = ((point.y - rect.minY) / rect.height) * pixels.height
        return CGPoint(x: max(0, min(pixels.width - 1, floor(x))),
                       y: max(0, min(pixels.height - 1, floor(y))))
    }

    public static func fit(_ source: CGSize, in area: CGSize, zoom: CGFloat, pan: CGSize) -> CGRect {
        guard source.width > 0, source.height > 0, area.width > 0, area.height > 0 else { return .zero }
        let scale = min(area.width / source.width, area.height / source.height) * min(max(1, zoom), 5)
        let width = source.width * scale, height = source.height * scale
        func origin(_ space: CGFloat, _ shift: CGFloat) -> CGFloat {
            space >= 0 ? space / 2 : min(0, max(space, space / 2 + shift))
        }
        return CGRect(x: origin(area.width - width, pan.width), y: origin(area.height - height, pan.height),
                      width: width, height: height)
    }
}
