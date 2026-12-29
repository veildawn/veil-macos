import CryptoKit
import Foundation

func validatedKey(_ data: Data, expected: Data, source: String) -> Data {
    guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines),
          let seed = Data(base64Encoded: text),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
          key.publicKey.rawRepresentation == expected else {
        fail("\(source)中的签名密钥与工程公钥不匹配，未覆盖任何密钥。")
    }
    return Data(seed.base64EncodedString().utf8)
}

// Veil's sign-release.sh uses files, not Sparkle's default login keychain item.
struct LocalKey {
    let home: URL
    let expected: Data
    private let privateName = "ed25519"
    private let publicName = "public-key-base64.txt"

    init(expected: Data, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
        self.expected = expected
    }

    private func directory(create: Bool) -> Int32? {
        var fd = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { fail("无法打开用户目录。") }
        for name in [".config", "veil-release"] {
            if create && mkdirat(fd, name, 0o700) != 0 && errno != EEXIST {
                fail("无法创建目录 \(name)。")
            }
            let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            let missing = next < 0 && errno == ENOENT
            close(fd)
            if missing && !create { return nil }
            var info = stat()
            guard next >= 0, fstat(next, &info) == 0, info.st_uid == getuid(),
                  info.st_mode & 0o022 == 0 else {
                fail("目录 \(name) 不可用、为符号链接或权限不安全。")
            }
            fd = next
        }
        return fd
    }

    private func contents(_ name: String, in dir: Int32) -> Data? {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { fail("无法安全读取 \(name)，未覆盖任何密钥。") }
        defer { close(fd) }
        var info = stat()
        var bytes = [UInt8](repeating: 0, count: 256)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_size > 0, info.st_size < bytes.count,
              Darwin.read(fd, &bytes, 256) == info.st_size else {
            fail("\(name) 已存在且无法安全读取，未覆盖任何密钥。")
        }
        return Data(bytes.prefix(Int(info.st_size)))
    }

    func read() -> Data? {
        guard let dir = directory(create: false) else { return nil }
        defer { close(dir) }
        if let pub = contents(publicName, in: dir),
           String(data: pub, encoding: .utf8)?.trimmingCharacters(in: .newlines) != expected.base64EncodedString() {
            fail("已有公钥与工程不匹配，未覆盖任何密钥。")
        }
        return contents(privateName, in: dir).map { validatedKey($0, expected: expected, source: "本机") }
    }

    func restore(_ key: Data) {
        let missing = read() == nil
        guard let dir = directory(create: true) else { fail("无法创建密钥目录。") }
        defer { close(dir) }
        if contents(publicName, in: dir) == nil {
            install(Data(expected.base64EncodedString().utf8), as: publicName, in: dir)
        }
        if missing { install(key, as: privateName, in: dir) }
    }

    // Publish only a complete file. RENAME_EXCL also protects a concurrent restore.
    private func install(_ data: Data, as name: String, in dir: Int32) {
        let temp = ".veil-" + UUID().uuidString
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { fail("无法写入密钥目录。") }
        let line = data + Data([10])
        let count = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let ready = count == line.count && fsync(fd) == 0
        close(fd)
        guard ready, renameatx_np(dir, temp, dir, name, UInt32(RENAME_EXCL)) == 0 else {
            unlinkat(dir, temp, 0)
            fail("无法安全创建 \(name)，未覆盖任何密钥。")
        }
    }
}
