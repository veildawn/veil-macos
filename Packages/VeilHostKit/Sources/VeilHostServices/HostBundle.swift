import Foundation

enum HostBundle {
    static func resource(_ name: String, extension ext: String) -> URL? {
        // Xcode embeds the command-line host inside Veil.app without its SwiftPM resource bundle.
        if let bin = Bundle.main.executableURL?.deletingLastPathComponent(), bin.lastPathComponent == "MacOS",
           bin.deletingLastPathComponent().lastPathComponent == "Contents" {
            return bin.deletingLastPathComponent().appendingPathComponent("Resources")
                .appendingPathComponent(name).appendingPathExtension(ext)
        }
        return Bundle.module.url(forResource: name, withExtension: ext)
    }
}
