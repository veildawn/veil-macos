import Foundation
import VeilProtocol

/// Only the host retains hardware identifiers and SDK transport addresses.
/// Identity includes the ADB transport so a recycled serial does not inherit a viewer.
struct MobileTarget: Sendable {
    var info: VPMobileDevice
    let address: String
    let transport: String?
    var avd: String?
    var wiredScreen: String?
    var key: String { "\(info.kind.rawValue)/\(address)/\(transport ?? "")" }
    var adbSelector: [String] { transport.map { ["-t", $0] } ?? ["-s", address] }

    init(kind: VPMobileKind, name: String, address: String, state: String,
         version: String = "", issues: [String] = [], transport: String? = nil) {
        self.address = address
        self.transport = transport
        self.info = .with {
            $0.id = UUID().uuidString
            $0.kind = kind
            $0.name = String(name.prefix(140))
            $0.state = state
            $0.version = String(version.prefix(32))
            $0.issues = issues
        }
    }
}

enum MobileInventory {
    typealias Object = [String: Any]

    static func simulators(_ data: Data) -> [MobileTarget]? {
        let prefix = "com.apple.CoreSimulator.SimRuntime.iOS-"
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let groups = root["devices"] as? [String: [Object]] else { return nil }
        var rows = [MobileTarget]()
        for (runtime, devices) in groups where runtime.hasPrefix(prefix) {
            let version = runtime.dropFirst(prefix.count).replacingOccurrences(of: "-", with: ".")
            for item in devices {
                guard item["isAvailable"] as? Bool != false, let name = item["name"] as? String,
                      let id = item["udid"] as? String, UUID(uuidString: id) != nil else { continue }
                let state: String = switch item["state"] as? String {
                case "Booted": "ready"
                case "Shutdown": "stopped"
                default: "starting"
                }
                rows.append(.init(kind: .simulator, name: name, address: id, state: state, version: version))
            }
        }
        return rows
    }

    static func phones(_ data: Data) -> [MobileTarget]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let result = root["result"] as? Object, let devices = result["devices"] as? [Object] else { return nil }
        return devices.compactMap { device in
            let props = device["properties"] as? Object
            let hardware = (props?["hardware"] ?? device["hardwareProperties"]) as? Object
            let conn = (props?["connection"] ?? device["connectionProperties"]) as? Object
            let state = props?["state"] as? Object
            let os = props?["software"] as? Object
            let legacy = device["deviceProperties"] as? Object
            guard hardware?["reality"] as? String == "physical",
                  ["iOS", "iPadOS"].contains(hardware?["platform"] as? String ?? ""),
                  let id = device["identifier"] as? String, UUID(uuidString: id) != nil,
                  let name = (state?["name"] ?? legacy?["name"] ?? hardware?["marketingName"]) as? String else { return nil }
            let version = (os?["osVersionNumber"] ?? legacy?["osVersionNumber"]) as? String ?? ""
            var issues = [String]()
            let connected = (conn?["state"] ?? conn?["tunnelState"]) as? String
            // CoreDevice tears down an idle developer tunnel even while USB
            // mirroring and on-demand display queries are still available.
            let wired = conn?["transportType"] as? String == "wired" && connected != "unavailable"
            if connected == "unavailable" || (connected == "disconnected" && !wired) { issues.append("offline") }
            if (conn?["pairingState"] as? String) != "paired" { issues.append("pairing") }
            let mode = state?["developerModeStatus"] ?? legacy?["developerModeStatus"]
            if mode as? String == "disabled" || (mode as? Object)?["disabled"] != nil {
                issues.append("developer")
            }
            if !wired, (state?["ddiServicesAvailable"] ?? legacy?["ddiServicesAvailable"]) as? Bool == false {
                issues.append("diskImage")
            }
            if state?["locked"] as? Bool == true { issues.append("locked") }
            var phone = MobileTarget(kind: .ios, name: name, address: id, state: issues.isEmpty ? "ready" : "unavailable",
                                     version: version, issues: issues)
            if wired, issues.isEmpty { phone.wiredScreen = hardware?["udid"] as? String ?? id }
            return phone
        }
    }

    static func validName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 180 && value.first != "-" && !value.contains("..")
            && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    static func virtualDevices(_ text: String) -> [MobileTarget] {
        text.split(whereSeparator: \.isNewline).map(String.init).filter(validName).map {
            .init(kind: .avd, name: $0, address: $0, state: "stopped")
        }
    }

    static func android(_ text: String) -> [MobileTarget] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2, ["device", "offline", "unauthorized", "authorizing"].contains(fields[1]) else { return nil }
            let serial = fields[0]
            guard serial.first != "-", serial.utf8.count <= 256,
                  serial.utf8.allSatisfy({ $0 >= 33 && $0 < 127 }) else { return nil }
            let transport = fields.first { $0.hasPrefix("transport_id:") }.flatMap { UInt64($0.dropFirst(13)) }.map(String.init)
            let model = fields.first { $0.hasPrefix("model:") }.map { $0.dropFirst(6).replacingOccurrences(of: "_", with: " ") }
            let emulator = serial.hasPrefix("emulator-") && UInt16(serial.dropFirst(9)) != nil
            let issues: [String] = switch fields[1] {
            case "device": []
            case "offline": ["offline"]
            default: ["unauthorized"]
            }
            return .init(kind: emulator ? .emulator : .android, name: model ?? (emulator ? serial : "Android"),
                         address: serial, state: issues.isEmpty ? "ready" : "unavailable",
                         issues: issues, transport: transport)
        }
    }

    /// Never guess among several running devices or return a physical device.
    static func resolve(_ query: VPMobileTargetQuery, in targets: some Sequence<MobileTarget>) -> VPMobileDevice? {
        guard !query.threadID.isEmpty, let selector = query.selector else { return nil }
        var match: VPMobileDevice?
        for target in targets {
            let device = target.info
            guard device.kind == .simulator || device.kind == .emulator,
                  device.state == "ready" || device.state == "starting" else { continue }
            switch selector {
            case let .sharedID(id):
                guard device.agentThreadID == query.threadID, id.isEmpty || device.id == id else { continue }
            case let .simulator(value):
                guard device.kind == .simulator, !value.isEmpty else { continue }
                if value == "booted" {
                    guard device.state == "ready" else { continue }
                } else if UUID(uuidString: value) != nil {
                    guard target.address.caseInsensitiveCompare(value) == .orderedSame else { continue }
                } else if device.name != value { continue }
            case let .emulator(serial):
                guard device.kind == .emulator, serial.isEmpty || target.address == serial else { continue }
            }
            guard match == nil else { return nil }
            match = device
        }
        return match
    }

    static func ordered(_ rows: [MobileTarget]) -> [MobileTarget] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0.key).inserted }.sorted { a, b in
            let left = a.info, right = b.info
            if left.kind != right.kind { return left.kind.rawValue < right.kind.rawValue }
            if left.version != right.version { return left.version.compare(right.version, options: .numeric) == .orderedDescending }
            return (left.name, a.address) < (right.name, b.address)
        }
    }
}
