import Foundation
import VeilProtocol
import VeilSurfaces
import VeilSystem
import os

extension BrowserRelease {
    func select(_ location: URL, _ managed: ManagedBrowser?) {
        managed?.activate(path: location.path, version: version, bytes: size) { try verify(location) }
    }
}

extension BrowserComponent {
    func patch(for target: BrowserRelease) -> BrowserPatch? {
        guard patchTool != nil else { return nil }
        return target.patches.first { $0.source == release.version }
    }

    func discover() async throws {
        let metadata = BrowserDownload(total: 65536)
        let file = try await retrieve(BrowserFeed.url, metadata, timeout: 30)
        defer { try? FileManager.default.removeItem(at: file) }
        let fresh = try BrowserFeed.verified(Data(contentsOf: file), arch: release.arch)
        for known in [store.base, release, journal.newest?.resolve(store.base)].compactMap({ $0 }) {
            guard !BrowserFeed.newer(known.version, than: fresh.version),
                  known.version != fresh.version || known.sha256 == fresh.sha256 else { throw ComponentFailure.stale }
        }
        guard let installedCEF = BrowserFeed.numbers(release.cef), let newCEF = BrowserFeed.numbers(fresh.cef),
              !newCEF.lexicographicallyPrecedes(installedCEF) else { throw ComponentFailure.stale }
        try Task.checkCancellation()
        var next = journal
        next.checked = Int64(Date().timeIntervalSince1970)
        next.newest = .init(fresh)
        try next.save(store.file)
        journal = next
        candidate = fresh.version == release.version ? nil : fresh
    }

    func install(_ target: BrowserRelease, browser: BrowserService, upgrading: Bool) async throws {
        if upgrading, let patch = patch(for: target), let patchTool {
            do {
                let old = release.location(in: store.data)
                try release.verify(old)
                try await stage(target, patch: patch, tool: patchTool, browser: browser)
                return
            } catch ComponentFailure.busy { throw ComponentFailure.busy }
            catch is KernelError { throw ComponentFailure.busy }
            catch {
                try Task.checkCancellation()
                transfer = "fallback"
            }
        }
        try await stage(target, patch: nil, tool: nil, browser: browser)
    }

    private func stage(_ target: BrowserRelease, patch: BrowserPatch?, tool: URL?, browser: BrowserService) async throws {
        let parent = target.location(in: store.data).deletingLastPathComponent()
        try BrowserStorage.check(parent)
        let fm = FileManager.default
        for stale in (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
            where stale.lastPathComponent.hasPrefix(".install-") && UUID(uuidString: String(stale.lastPathComponent.dropFirst(9))) != nil {
            try? fm.removeItem(at: stale)
        }
        try Task.checkCancellation()
        let directory = parent.appendingPathComponent(".install-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let staged = directory.appendingPathComponent("veil-browser.app")
        let bytes = patch?.bytes ?? target.size
        if let capacity = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           capacity < bytes + target.expanded { throw ComponentFailure.storage }
        phase = "downloading"
        if transfer != "fallback" { transfer = patch == nil ? "full" : "delta" }
        let progress = BrowserDownload(total: bytes)
        download = progress
        let url = patch.map { target.url.deletingLastPathComponent().appendingPathComponent($0.name) } ?? target.url
        let file = try await retrieve(url, progress)
        defer { try? fm.removeItem(at: file) }
        phase = "verifying"
        try Task.checkCancellation()
        let source = release.location(in: store.data)
        let unpacking = Task.detached {
            try target.checkArchive(file, patch: patch)
            let executable = tool?.path ?? "/usr/bin/ditto"
            let args = tool == nil ? ["-x", "-k", file.path, directory.path] : ["apply", source.path, staged.path, file.path]
            let unpack = try ChildProcess(executable: executable, arguments: args, environment: [:], directory: nil)
            guard let status = await unpack.wait(timeout: .seconds(180)) else {
                await unpack.terminate()
                throw ComponentFailure.archive
            }
            guard status == 0 else { throw ComponentFailure.archive }
            try target.verify(staged)
        }
        try await withTaskCancellationHandler {
            try await unpacking.value
        } onCancel: {
            unpacking.cancel()
        }
        try Task.checkCancellation()
        try await probe(target, app: staged)
        try await activate(target, browser: browser, staged: staged, rollback: false)
    }

    /// Exercise the actual framed handshake with a disposable profile before the active selection changes.
    func probe(_ target: BrowserRelease, app: URL) async throws {
        phase = "verifying"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = BrowserKernelConfiguration(appPath: app.path, rootDirectory: root.path,
                                                downloadsDirectory: root.appendingPathComponent("downloads").path)
        do {
            let kernel = try await BrowserKernel.launch(config, handlers: KernelHandlers(
                event: { _, _ in }, devtools: { _, _, _ in }, video: { _, _ in }, exited: { _, _ in }),
                environment: ProcessInfo.processInfo.environment)
            let valid = kernel.info["protocolMajor"]?.int == 1 && kernel.info["component"]?.string == target.version
                && kernel.info["cef"]?.string?.hasPrefix(target.cef + "-") == true
            await kernel.shutdown()
            guard valid else { throw ComponentFailure.startup }
        } catch { throw ComponentFailure.startup }
    }

    func activationRecord(_ target: BrowserRelease, rollback: Bool) -> BrowserJournal {
        var next = journal
        next.active = .init(target)
        let compatible = release.cef.split(separator: ".").first == target.cef.split(separator: ".").first
        let installed = FileManager.default.fileExists(atPath: release.location(in: store.data).path)
        next.previous = !rollback && compatible && installed && target.version != release.version ? .init(release) : nil
        next.heldVersion = rollback ? release.version : nil
        next.pending = next.previous != nil
        return next
    }

    func activate(_ target: BrowserRelease, browser: BrowserService, staged: URL?, rollback: Bool) async throws {
        let store = store
        let path = target.location(in: store.data)
        let next = activationRecord(target, rollback: rollback)
        try Task.checkCancellation()
        try await browser.withIdleKernel {
            try Task.checkCancellation()
            try BrowserStorage.check(path.deletingLastPathComponent())
            if let staged {
                let fm = FileManager.default
                if fm.fileExists(atPath: path.path) { try fm.removeItem(at: path) }
                try fm.moveItem(at: staged, to: path)
            }
            try next.save(store.file)
            target.select(path, browser.configuration?.managed)
        }
        candidate = rollback ? release : nil
        journal = next
        release = target
        var keep: Set<String> = [target.version]
        if let old = next.previous { keep.insert(old.version) }
        try? store.removeUnused(keeping: keep)
    }
}
