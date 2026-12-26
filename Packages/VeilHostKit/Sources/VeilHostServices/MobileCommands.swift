import Foundation
import VeilEngine
import VeilProtocol

/// ADB's shell forwards a command string to the device. Keep every remote
/// argument in a closed alphabet, even when the local invocation uses argv.
enum MobileCommands {
    static func arguments(_ action: VPMobileAction, target: MobileTarget, width: UInt32, height: UInt32) throws -> [String] {
        let invalid = DomainError(VPErrorCode.invalidArgument)
        let android = [.android, .emulator].contains(target.info.kind)
        let sim = target.info.kind == .simulator
        let avd = target.info.kind == .emulator
        let ios = target.info.kind == .ios
        guard android || sim || ios else { throw DomainError(VPErrorCode.notAuthorized) }
        let prefix = android ? target.adbSelector : (sim ? ["simctl"] : ["devicectl"])
        let raw = action.argument
        switch action.operation {
        case .tap, .swipe:
            guard android, action.x < width, action.y < height else { throw invalid }
            let xy = [String(action.x), String(action.y)]
            if action.operation == .tap { return prefix + ["shell", "input", "tap"] + xy }
            guard action.endX < width, action.endY < height, (50...3000).contains(action.durationMs) else { throw invalid }
            return prefix + ["shell", "input", "swipe"] + xy + [String(action.endX), String(action.endY), String(action.durationMs)]
        case .back, .home, .recents:
            guard android else { throw invalid }
            let key = action.operation == .back ? "4" : (action.operation == .home ? "3" : "187")
            return prefix + ["shell", "input", "keyevent", key]
        case .text:
            guard android, VPMobileArguments.validText(raw, android: true) else { throw invalid }
            return prefix + ["shell", "input", "text", raw.replacingOccurrences(of: " ", with: "%s")]
        case .pasteText:
            guard sim, VPMobileArguments.validPaste(raw) else { throw invalid }
            return prefix + ["pbcopy", target.address]
        case .hardwareKey:
            guard android else { throw invalid }
            let keyMap = ["power": "26", "volumeUp": "24", "volumeDown": "25", "enter": "66", "delete": "67", "escape": "111"]
            guard let keyCode = keyMap[raw] else { throw invalid }
            return prefix + ["shell", "input", "keyevent", keyCode]
        case .appearanceLight, .appearanceDark:
            guard sim || avd else { throw invalid }
            let dark = action.operation == .appearanceDark
            if sim { return prefix + ["ui", target.address, "appearance", dark ? "dark" : "light"] }
            return prefix + ["shell", "cmd", "uimode", "night", dark ? "yes" : "no"]
        case .fontSize:
            guard sim || avd else { throw invalid }
            let sizes = ["small": ("small", "0.85"), "normal": ("large", "1.0"),
                         "large": ("extra-extra-large", "1.3"), "accessibility": ("accessibility-large", "2.0")]
            guard let size = sizes[raw] else { throw invalid }
            if sim { return prefix + ["ui", target.address, "content_size", size.0] }
            return prefix + ["shell", "settings", "put", "system", "font_scale", size.1]
        case .rotation:
            guard avd else { throw invalid }
            if raw == "free" { return prefix + ["shell", "wm", "user-rotation", "free"] }
            guard ["0", "1", "2", "3"].contains(raw) else { throw invalid }
            return prefix + ["shell", "wm", "user-rotation", "lock", raw]
        case .network:
            guard avd else { throw invalid }
            let choices = ["wifiOn": ["wifi", "enable"], "wifiOff": ["wifi", "disable"],
                           "dataOn": ["data", "enable"], "dataOff": ["data", "disable"]]
            guard let command = choices[raw] else { throw invalid }
            return prefix + ["shell", "svc"] + command
        case .setLocation:
            guard sim, let (lat, lon) = VPMobileArguments.location(raw) else { throw invalid }
            return prefix + ["location", target.address, "set", "\(lat),\(lon)"]
        case .clearLocation:
            guard sim else { throw invalid }
            return prefix + ["location", target.address, "clear"]
        case .appPermission, .testPush:
            guard sim, target.info.owned, VPMobileArguments.validBundleID(action.bundleID) else { throw invalid }
            if action.operation == .appPermission {
                guard ["grant", "revoke", "reset"].contains(raw),
                      ["photos", "photos-add", "location", "calendar", "contacts", "reminders"].contains(action.permissionService)
                else { throw invalid }
                return prefix + ["privacy", target.address, raw, action.permissionService, action.bundleID]
            }
            guard VPMobileArguments.validPush(raw) else { throw invalid }
            return prefix + ["push", target.address, action.bundleID, "-"]
        case .openURL:
            guard sim || android, VPMobileArguments.validURL(raw) else { throw invalid }
            if sim { return prefix + ["openurl", target.address, raw] }
            return prefix + ["shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", "'\(raw)'"]
        case .install, .media:
            guard raw.hasPrefix("/"), !raw.contains("\0"), raw.utf8.count <= 4096 else { throw invalid }
            let url = URL(fileURLWithPath: raw).resolvingSymlinksInPath()
            let ext = url.pathExtension.lowercased()
            guard VPMobileArguments.fileOperation(for: target.info.kind, extension: ext) == action.operation,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]) else { throw invalid }
            if action.operation == .media {
                guard values.isRegularFile == true else { throw invalid }
                if sim { return prefix + ["addmedia", target.address, url.path] }
                if android { return prefix + ["push", url.path, "/sdcard/Download/"] }
                throw invalid
            }
            if sim {
                guard values.isDirectory == true else { throw invalid }
                return prefix + ["install", target.address, url.path]
            }
            if ios {
                guard (ext == "app" && values.isDirectory == true) || (ext == "ipa" && values.isRegularFile == true) else { throw invalid }
                return prefix + ["device", "install", "app", "--device", target.address, url.path]
            }
            guard android, values.isRegularFile == true else { throw invalid }
            return prefix + ["install", url.path]
        case .launch:
            guard VPMobileArguments.validBundleID(raw) else { throw invalid }
            if sim { return prefix + ["launch", target.address, raw] }
            if ios { return prefix + ["device", "process", "launch", "--device", target.address, raw] }
            return prefix + ["shell", "am", "start", "-a", "android.intent.action.MAIN",
                             "-c", "android.intent.category.LAUNCHER", "-p", raw]
        case .terminate:
            guard sim || android, VPMobileArguments.validBundleID(raw) else { throw invalid }
            if sim { return prefix + ["terminate", target.address, raw] }
            return prefix + ["shell", "am", "force-stop", raw]
        case .reverse, .reverseRemove:
            guard avd, (1...65535).contains(action.port) else { throw invalid }
            let port = "tcp:\(action.port)"
            return prefix + (action.operation == .reverse ? ["reverse", "--no-rebind", port, port] : ["reverse", "--remove", port])
        default:
            throw invalid
        }
    }
}
