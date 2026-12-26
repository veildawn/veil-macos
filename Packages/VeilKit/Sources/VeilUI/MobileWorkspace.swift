import Foundation
import VeilProtocol

extension VPMobileDevice {
    public var physical: Bool { kind == .android || kind == .ios }
    public var android: Bool { [.android, .avd, .emulator].contains(kind) }
    public var tablet: Bool { name.localizedCaseInsensitiveContains("ipad") || name.localizedCaseInsensitiveContains("tablet") }
    public var systemVersion: String { [android ? "Android" : (tablet ? "iPadOS" : "iOS"), version].filter { !$0.isEmpty }.joined(separator: " ") }
    public var displayName: String { HiddenControlVisuals.visualize(name) }
}

public enum MobileWorkspace {
    public enum Filter: Int, Sendable { case all, running, ios, android }

    public static func groups(in devices: [VPMobileDevice], query: String, filter: Filter,
                              favorites: String) -> [(String, [VPMobileDevice])] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let starred = Set(favorites.split(separator: ",").map(String.init))
        var rows: [(String, [VPMobileDevice])] = [
            ("mobile.running", []), ("mobile.physicalGroup", []), ("mobile.simulator", []), ("mobile.emulator", [])
        ]
        for device in devices.sorted(by: { starred.contains($0.id) && !starred.contains($1.id) }) {
            let running = !device.physical && (device.state == "starting" || device.state == "ready")
            guard filter == .all || (filter == .running && running) || filter == (device.android ? .android : .ios),
                  term.isEmpty || (device.displayName + " " + device.systemVersion).localizedCaseInsensitiveContains(term)
            else { continue }
            let section = running ? 0 : device.physical ? 1 : device.android ? 3 : 2
            rows[section].1.append(device)
        }
        return rows
    }

    public enum Controls: Sendable {
        case drawer, sidebar, popover

        public init(size: CGSize) {
            if size.width >= 718 { self = .sidebar }
            else if size.height < 510 { self = .popover }
            else { self = .drawer }
        }

        /// Keep the device visible above the drawer, including both toolbars.
        public static func height(_ proposed: CGFloat, available: CGFloat) -> CGFloat {
            min(max(0, min(available * 0.54, available - 274)), max(150, proposed))
        }
    }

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
        return pixel(point, in: rect, pixels: pixels)
    }

    private static func pixel(_ point: CGPoint, in rect: CGRect, pixels: CGSize) -> CGPoint {
        let x = ((point.x - rect.minX) / rect.width) * pixels.width
        let y = ((point.y - rect.minY) / rect.height) * pixels.height
        return CGPoint(x: max(0, min(pixels.width - 1, floor(x))),
                       y: max(0, min(pixels.height - 1, floor(y))))
    }

    /// Start inside the display. The finger may finish outside it during an
    /// edge swipe. Judge click jitter in Mac points, independent of zoom.
    public static func gesture(from start: CGPoint, to end: CGPoint, seconds: TimeInterval,
                               in rect: CGRect, pixels: CGSize, frameID: String) -> VPMobileAction? {
        guard !frameID.isEmpty, seconds.isFinite, seconds >= 0, end.x.isFinite, end.y.isFinite,
              pixels.width <= 8192, pixels.height <= 8192,
              let from = touch(start, in: rect, pixels: pixels) else { return nil }
        let stationary = hypot(end.x - start.x, end.y - start.y) < 4
        let to = stationary ? from : pixel(end, in: rect, pixels: pixels)
        let duration = UInt32(max(50, min(3000, seconds * 1000)))
        return .with {
            $0.frameID = frameID
            $0.operation = stationary && duration < 450 ? .tap : .swipe
            $0.x = UInt32(from.x); $0.y = UInt32(from.y)
            $0.endX = UInt32(to.x); $0.endY = UInt32(to.y)
            $0.durationMs = duration
        }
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
