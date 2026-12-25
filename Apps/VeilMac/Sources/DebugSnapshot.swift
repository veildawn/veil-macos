#if DEBUG
import AppKit
import Darwin

/// Development only: `-VeilSnapshot /path/prefix` makes the app write a PNG of
/// its main window every two seconds (`prefix-latest.png`), so layouts can be
/// checked without screen-recording access; `-VeilAppearance dark|light`
/// forces an appearance for them, and `-VeilSnapshotSize WxH` resizes restored
/// main windows once before the first snapshot. Release builds do not contain it.
@MainActor
enum DebugSnapshot {
    private static var started = false

    static func startIfRequested() {
        switch UserDefaults.standard.string(forKey: "VeilAppearance") {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
        guard !started, let prefix = UserDefaults.standard.string(forKey: "VeilSnapshot") else { return }
        started = true
        let initialSize = UserDefaults.standard.string(forKey: "VeilSnapshotSize").flatMap { parseSize($0) }
        Task { @MainActor in
            var pendingSize = initialSize
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                // The largest window is `prefix-latest.png`; sheets and others follow as `-2`, `-3`…
                var windows = visibleWindows()
                if let size = pendingSize {
                    let mainWindows = windows.filter { isMainWindow($0) }
                    if !mainWindows.isEmpty {
                        for window in mainWindows {
                            applySize(size, to: window)
                        }
                        pendingSize = nil
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { break }
                        windows = visibleWindows()
                    }
                }
                for (index, window) in windows.enumerated() {
                    guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    let name = index == 0 ? "\(prefix)-latest.png" : "\(prefix)-latest-\(index + 1).png"
                    // A preview script may read the file as soon as it appears.
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: name), options: .atomic)
                    // As the window server shows it: materials, glass and the window's shadow.
                    if let image = composited(window) {
                        let shown = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                        try? shown?.write(to: URL(fileURLWithPath: "\(prefix)-window-\(index + 1).png"))
                    }
                }
            }
        }
    }

    private static func visibleWindows() -> [NSWindow] {
        NSApp.windows
            .filter { $0.isVisible && $0.contentView != nil }
            .sorted { $0.frame.width > $1.frame.width }
    }

    static func parseSize(_ value: String) -> NSSize? {
        let parts = value.lowercased().split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let width = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let height = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              width.isFinite, height.isFinite, width > 0, height > 0 else {
            return nil
        }
        return NSSize(width: width, height: height)
    }

    private static func isMainWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel)
            && window.level == .normal
            && window.sheetParent == nil
            && window.parent == nil
            && window.canBecomeMain
    }

    static func applySize(_ size: NSSize, to window: NSWindow) {
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        var targetSize = size
        if let visible = screen?.visibleFrame {
            targetSize.width = min(targetSize.width, visible.width)
            targetSize.height = min(targetSize.height, visible.height)
        }
        var origin = NSPoint(
            x: window.frame.minX,
            y: window.frame.maxY - targetSize.height
        )
        if let visible = screen?.visibleFrame {
            origin.x = max(visible.minX, min(origin.x, visible.maxX - targetSize.width))
            origin.y = min(visible.maxY - targetSize.height, max(origin.y, visible.minY))
        }
        window.setFrame(NSRect(origin: origin, size: targetSize), display: true)
        window.layoutIfNeeded()
        window.displayIfNeeded()
    }

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// `CGWindowListCreateImage` is gone from the SDK but not from the system;
    /// an app may capture its own windows with it.
    private static let createImage: CreateImage? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CreateImage.self)
    }()

    static func composited(_ window: NSWindow) -> CGImage? {
        // Only this window (kCGWindowListOptionIncludingWindow), framing and shadow included.
        guard window.windowNumber > 0, let number = UInt32(exactly: window.windowNumber) else { return nil }
        return createImage?(.null, 1 << 3, number, 0)?.takeRetainedValue()
    }
}

/// Development only: `-VeilSidebarProbe /path/dir` collapses and expands the
/// thread list through the ⌃⌘S notification. It prints the gaps between
/// main-thread timer ticks across `-VeilSidebarToggles N` toggles (10 by
/// default), then writes the main window on every tick of one collapse and one
/// expand as `dir/collapse-<ms>.png` and `dir/expand-<ms>.png`. With
/// `-VeilSidebarRoutes YES` it also records leaving to the home page and
/// coming back, which show or hide the list with the route.
/// `-VeilSidebarWidth pts` sets the list width first; `-VeilSidebarQuit YES` quits.
@MainActor
enum DebugSidebarProbe {
    private static var started = false

