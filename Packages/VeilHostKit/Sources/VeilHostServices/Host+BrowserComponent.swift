import Darwin
import Foundation
import VeilProtocol
import VeilSurfaces

extension VeilHost {
    /// Only an explicit development override may bypass the release lock.
    static func browserConfiguration(_ configuration: Configuration, component: BrowserComponent? = nil) -> BrowserKernelConfiguration? {
        let data = configuration.dataDirectory as NSString
        let app = configuration.browserApp
        let release = component?.initial ?? BrowserRelease.current
        guard let target = app ?? release?.location(in: configuration.dataDirectory).path else { return nil }
        var result = BrowserKernelConfiguration(appPath: URL(fileURLWithPath: target).standardizedFileURL.path, rootDirectory: data.appendingPathComponent(DataDirectory.browserProfiles),
                                          downloadsDirectory: data.appendingPathComponent(DataDirectory.downloads),
                                          logPath: data.appendingPathComponent(DataDirectory.browserLog))
        if app == nil, let release {
            let location = URL(fileURLWithPath: target)
            let managed = ManagedBrowser(version: release.version, bytes: release.size, installation: { browser, start in
                guard let component else { return "unsupported" }
                let request = VPSurfaceComponentRequest.with { $0.action = start ? .install : .status }
                return (try? await component.handle(request, browser: browser).state) ?? "failed"
            }, launchResult: { target, success in
                await component?.didLaunch(target, success: success) ?? false
            }, verify: { try release.verify(location) })
            if FileManager.default.fileExists(atPath: target), (try? managed.validate()) != nil { managed.setReady(true) }
            result.managed = managed
        }
        return result
    }
}

enum HostExecutable {
    static func currentExecutablePath() -> String? {
        var length = UInt32(PATH_MAX)
        var buffer = [CChar](repeating: 0, count: Int(length))
        if _NSGetExecutablePath(&buffer, &length) != 0 {
            buffer = [CChar](repeating: 0, count: Int(length))
            guard _NSGetExecutablePath(&buffer, &length) == 0 else { return nil }
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
