import CryptoKit
import Foundation
import MachO
import Security
import VeilEngine
import VeilProtocol
import VeilSurfaces
import VeilSystem
import os

struct BrowserRelease: Sendable {
    let version: String
    let arch: String
    let size: Int64
    let expanded: Int64
    let sha256: String
    var codeHash: String?
    var patches: [BrowserPatch] = []
    var cef = "150.25.31"
    var envelope: Data?

    var url: URL {
        URL(string: "https://github.com/veildawn/veil-browser/releases/download/v\(version)/veil-browser-\(version)-macos-\(arch).zip")!
    }

    func location(in data: String) -> URL {
        URL(fileURLWithPath: data, isDirectory: true)
            .appendingPathComponent("\(DataDirectory.browserComponents)/\(version)/\(arch)/veil-browser.app")
    }

    func verify(_ app: URL) throws {
        var requirement = """
        anchor apple generic and identifier "com.veildawn.veil.browser" and
        certificate 1[field.1.2.840.113635.100.6.2.6] exists and
        certificate leaf[field.1.2.840.113635.100.6.1.13] exists and
        certificate leaf[subject.OU] = "XLH6BHWSX2"
        """
        if let codeHash { requirement += " and cdhash H\"" + codeHash + "\"" }
        let executable = app.appendingPathComponent("Contents/MacOS/veil-browser")
        let handle = try FileHandle(forReadingFrom: executable)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 8), header.count == 8,
              header.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == MH_MAGIC_64,
              header.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: 4, as: Int32.self) }) ==
                (arch == "arm64" ? CPU_TYPE_ARM64 : CPU_TYPE_X86_64) else { throw ComponentFailure.signature }
        var code: SecStaticCode?
        var rule: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess,
              let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              plist["CFBundleVersion"] as? String == version,
              plist["CFBundleExecutable"] as? String == "veil-browser" else { throw ComponentFailure.signature }
    }

    func checkArchive(_ file: URL, patch: BrowserPatch? = nil) throws {
        let size = patch?.bytes ?? self.size
        let sha256 = patch?.sha256 ?? self.sha256
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var count: Int64 = 0
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            count += Int64(bytes.count)
            guard count <= size else { throw ComponentFailure.checksum }
            hash.update(data: bytes)
        }
        guard count == size, hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw ComponentFailure.checksum
        }
    }
}

enum ComponentFailure: String, Error {
    case download, checksum, signature, storage, archive, busy, incompatible, expired, startup, rollback, stale, missing
}

final class BrowserDownload: NSObject, URLSessionDownloadDelegate {
    let total: Int64
    let received = OSAllocatedUnfairLock(initialState: Int64(0))
    private typealias Download = (URL, URLResponse)
    private let continuation = OSAllocatedUnfairLock<CheckedContinuation<Download, Error>?>(initialState: nil)
    init(total: Int64) { self.total = total }

    // Completion-handler downloads suppress didWriteData. Use the delegate path
    // and move the temporary file before returning from didFinishDownloadingTo.
    func start(_ session: URLSession, url: URL) async throws -> (URL, URLResponse) {
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending in
                continuation.withLock { $0 = pending }
                if Task.isCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            // Cancellation before registration is handled by the check above.
            if self.continuation.withLock({ $0 != nil }) { task.cancel() }
        }
    }

    private func finish(_ result: Result<Download, Error>) {
        let pending = continuation.withLock { current in
            defer { current = nil }
            return current
        }
        pending?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allowed = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
        completionHandler(request.url?.scheme == "https" && allowed.contains(request.url?.host ?? "") ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response else { throw ComponentFailure.download }
            let saved = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: saved)
            finish(.success((saved, response)))
        } catch { finish(.failure(error)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        received.withLock { $0 = totalBytesWritten }
        if totalBytesWritten > total || totalBytesExpectedToWrite > total { downloadTask.cancel() }
    }
}

