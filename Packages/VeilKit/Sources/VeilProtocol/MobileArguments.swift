import Foundation

/// Wire limits shared by the device inspector and the host. The host checks
/// them independently, including commands from clients without a form.
public enum VPMobileArguments {
    public static func validBundleID(_ value: String) -> Bool {
        value.utf8.count <= 180 && value.first != "-" && value.first != "." && value.last != "."
            && value.contains(".") && !value.contains("..")
            && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    public static func validURL(_ value: String) -> Bool {
        guard value.utf8.count <= 2048, let url = URLComponents(string: value),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return false }
        return value.utf8.allSatisfy { $0 > 32 && $0 < 127 && $0 != 39 && $0 != 92 }
    }

    public static func validText(_ value: String, android: Bool) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 512 else { return false }
        if !android { return value.utf8.allSatisfy { (32...126).contains($0) } }
        // adb shell receives unquoted text, with spaces encoded as %s.
        return value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || [32, 43, 44, 45, 46, 47, 58, 64, 95].contains($0)
        }
    }

    public static func validPaste(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 && !value.contains("\0")
    }

    public static func location(_ value: String) -> (latitude: Double, longitude: Double)? {
        guard value.utf8.count <= 64 else { return nil }
        let parts = value.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2, let lat = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let lon = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return (lat, lon)
    }

    public static func validPush(_ value: String) -> Bool {
        guard value.utf8.count <= 4096,
              let root = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any] else { return false }
        return root["aps"] is [String: Any] && root["Simulator Target Bundle"] == nil
    }

    public static func fileOperation(for kind: VPMobileKind, extension ext: String) -> VPMobileOperation? {
        let ext = ext.lowercased()
        switch kind {
        case .simulator, .ios:
            if ext == "app" || (kind == .ios && ext == "ipa") { return .install }
        case .android, .emulator:
            if ext == "apk" { return .install }
        default: return nil
        }
        return kind != .ios && ["jpg", "jpeg", "png", "heic", "mp4", "mov"].contains(ext) ? .media : nil
    }
}
