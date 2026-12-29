import CryptoKit
import Foundation
import Security

// 独立签名的发版工具，客户端没有这个钥匙串访问组。
typealias Query = [String: Any]
let account = "com.veildawn.veil"
let service = account + ".releasekey"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func requireSuccess(_ status: OSStatus, _ operation: String) {
    guard status == errSecSuccess else {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "未知错误"
        fail("\(operation)失败（\(status)）\(reason)")
    }
}

let args = CommandLine.arguments
guard args.count == 3, ["sync", "restore", "check"].contains(args[1]),
      let expected = Data(base64Encoded: args[2]), expected.count == 32 else {
    fail("请使用 Scripts/sparkle-key.sh sync、restore 或 check。")
}

let local: Query = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "https://sparkle-project.org",
    kSecAttrAccount as String: account,
    kSecAttrProtocol as String: kSecAttrProtocolSSH
]
// 以公钥区分版本，避免密钥轮换时不同机器互相覆盖。
let synced: Query = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: account + "." + args[2],
    kSecAttrAccessGroup as String: "XLH6BHWSX2." + service,
    kSecAttrSynchronizable as String: true,
    kSecUseDataProtectionKeychain as String: true
]

func readKey(_ query: Query, from name: String) -> Data? {
    var request = query
    request[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    requireSuccess(status, "读取" + name)
    guard let encoded = result as? Data, let seed = Data(base64Encoded: encoded),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
          key.publicKey.rawRepresentation == expected else {
        fail(name + "中的签名密钥与工程公钥不匹配，未覆盖任何密钥。")
    }
    return encoded
}

func addKey(_ data: Data, to query: Query, label: String) {
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrLabel as String] = label
    if query[kSecAttrSynchronizable as String] != nil {
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
    } else {
        item[kSecAttrIsSensitive as String] = true
        item[kSecAttrIsPermanent as String] = true
        item[kSecAttrComment as String] = "Veil 更新公钥 " + args[2]
    }
    let status = SecItemAdd(item as CFDictionary, nil)
    if status != errSecDuplicateItem { requireSuccess(status, "写入" + label) }
    guard readKey(query, from: label) == data else { fail("写入后验证失败。") }
}

let localKey = readKey(local, from: "本机登录钥匙串")
let syncKey = readKey(synced, from: "iCloud 钥匙串")
switch args[1] {
case "sync":
    guard let key = localKey else { fail("本机没有发版密钥，请在原发版 Mac 上启用同步。") }
    if syncKey == nil { addKey(key, to: synced, label: "Veil 更新签名密钥") }
case "restore":
    guard let key = syncKey else { fail("暂未发现同步密钥。请检查两台 Mac 的 Apple 账户和 iCloud 钥匙串同步状态。") }
    if localKey == nil { addKey(key, to: local, label: "Veil Sparkle 更新签名密钥") }
default:
    guard localKey != nil, syncKey != nil else { fail("本机缺少登录钥匙串或同步钥匙串中的签名密钥。") }
}
print("本机 Sparkle 密钥和可同步钥匙串条目均已匹配工程公钥。")