/// One update at a time per leased data directory. The running app stays available until commit.
actor BrowserComponent {
    typealias Fetch = @Sendable (URLSession, URL, BrowserDownload) async throws -> (URL, URLResponse)
    nonisolated let initial: BrowserRelease
    let store: BrowserStorage
    let fetch: Fetch
    let patchTool: URL?
    var journal: BrowserJournal
    var release: BrowserRelease
    var candidate: BrowserRelease?
    var phase = ""
    var transfer = ""
    var download: BrowserDownload?
    private var operation: Task<Void, Never>?
    private var waiters = Set<String>()
    private var failure: ComponentFailure?
    private var stopping = false
    private var automaticOperation = false

    init(release: BrowserRelease, dataDirectory: String, patchTool: URL? = BrowserComponent.bundledTool(),
         fetch: @escaping Fetch = { try await $2.start($0, url: $1) }) {
        let store = BrowserStorage(data: dataDirectory, base: release)
        var journal = BrowserJournal.read(store.file)
        var selected = store.selected(journal)
        if journal.pending, let previous = journal.previous?.resolve(release),
           previous.cef.split(separator: ".").first == selected.cef.split(separator: ".").first,
           !FileManager.default.fileExists(atPath: selected.location(in: dataDirectory).path),
           (try? previous.verify(previous.location(in: dataDirectory))) != nil {
            journal.heldVersion = selected.version
            journal.active = journal.previous
            journal.previous = nil
            journal.pending = false
            try? journal.save(store.file)
            selected = previous
        }
        self.store = store
        self.journal = journal
        self.fetch = fetch
        self.patchTool = patchTool
        self.initial = selected
        self.release = selected
        let newest = journal.newest?.envelope.flatMap { try? BrowserFeed.verified($0, arch: release.arch) }
        let best = newest.flatMap { BrowserFeed.newer($0.version, than: release.version) ? $0 : nil } ?? release
        if BrowserFeed.newer(best.version, than: selected.version) { candidate = best }
    }

    static func bundledTool() -> URL? {
        guard let path = HostExecutable.currentExecutablePath() else { return nil }
        let folder = URL(fileURLWithPath: path).resolvingSymlinksInPath().deletingLastPathComponent()
        guard folder.lastPathComponent == "MacOS", folder.deletingLastPathComponent().lastPathComponent == "Contents" else { return nil }
        let tool = folder.appendingPathComponent("BinaryDelta")
        return FileManager.default.isExecutableFile(atPath: tool.path) ? tool : nil
    }

    var previous: BrowserRelease? {
        guard let old = journal.previous?.resolve(store.base), old.version != release.version,
              old.cef.split(separator: ".").first == release.cef.split(separator: ".").first else { return nil }
        return old
    }

    func monitor(_ browser: BrowserService) async {
        do {
            try await Task.sleep(for: .seconds(30))
            while !stopping && !Task.isCancelled {
                if journal.automatic, browser.isAvailable, browser.canReplaceKernel, operation == nil,
                   journal.checked <= Int64(Date().timeIntervalSince1970) - 86400 {
                    begin(.update, browser: browser, automatic: true)
                }
                try await Task.sleep(for: .seconds(1800))
            }
        } catch {}
    }

    func stop() async {
        stopping = true
        operation?.cancel()
        await operation?.value
    }

    func handle(_ request: VPSurfaceComponentRequest, browser: BrowserService) async throws -> VPSurfaceComponentResponse {
        guard !stopping else { throw CancellationError() }
        var waiter = ""
        switch request.action {
        case .status: break
        case .cancel:
            if waiters.remove(request.waiterID) != nil && waiters.isEmpty && !automaticOperation {
                operation?.cancel()
                await operation?.value
            }
        case .enableUpdates, .disableUpdates:
            guard operation == nil else { return snapshot(browser, error: .busy) }
            var next = journal
            next.automatic = request.action == .enableUpdates
            try next.save(store.file)
            journal = next
            failure = nil
        case .install, .check, .update, .rollback, .cleanup, .remove:
            if operation?.isCancelled == true { await operation?.value }
            if request.action == .install, browser.isAvailable {
                var result = snapshot(browser)
                result.state = "ready"
                result.failure = ""
                return result
            }
            if request.action != .install && request.action != .remove && !browser.isAvailable {
                return snapshot(browser, error: .missing)
            }
            if operation == nil {
                if [.update, .rollback, .remove].contains(request.action), !browser.canReplaceKernel {
                    return snapshot(browser, error: .busy)
                }
                begin(request.action, browser: browser, automatic: false)
            } else if request.action != .install || phase == "removing" {
                return snapshot(browser, error: .busy)
            }
            if [.install, .update].contains(request.action) {
                waiter = UUID().uuidString
                waiters.insert(waiter)
            } else if [.cleanup, .remove, .rollback].contains(request.action) {
                await operation?.value
            }
        case .UNRECOGNIZED: throw DomainError(VPErrorCode.invalidArgument, ["field": "action"])
        }
        var response = snapshot(browser)
        response.waiterID = waiter
        return response
    }

    private func snapshot(_ browser: BrowserService, error: ComponentFailure? = nil) -> VPSurfaceComponentResponse {
        .with {
            $0.installed = browser.isAvailable
            $0.version = release.version
            $0.automatic = journal.automatic
            $0.lastChecked = journal.checked
            $0.previousVersion = previous?.version ?? ""
            $0.availableVersion = candidate?.version ?? ""
            if let candidate { $0.updateBytes = patch(for: candidate)?.bytes ?? candidate.size }
            $0.transfer = transfer
            $0.total = download?.total ?? release.size
            $0.received = download?.received.withLock { $0 } ?? (browser.isAvailable ? release.size : 0)
            $0.failure = (error ?? failure)?.rawValue ?? ""
            if error != nil || failure != nil { $0.state = "failed" }
            else if !phase.isEmpty { $0.state = phase }
            else { $0.state = browser.isAvailable ? "ready" : "missing" }
        }
    }

    private func begin(_ action: VPSurfaceComponentRequest.Action, browser: BrowserService, automatic: Bool) {
        failure = nil
        transfer = ""
        phase = action == .install ? "downloading" : action == .remove ? "removing" : "checking"
        automaticOperation = automatic
        operation = Task {
            defer {
                operation = nil
                waiters.removeAll()
                download = nil
                phase = ""
                automaticOperation = false
            }
            do {
                switch action {
                case .install:
                    try await install(candidate ?? release, browser: browser, upgrading: false)
                case .check, .update:
                    try await discover()
                    if action == .update, let candidate, !automatic || journal.heldVersion != candidate.version {
                        try await install(candidate, browser: browser, upgrading: true)
                    }
                case .rollback:
                    guard let previous else { throw ComponentFailure.rollback }
                    let app = previous.location(in: store.data)
                    try previous.verify(app)
                    try await probe(previous, app: app)
                    try await activate(previous, browser: browser, staged: nil, rollback: true)
                case .cleanup:
                    try store.removeUnused(keeping: [release.version])
                    journal.previous = nil
                    journal.pending = false
                    try journal.save(store.file)
                case .remove:
                    let store = store
                    var cleared = BrowserJournal()
                    cleared.automatic = journal.automatic
                    cleared.newest = journal.newest
                    let saved = cleared
                    try await browser.withIdleKernel {
                        try store.removeUnused(keeping: [])
                        browser.configuration?.managed?.setReady(false)
                        try saved.save(store.file)
                    }
                    journal = cleared
                    release = candidate ?? release
                    candidate = nil
                default: break
                }
            } catch {
                if !Task.isCancelled {
                    failure = error as? ComponentFailure ?? (error is KernelError ? .busy : error is URLError ? .download : .storage)
                    if automatic && action == .update { journal.checked = 0 }
                }
            }
        }
    }

    /// A failed first launch may revert once, only within the same Chromium profile generation.
    func didLaunch(_ managed: ManagedBrowser, success: Bool) -> Bool {
        guard journal.pending, !stopping else { return false }
        if success {
            journal.pending = false
            try? journal.save(store.file)
            return false
        }
        guard operation == nil, let previous else { return false }
        let path = previous.location(in: store.data)
        do {
            try previous.verify(path)
            let next = activationRecord(previous, rollback: true)
            try next.save(store.file)
            previous.select(path, managed)
            candidate = release
            release = previous
            journal = next
            failure = .startup
            return true
        } catch { return false }
    }
}

extension BrowserComponent {
    func retrieve(_ url: URL, _ transfer: BrowserDownload, timeout: TimeInterval = 1800) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: transfer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for attempt in 0...2 {
            try Task.checkCancellation()
            transfer.received.withLock { $0 = 0 }
            do {
                let (file, response) = try await fetch(session, url, transfer)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { return file }
                try? FileManager.default.removeItem(at: file)
                if !(500...599).contains(status) { throw ComponentFailure.download }
            } catch let error as URLError where [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) {
                // A retry always starts with a new temporary file.
            }
            if attempt < 2 { try await Task.sleep(for: .seconds(attempt + 1)) }
        }
        throw ComponentFailure.download
    }
}
