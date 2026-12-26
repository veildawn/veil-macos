import os
import AppKit
import AVFoundation
import CoreMediaIO
import SwiftUI
import VeilProtocol

/// Match only iOS screen sources. A muxed camera, the default camera and a
/// same-name second phone must never become substitutes for the chosen device.
struct MobileScreenSource {
    let id: String
    let name: String

    static func index(in sources: [Self], keys: [Data], viewer: String) -> Int? {
        let matches = sources.indices.filter { keys.contains(MobileScreenKey.identifier(sources[$0].id, viewer: viewer)) }
        if !matches.isEmpty { return matches.count == 1 ? matches.first : nil }
        let named = sources.indices.filter { keys.contains(MobileScreenKey.name(sources[$0].name, viewer: viewer)) }
        return named.count == 1 ? named.first : nil
    }
}

@Observable @MainActor
public final class MobileUSBPreview: Identifiable {
    public let id = UUID()
    public private(set) var pixels = CGSize.zero
    public private(set) var fps = 0
    fileprivate let layer: AVCaptureVideoPreviewLayer
    private let capture: ScreenCapture
    private let keys: [Data]
    private let viewer: String

    public init(keys: [Data], viewer: String) {
        self.keys = keys
        self.viewer = viewer
        let capture = ScreenCapture()
        self.capture = capture
        layer = AVCaptureVideoPreviewLayer(session: capture.session)
        layer.videoGravity = .resizeAspect
    }

    /// Owned by the visible viewer's task. Failure or disconnect lets the
    /// viewer resubscribe without a native display.
    public func run() async {
        var address = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
                                                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: 0)
        var on: UInt32 = 1
        guard CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                                        UInt32(MemoryLayout.size(ofValue: on)), &on) == noErr else { return }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified)
        let deadline = ContinuousClock.now + .seconds(4)
        while !Task.isCancelled {
            // 'isr ' is the iOS screen recording format exposed by CoreMediaIO.
            let devices = discovery.devices.filter { $0.activeFormat.formatDescription.mediaSubType.rawValue == 0x69737220 }
            let sources = devices.map { MobileScreenSource(id: $0.uniqueID, name: $0.localizedName) }
            if let i = MobileScreenSource.index(in: sources, keys: keys, viewer: viewer) {
                guard await AVCaptureDevice.requestAccess(for: .video), !Task.isCancelled,
                      devices[i].isConnected else { return }
                let device = devices[i]
                capture.start(device.uniqueID)
                defer { capture.stop() }
                let startup = ContinuousClock.now + .seconds(6)
                while !Task.isCancelled, device.isConnected {
                    let stats = capture.snapshot
                    guard !stats.failed else { return }
                    if stats.pixels != .zero, layer.connection?.isActive == true {
                        if pixels != stats.pixels { pixels = stats.pixels }
                        if fps != stats.fps { fps = stats.fps }
                    } else if ContinuousClock.now > startup { return }
                    do { try await Task.sleep(for: .milliseconds(pixels == .zero ? 50 : 250)) } catch { return }
                }
                return
            }
            guard ContinuousClock.now < deadline else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        }
    }
}

/// The preview layer consumes the session directly. The delegate only reads
/// dimensions and timestamps, never pixels. All session changes run in order.
private final class ScreenCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    struct Stats {
        var failed = false
        var pixels = CGSize.zero
        var fps = 0
    }

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "veil.usb.video", qos: .userInteractive)
    private let stats = OSAllocatedUnfairLock(initialState: Stats())
    var snapshot: Stats { stats.withLock { $0 } }
    private var startTime: Double?
    private var count = 0

    func start(_ id: String) {
        queue.async { [self] in
            guard let device = AVCaptureDevice(uniqueID: id), device.hasMediaType(.muxed),
                  device.activeFormat.formatDescription.mediaSubType.rawValue == 0x69737220,
                  let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                stats.withLock { $0.failed = true }
                return
            }
            session.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else {
                stats.withLock { $0.failed = true }
                return
            }
            session.addOutput(output)
            session.startRunning()
            if !session.isRunning { stats.withLock { $0.failed = true } }
        }
    }

    func stop() {
        queue.async { [self] in
            session.stopRunning()
            for output in session.outputs { session.removeOutput(output) }
            for input in session.inputs { session.removeInput(input) }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let image = sampleBuffer.imageBuffer else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        let time = sampleBuffer.presentationTimeStamp.seconds
        if let startTime, time > startTime {
            count += 1
            if time - startTime >= 1 {
                let fps = Int((Double(count) / (time - startTime)).rounded())
                stats.withLock { $0.fps = fps }
                self.startTime = time
                count = 0
            }
        } else {
            startTime = time
            count = 0
        }
        stats.withLock { $0.pixels = size }
    }
}

public struct MobileUSBLayer: NSViewRepresentable {
    let preview: MobileUSBPreview
    let radius: CGFloat

    public init(preview: MobileUSBPreview, radius: CGFloat) {
        self.preview = preview
        self.radius = radius
    }

    public func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = preview.layer
        view.wantsLayer = true
        return view
    }

    public func updateNSView(_ view: NSView, context: Context) {
        view.layer?.masksToBounds = true
        view.layer?.cornerCurve = .continuous
        view.layer?.cornerRadius = radius
    }
}
