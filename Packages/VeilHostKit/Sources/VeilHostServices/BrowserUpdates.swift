import CryptoKit
import Foundation
import VeilSurfaces

struct BrowserPatch: Codable, Sendable {
    let source: String
    let name: String
    let bytes: Int64
    let sha256: String
}

struct BrowserFeed: Decodable, Sendable {
    struct Envelope: Codable { let payload: Data; let signature: Data }
    struct Asset: Decodable {
        let name: String
        let bytes: Int64
        let expanded: Int64
        let sha256: String
        let cdhash: String
        let cef: String
        let deltas: [BrowserPatch]
    }
    let product: String
    let version: String
    let protocolMajor: Int
    let minimumOS: Int
    let issued: Int64
    let expires: Int64
    let assets: [String: Asset]

    static let url = URL(string: "https://github.com/veildawn/veil-browser/releases/latest/download/browser-update.json")!
    static let key = Data(base64Encoded: "3M3Q6rdvFs9eWQfolMe15Op2Ja2JTnysAK0PfqArjo0=")!

    static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let result = parts.compactMap { Int($0) }
        guard parts.count == 3, result.count == 3, result.allSatisfy({ $0 >= 0 && $0 <= 99999999 }),
              result.map(String.init).joined(separator: ".") == version else { return nil }
        return result
    }

    static func newer(_ lhs: String, than rhs: String) -> Bool {
        guard let a = numbers(lhs), let b = numbers(rhs) else { return false }
        return b.lexicographicallyPrecedes(a)
    }

    static func verified(_ data: Data, arch: String, key: Data = key,
                         now: Int64? = Int64(Date().timeIntervalSince1970)) throws -> BrowserRelease {
        let decoder = JSONDecoder()
        guard data.count <= 65536, let envelope = try? decoder.decode(Envelope.self, from: data),
              let signer = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              signer.isValidSignature(envelope.signature, for: envelope.payload),
              let feed = try? decoder.decode(Self.self, from: envelope.payload),
              feed.product == "com.veildawn.veil.browser", numbers(feed.version) != nil,
              feed.issued > 0, feed.expires > feed.issued, feed.expires - feed.issued <= 366 * 86400
        else { throw ComponentFailure.signature }
        // Expiration applies to remote discovery. An installed version must keep working offline.
        if let now, feed.issued > now + 300 || feed.expires <= now { throw ComponentFailure.expired }
        guard feed.protocolMajor == 1, (14...ProcessInfo.processInfo.operatingSystemVersion.majorVersion).contains(feed.minimumOS),
              let asset = feed.assets[arch], numbers(asset.cef) != nil else { throw ComponentFailure.incompatible }
        func hex(_ value: String, _ length: Int) -> Bool {
            value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard asset.name == "veil-browser-\(feed.version)-macos-\(arch).zip",
              (1...1_073_741_824).contains(asset.bytes), (1...2_147_483_648).contains(asset.expanded),
              hex(asset.sha256, 64), hex(asset.cdhash, 40), asset.deltas.count <= 4,
              Set(asset.deltas.map(\.source)).count == asset.deltas.count else { throw ComponentFailure.signature }
        for patch in asset.deltas {
            guard newer(feed.version, than: patch.source),
                  patch.name == "veil-browser-\(feed.version)-from-\(patch.source)-macos-\(arch).delta",
                  patch.bytes > 0, patch.bytes < asset.bytes, hex(patch.sha256, 64) else { throw ComponentFailure.signature }
        }
        var release = BrowserRelease(version: feed.version, arch: arch, size: asset.bytes,
                                     expanded: asset.expanded, sha256: asset.sha256)
        release.patches = asset.deltas
        release.codeHash = asset.cdhash
        release.cef = asset.cef
        release.envelope = data
        return release
    }
}

/// Persist only signed records or a reference to a compiled-in release. No local path or URL is trusted.
struct BrowserJournal: Codable, Sendable {
    struct Record: Codable, Sendable {
        let version: String
        let envelope: Data?

        init(_ release: BrowserRelease) {
            version = release.version
            envelope = release.envelope
        }

        func resolve(_ base: BrowserRelease) -> BrowserRelease? {
            if let envelope {
                guard let candidate = try? BrowserFeed.verified(envelope, arch: base.arch, now: nil),
                      candidate.version == version else { return nil }
                return candidate
            }
            if version == base.version { return base }
            if let old = BrowserRelease.legacy, old.version == version, old.arch == base.arch { return old }
            return nil
        }
    }

    var active: Record?
    var previous: Record?
    var newest: Record?
    var automatic = true
    var checked: Int64 = 0
    var heldVersion: String?
    var pending = false

    static func read(_ file: URL) -> Self {
        guard let data = try? Data(contentsOf: file), data.count < 400000,
              let journal = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return journal
    }

    func save(_ file: URL) throws {
        try BrowserStorage.check(file.deletingLastPathComponent(), levels: 2)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}

struct BrowserStorage: Sendable {
    let data: String
    let base: BrowserRelease
    var root: URL { URL(fileURLWithPath: data).appendingPathComponent(DataDirectory.browserComponents) }
    var file: URL { root.appendingPathComponent("state-\(base.arch).json") }

    static func check(_ dir: URL, levels: Int = 4) throws {
        var parent = dir
        for _ in 0..<levels {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: parent.path)) != nil {
                throw ComponentFailure.storage
            }
            parent.deleteLastPathComponent()
        }
    }

    func selected(_ journal: BrowserJournal) -> BrowserRelease {
        if let active = journal.active?.resolve(base) { return active }
        if let old = BrowserRelease.legacy, old.arch == base.arch, old.version != base.version,
           !FileManager.default.fileExists(atPath: base.location(in: data).path),
           FileManager.default.fileExists(atPath: old.location(in: data).path) { return old }
        return base
    }

    func removeUnused(keeping versions: Set<String>) throws {
        try Self.check(root, levels: 2)
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }
        for name in try fm.contentsOfDirectory(atPath: root.path)
            where BrowserFeed.numbers(name) != nil && !versions.contains(name) {
            let folder = root.appendingPathComponent(name).appendingPathComponent(base.arch)
            guard (try? Self.check(folder)) != nil else { continue }
            let bundle = folder.appendingPathComponent("veil-browser.app")
            if fm.fileExists(atPath: bundle.path) { try fm.removeItem(at: bundle) }
            // rmdir never descends into unrelated files or another architecture.
            _ = rmdir(folder.path)
            _ = rmdir(folder.deletingLastPathComponent().path)
        }
    }
}
extension BrowserRelease {
    #if arch(arm64)
    static let legacy: BrowserRelease? = BrowserRelease(
        version: "1.0.0", arch: "arm64", size: 137666461, expanded: 343940459,
        sha256: "e1b354914717633769b7fb04b081c4d0638711f0f75f6b4efae785ade6d87d89",
        codeHash: "6d597ceb251d67b1c186688e127a678469b8c288"
    )
    #elseif arch(x86_64)
    static let legacy: BrowserRelease? = BrowserRelease(
        version: "1.0.0", arch: "x86_64", size: 149196714, expanded: 358680925,
        sha256: "825755714dd8bb487e0caf9b70902bfa1fb3f9cb0d209c81a68cc2c5686feb8c",
        codeHash: "7c8e8df9b0c7621edf16c4734fcebdd948d1c247"
    )
    #else
    static let legacy: BrowserRelease? = nil
    #endif
}
