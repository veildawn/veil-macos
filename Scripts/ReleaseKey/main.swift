import CryptoKit
import Foundation
import Security

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 3, ["sync", "restore", "check"].contains(args[1]),
      let expected = Data(base64Encoded: args[2]), expected.count == 32 else {
    fail("请使用 Scripts/sparkle-key.sh sync、restore 或 check。")
}

// Use one synchronizable item per public key. Never update or delete a key.
let service = "com.veildawn.veil.releasekey"
let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: "com.veildawn.veil." + args[2],
    kSecAttrAccessGroup as String: "XLH6BHWSX2." + service,
    kSecAttrSynchronizable as String: true,
    kSecUseDataProtectionKeychain as String: true
]

func requireSuccess(_ status: OSStatus) {
    guard status == errSecSuccess else {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "未知错误"
        fail("访问 Veil iCloud 钥匙串失败（\(status)）\(reason)")
    }
}

func syncedKey() -> Data? {
    var request = query
    request[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    requireSuccess(status)
    guard let data = result as? Data else { fail("无法读取同步密钥。") }
    return validatedKey(data, expected: expected, source: "iCloud 钥匙串")
}

func addKey(_ data: Data) {
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrLabel as String] = "Veil 更新签名密钥"
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
    let status = SecItemAdd(item as CFDictionary, nil)
    if status != errSecDuplicateItem { requireSuccess(status) }
}

umask(0o077)
let local = LocalKey(expected: expected)
switch args[1] {
case "sync":
    guard let key = local.read() else { fail("本机缺少 Veil 更新密钥。") }
    if syncedKey() == nil { addKey(key) }
case "restore":
    guard let key = syncedKey() else {
        fail("尚未找到 Veil 同步密钥，请确认两台 Mac 使用同一个 Apple 账户并已开启 iCloud 钥匙串。")
    }
    local.restore(key)
default:
    break
}
guard let key = local.read(), syncedKey() == key else {
    fail("本机或 iCloud 钥匙串缺少匹配的 Veil 更新密钥。")
}
print("Veil 本机私钥和可同步钥匙串条目均已匹配工程公钥。")
