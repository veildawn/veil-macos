#if os(macOS)
import AppKit
import Testing

/// The published component is optional for regular unit tests. An explicit
/// integration run must never pass by returning early with a missing kernel.
public enum BrowserTestEnvironment {
    public static var appPath: String? {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let path = env["VEIL_BROWSER_APP"] ?? root.appendingPathComponent(".build/browser/veil-browser.app").path
        guard FileManager.default.isExecutableFile(atPath: path + "/Contents/MacOS/veil-browser") else {
            if env["VEIL_BROWSER_APP"] != nil || env["VEIL_REQUIRE_RETINA"] == "1" {
                Issue.record("Missing executable in browser test bundle: \(path)")
            }
            return nil
        }
        return path
    }

    /// The windowed kernel prefers a screen matching the request, otherwise
    /// uses the available backing scale. Measure it independently of the
    /// frames under test: a 1× frame on a Retina machine must still fail.
    @MainActor public static func backingScale(requested: Int) throws -> Int {
        let scales = Set(NSScreen.screens.map(\.backingScaleFactor))
        try #require(!scales.isEmpty && scales.isSubset(of: [1, 2]), "Unexpected screen scales: \(scales)")
        let scale = scales.contains(CGFloat(requested)) ? requested : Int(try #require(scales.first))
        print("Browser display: screens \(scales.sorted()), requested \(requested)×, expected \(scale)×")
        if ProcessInfo.processInfo.environment["VEIL_REQUIRE_RETINA"] == "1" {
            try #require(scales.contains(2), "Retina integration requires a real 2× display")
        }
        return scale
    }
}
#endif
