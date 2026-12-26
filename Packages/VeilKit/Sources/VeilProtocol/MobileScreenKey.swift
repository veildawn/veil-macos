import CryptoKit
import Foundation

/// Never send a stable device identifier to a viewer. Some macOS releases
/// replace the capture ID with a random UUID, even for a paired iPhone.
public enum MobileScreenKey {
    public static func identifier(_ id: String, viewer: String) -> Data {
        let normalized = id.lowercased().replacingOccurrences(of: "-", with: "")
        return Data(SHA256.hash(data: Data("\(viewer)/id/\(normalized)".utf8)))
    }

    public static func name(_ name: String, viewer: String) -> Data {
        Data(SHA256.hash(data: Data("\(viewer)/name/\(name)".utf8)))
    }
}