    static func startIfRequested() {
        guard !started, let dir = UserDefaults.standard.string(forKey: "VeilSidebarProbe") else { return }
        started = true
        let defaults = UserDefaults.standard
        let requested = defaults.integer(forKey: "VeilSidebarToggles")
        let toggles = requested > 0 ? requested : 10
        let width = defaults.double(forKey: "VeilSidebarWidth")
        let size = defaults.string(forKey: "VeilSnapshotSize").flatMap(DebugSnapshot.parseSize)
        let routes = defaults.bool(forKey: "VeilSidebarRoutes")
        let quits = defaults.bool(forKey: "VeilSidebarQuit")
        Task { @MainActor in
            // Let the window open and the host deliver the thread.
            try? await Task.sleep(for: .seconds(3))
            NSApp.activate(ignoringOtherApps: true)
            guard let model = WindowRegistry.preferredOwner, let window = model.nsWindow, window.isVisible else {
                return abort(dir, "no_window", quits)
            }
            window.makeKeyAndOrderFront(nil)
            if let size { DebugSnapshot.applySize(size, to: window) }
            if width > 0 { model.sidebarWidth = width }
            try? await Task.sleep(for: .milliseconds(600))

            var gaps: [Double] = []
            var first: [Double] = []
            for _ in 0..<toggles {
                let visible = model.sidebarVisible
                toggle(model)
                let sampled = await sampleTicks(for: .milliseconds(400))
                guard model.sidebarVisible != visible else { return abort(dir, "no_toggle", quits) }
                if first.isEmpty { first = sampled }
                gaps += sampled
                try? await Task.sleep(for: .milliseconds(200))
            }
            record(dir, report(gaps, first: first, window: window))

            if !model.sidebarVisible {
                toggle(model)
                try? await Task.sleep(for: .milliseconds(600))
            }
            for name in ["collapse", "expand"] {
                toggle(model)
                await frames(window, dir, name)
            }
            if routes {
                model.go(.home)
                await frames(window, dir, "toPage")
                model.openLaunchDraft(.thread)
                await frames(window, dir, "toList")
            }
            // Let the last frames encode.
            try? await Task.sleep(for: .milliseconds(800))
            if quits { exit(0) }
        }
    }

    /// The menu command's path when the window is key.
    private static func toggle(_ model: WindowModel) {
        if WindowRegistry.key === model {
            NotificationCenter.default.post(name: .veilToggleSidebar, object: nil)
        } else {
            model.sidebarVisible.toggle()
        }
    }

    private static func frames(_ window: NSWindow, _ dir: String, _ name: String) async {
        _ = await sampleTicks(for: .milliseconds(450)) { elapsed in
            capture(window, to: URL(fileURLWithPath: "\(dir)/\(name)-\(Int(elapsed)).png"))
        }
        try? await Task.sleep(for: .milliseconds(500))
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    /// The window comes first: a smaller screen clamps the requested size.
    private static func report(_ gaps: [Double], first: [Double], window: NSWindow) -> String {
        let sorted = gaps.sorted()
        func percentile(_ p: Double) -> Double {
            sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
        }
        return String(
            format: "sidebar-probe window=%.0fx%.0f@%.0fx ticks=%d p50=%.1fms p95=%.1fms p99=%.1fms max=%.1fms over17=%d over33=%d firstMax=%.1fms\n",
            window.frame.width, window.frame.height, window.backingScaleFactor,
            sorted.count, percentile(0.50), percentile(0.95), percentile(0.99), sorted.last ?? 0,
            gaps.filter { $0 > 17 }.count, gaps.filter { $0 > 33 }.count, first.max() ?? 0
        )
    }

    private static func record(_ dir: String, _ text: String) {
        fputs(text, stdout)
        fflush(stdout)
        try? text.write(toFile: "\(dir)/probe.txt", atomically: true, encoding: .utf8)
    }

    private static func abort(_ dir: String, _ reason: String, _ quits: Bool) {
        record(dir, "sidebar-probe error=\(reason)\n")
        if quits { exit(0) }
    }

    private final class Samples: @unchecked Sendable {
        var gaps: [Double] = []
        let start = ContinuousClock.now
        var last = ContinuousClock.now
    }

    /// Gaps between 8 ms timer ticks. A frame's layout and draw hold the main thread.
    private static func sampleTicks(for duration: Duration, tick: (@MainActor (Double) -> Void)? = nil) async -> [Double] {
        let samples = Samples()
        return await withCheckedContinuation { continuation in
            let timer = Timer(timeInterval: 0.008, repeats: true) { timer in
                let finished = MainActor.assumeIsolated { () -> Bool in
                    let now = ContinuousClock.now
                    samples.gaps.append(milliseconds(now - samples.last))
                    samples.last = now
                    let elapsed = now - samples.start
                    tick?(milliseconds(elapsed))
                    guard elapsed >= duration else { return false }
                    continuation.resume(returning: samples.gaps)
                    return true
                }
                if finished { timer.invalidate() }
            }
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    /// Encodes off the main thread. The image is not touched again after capture.
    private struct Frame: @unchecked Sendable {
        let image: CGImage
        let url: URL
    }

    /// The frame the window server already shows. Redrawing the hierarchy into
    /// a bitmap instead takes hundreds of milliseconds and starves the animation.
    private static func capture(_ window: NSWindow, to url: URL) {
        guard let image = DebugSnapshot.composited(window) else { return }
        let frame = Frame(image: image, url: url)
        DispatchQueue.global(qos: .userInitiated).async {
            let rep = NSBitmapImageRep(cgImage: frame.image)
            try? rep.representation(using: .png, properties: [:])?.write(to: frame.url, options: .atomic)
        }
    }
}
#endif
