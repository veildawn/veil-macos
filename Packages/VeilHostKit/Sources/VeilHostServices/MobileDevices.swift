import Darwin
import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilSurfaces

/// The only owner of mobile SDK processes. One instance per daemon, shared by
/// all windows. No device handles, screenshots or gestures go to the database.
actor MobileDevices {
    private enum Boot {
        case ios(String)
        case android(ChildProcess)
    }
    private struct Owned {
        let target: MobileTarget
        let boot: Boot
        var touched: ContinuousClock.Instant
    }

    private var targets = [String: MobileTarget]()
    private let simulatorBridge: String?
    private var simulators = [String: SimulatorSession]()
    private var retryAfter = [String: ContinuousClock.Instant]()
    private var interactive = Set<String>()
    // Local windows share human control. Each still needs its own current
    // geometry-bound frame, and an agent handoff invalidates all of them.
    private var leases = [String: [String: MobileLease]]()
    private var owned = [String: Owned]()
    private var busy = Set<String>()
    private var transfers = Set<String>()
    private var agents = [String: MobileGrant]()
    private var reversing = [String: Set<UInt32>]()
    private var refreshing: Task<VPMobileInventory, Never>?
    private var stopped = false
    private var activity = [String: [VPMobileActivity]]()
    private var activeGesture = [String: VPMobileActivity]()

    private func deadline(_ instant: ContinuousClock.Instant) -> Int64 {
        let remaining = ContinuousClock.now.duration(to: instant).components
        return Int64(Date().timeIntervalSince1970 * 1000) + remaining.seconds * 1000
            + remaining.attoseconds / 1_000_000_000_000_000
    }

    private func event(_ input: VPMobileAction, agent: Bool, lease: MobileLease?) -> VPMobileActivity {
        VPMobileActivity.with {
            $0.timestampMs = Int64(Date().timeIntervalSince1970 * 1000)
            $0.operation = input.operation
            $0.agent = agent
            if agent, let lease, input.operation == .tap || input.operation == .swipe {
                $0.width = lease.width; $0.height = lease.height
                $0.x = input.x; $0.y = input.y
                $0.endX = input.endX; $0.endY = input.endY
                if input.operation == .swipe { $0.durationMs = input.durationMs }
            } else if !agent, input.operation == .swipe, input.x == input.endX, input.y == input.endY {
                // Distinguish a manual hold without recording where the user touched.
                $0.durationMs = input.durationMs
            }
        }
    }

    private func record(_ input: VPMobileAction, id: String, agent: Bool = false, lease: MobileLease? = nil) {
        let item = activeGesture[id] ?? event(input, agent: agent, lease: lease)
        activity[id] = [item] + (activity[id] ?? []).prefix(11)
    }
    private let tools: @Sendable () -> MobileTools

    init(simulatorBridge: String?, tools: @escaping @Sendable () -> MobileTools) {
        self.simulatorBridge = simulatorBridge
        self.tools = tools
    }

    private static func resource(_ target: MobileTarget) -> String {
        switch target.info.kind {
        case .avd: "avd/" + target.address
        case .emulator: target.avd.map { "avd/" + $0 } ?? target.key
        default: target.key
        }
    }

    func inventory() async -> VPMobileInventory {
        if let refreshing { return await refreshing.value }
        let task = Task { await self.collect() }
        refreshing = task
        defer { refreshing = nil }
        return await task.value
    }

    func resolve(_ query: VPMobileTargetQuery) async -> VPMobileDevice {
        _ = await inventory()
        return MobileInventory.resolve(query, in: targets.values) ?? VPMobileDevice()
    }

    private func collect() async -> VPMobileInventory {
        let sdk = tools()
        async let apple = sdk.apple()
        async let android = sdk.android()
        let (a, b) = await (apple, android)
        var result = VPMobileInventory()
        result.issues = a.1 + b.1
        let ids = Dictionary(uniqueKeysWithValues: targets.values.map { ($0.key, $0.info.id) })
        var current = [String: MobileTarget]()
        for var target in MobileInventory.ordered(a.0 + b.0).prefix(512) {
            if let existing = ids[target.key] { target.info.id = existing }
            let key = Self.resource(target)
            if let item = owned[key] {
                switch item.boot {
                case .ios:
                    target.info.owned = target.info.state == "ready"
                case let .android(child):
                    target.info.owned = child.exitStatus == nil && child.stamp.isAlive
                    if target.info.owned {
                        target.info.memoryBytes = Self.resident(child.stamp)
                        if target.info.kind == .avd { target.info.state = "starting" }
                    }
                }
            }
            if target.info.owned, let item = owned[key] {
                target.info.bootDeviceID = item.target.info.id
                target.info.idleDeadlineMs = deadline(item.touched + .seconds(900))
            }
            if let grant = agents[target.info.id], grant.expires > .now, target.info.state == "ready" {
                target.info.agentThreadID = grant.permission.thread.rawValue
            }
            current[target.info.id] = target
            result.devices.append(target.info)
        }
        targets = current
        for id in Array(simulators.keys) where current[id]?.info.state != "ready" { disconnect(id) }
        retryAfter = retryAfter.filter { current[$0.key]?.info.state == "ready" && $0.value > .now }
        leases = leases.filter { current[$0.key]?.info.state == "ready" }.compactMapValues { viewers in
            let live = viewers.filter { $0.value.expires > .now }
            return live.isEmpty ? nil : live
        }
        agents = agents.filter { current[$0.key]?.info.state == "ready" && $0.value.expires > .now }
        activity = activity.filter { current[$0.key]?.info.state == "ready" }
        reversing = reversing.filter { current[$0.key] != nil }
        return result
    }

    private static func resident(_ stamp: ProcessStamp) -> UInt64 {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(stamp.pid, PROC_PIDTASKINFO, 0, &info, size) == size, stamp.isAlive else { return 0 }
        return info.pti_resident_size
    }

    private func disconnect(_ id: String) {
        interactive.remove(id)
        simulators.removeValue(forKey: id)?.close()
    }

    private func capture(_ target: MobileTarget, layer: Bool = false) async throws -> VPMobileFrame {
        let sdk = tools()
        let id = target.info.id
        if target.info.kind == .simulator, let simulatorBridge, retryAfter[id].map({ $0 <= .now }) ?? true {
            var attempted: SimulatorSession?
            do {
                let session = try simulators[id] ?? SimulatorSession(executable: simulatorBridge, target: target, sdk: sdk)
                attempted = session
                simulators[id] = session
                let image = try await session.capture(layer: layer)
                guard simulators[id] === session, !stopped else { throw DomainError(VPErrorCode.mobileUnavailable) }
                if image.simulatorInput { interactive.insert(id) } else { interactive.remove(id) }
                return image
            } catch {
                try Task.checkCancellation()
                guard !stopped, targets[id]?.info.state == "ready" else { throw DomainError(VPErrorCode.mobileUnavailable) }
                // A late failure from another viewer must not disconnect a
                // replacement worker. Never retry input after a failure.
                if simulators[id] === attempted {
                    disconnect(id)
                    retryAfter[id] = .now + .seconds(10)
                }
            }
        }
        return try MobileFrames.decode(try await sdk.capture(target))
    }

    /// The layer presents independently at display cadence. Renew the input
    /// lease and report changes of ownership, geometry and touches separately.
    func watch(_ input: VPMobileWatch, send: StreamSender) async throws {
        var screen: VPMobileFrame?
        if input.layer, UUID(uuidString: input.viewer) != nil, !stopped,
           let target = targets[input.id], target.wiredScreen != nil, target.info.state == "ready",
           let data = try? await tools().deviceFile(["device", "info", "displays", "--device", target.address],
                                                    option: "--json-output", ext: "json") {
            let unique = !targets.values.contains {
                $0.info.kind == .ios && $0.info.id != input.id && $0.info.name == target.info.name
            }
            screen = MobileFrames.usbScreen(data, target: target, viewer: input.viewer, uniqueName: unique)
        }
        var previous: VPMobileFrame?
        var seq: UInt64 = 0
        while !Task.isCancelled {
            let started = ContinuousClock.now
            if targets[input.id]?.wiredScreen == nil { screen = nil }
            let frame = try await preview(input, layer: input.layer, screen: screen)
            let native = frame.contextID != 0 || screen != nil
            if !native || frame != previous {
                seq &+= 1
                try send(seq, frame)
                previous = native ? frame : nil
            }
            // A PNG-only SDK cannot publish a layer. Pace those captures at
            // the source and never run two commands in parallel per viewer.
            let android = targets[input.id]?.info.kind == .emulator || targets[input.id]?.info.kind == .android
            let interval: Duration = native || android ? .milliseconds(100) : .milliseconds(450)
            try await Task.sleep(until: started + interval)
        }
    }

    func preview(_ input: VPMobileWatch, layer: Bool = false) async throws -> VPMobileFrame {
        try await preview(input, layer: layer, screen: nil)
    }

    private func preview(_ input: VPMobileWatch, layer: Bool, screen: VPMobileFrame?) async throws -> VPMobileFrame {
        guard !stopped, UUID(uuidString: input.viewer) != nil,
              let target = targets[input.id], target.info.state == "ready" else {
            throw DomainError(VPErrorCode.mobileUnavailable)
        }
        let key = Self.resource(target)
        owned[key]?.touched = .now
        var image: VPMobileFrame
        if let screen { image = screen }
        else { image = try await capture(target, layer: layer) }
        try Task.checkCancellation()
        guard !stopped, targets[input.id]?.info.state == "ready" else { throw DomainError(VPErrorCode.mobileUnavailable) }
        if let grant = agents[input.id], grant.expires > .now {
            image.frameID = ""
            image.agentThreadID = grant.permission.thread.rawValue
            image.grantDeadlineMs = deadline(grant.expires)
        } else {
            var viewers = (leases[input.id] ?? [:]).filter {
                $0.value.expires > .now && $0.value.width == image.width && $0.value.height == image.height
                    && $0.value.displayID == (image.simulatorInput ? image.frameID : "")
            }
            viewers[input.viewer] = MobileLease.claim(viewers[input.viewer], viewer: input.viewer, image: &image)
            leases[input.id] = viewers
        }
        image.recent = activity[input.id] ?? []
        if !image.agentThreadID.isEmpty, let active = activeGesture[input.id] {
            image.recent.insert(active, at: 0)
        }
        image.mappedPorts = reversing[input.id]?.sorted() ?? []
        return image
    }

    struct ControlTransition: Sendable {
        let threadID: ThreadID?
        let previous: String
        let outcome: String
    }

    @discardableResult
    func perform(_ input: VPMobileAction, allowedPorts: Set<UInt32> = [], grant: MobilePermission? = nil) async throws -> ControlTransition? {
        guard !stopped, UUID(uuidString: input.viewer) != nil, let target = targets[input.id] else {
            throw DomainError(VPErrorCode.mobileUnavailable)
        }
        let key = Self.resource(target)
        if input.operation == .release {
            if leases[input.id]?.removeValue(forKey: input.viewer) != nil {
                guard leases[input.id]?.isEmpty == true else { return nil }
                leases[input.id] = nil
                let outcome = (agents[input.id].map { $0.expires > .now } ?? false) ? "agent" : "none"
                return ControlTransition(threadID: agents[input.id]?.permission.thread, previous: "human", outcome: outcome)
            }
            return nil
        }
        // Takeover is synchronous, even during a capture. The in-flight
        // operation keeps its lock until it has discarded any result.
        if input.operation == .takeover {
            // Two windows may both see the same grant. A late second click
            // must not invalidate the first window's new human lease.
            guard let priorAgent = agents.removeValue(forKey: input.id) else { return nil }
            simulators[input.id]?.cancelInput()
            activeGesture[input.id] = nil
            guard priorAgent.expires > .now else { return nil }
            record(input, id: input.id)
            leases[input.id] = nil
            return ControlTransition(threadID: priorAgent.permission.thread, previous: "agent", outcome: "takeover")
        }
        // A first Photos import can spend minutes initializing an empty library.
        // Keep the independent native input path live, but serialize SDK work
        // and control changes until the transfer has finished.
        let transfer = input.operation == .media || input.operation == .install
        if transfer {
            guard !busy.contains(key), transfers.insert(key).inserted else { throw DomainError(VPErrorCode.threadBusy) }
        } else {
            let native = target.info.kind == .simulator && SimulatorInput.handles(input.operation) && input.operation != .pasteText
            guard (native || !transfers.contains(key)), busy.insert(key).inserted else { throw DomainError(VPErrorCode.threadBusy) }
        }
        defer {
            if transfer { transfers.remove(key) }
            else { busy.remove(key) }
        }
        if input.operation == .boot {
            try await boot(target, key: key)
            return nil
        }
        if let current = agents[input.id], current.expires > .now { throw DomainError(VPErrorCode.notAuthorized) }
        if input.operation == .shutdown {
            guard let entry = owned[key],
                  leases[input.id]?[input.viewer] != nil || leases[input.id]?.values.contains(where: { $0.expires > .now }) != true
            else { throw DomainError(VPErrorCode.notAuthorized) }
            try await close(entry, key: key)
            leases[input.id] = nil
            return nil
        }
        guard let lease = leases[input.id]?[input.viewer], lease.authorizes(input), target.info.state == "ready" else {
            throw DomainError(VPErrorCode.notAuthorized)
        }
        if input.operation == .grant {
            guard let grant, grant.thread.rawValue == input.threadID else {
                throw DomainError(VPErrorCode.notAuthorized)
            }
            let physical = [.android, .ios].contains(target.info.kind)
            if physical {
                // DEV-14: physical devices require explicit per-device high-risk confirmation.
                guard input.argument == "physical_confirmed" else {
                    throw DomainError(VPErrorCode.notAuthorized)
                }
            } else {
                guard target.info.owned, [.simulator, .emulator].contains(target.info.kind), owned[key] != nil else {
                    throw DomainError(VPErrorCode.notAuthorized)
                }
                // A new grant cannot reuse a previous gesture or be inherited by
                // another thread or account. Confirm the original boot first.
                try await verifyBoot(target)
            }
            guard leases[input.id]?[input.viewer]?.authorizes(input) == true else { throw DomainError(VPErrorCode.notAuthorized) }
            let previous = (agents[input.id].map { $0.expires > .now } ?? false) ? "agent" : "human"
            record(input, id: input.id)
            leases[input.id] = nil
            agents[input.id] = MobileGrant(permission: grant, isPhysical: physical)
            return ControlTransition(threadID: grant.thread, previous: previous, outcome: "agent")
        }
        let sdk = tools()
        if target.info.kind == .simulator, SimulatorInput.handles(input.operation),
           input.operation != .pasteText || !lease.displayID.isEmpty {
            guard let session = simulators[input.id], !lease.displayID.isEmpty else { throw DomainError(VPErrorCode.mobileUnavailable) }
            _ = try SimulatorInput(input, width: lease.width, height: lease.height)
            if input.operation == .pasteText {
                let args = try MobileCommands.arguments(input, target: target, width: lease.width, height: lease.height)
                _ = try await sdk.run(MobileTools.xcrun, args, standardInput: Data(input.argument.utf8))
                guard leases[input.id]?[input.viewer]?.authorizes(input) == true else { throw DomainError(VPErrorCode.notAuthorized) }
            }
            owned[key]?.touched = .now
            try await session.send(input, lease: lease, isolation: self)
            record(input, id: input.id)
            return nil
        }
        let args = try MobileCommands.arguments(input, target: target, width: lease.width, height: lease.height)
        if input.operation == .appPermission || input.operation == .testPush {
            try await verifyBoot(target)
            guard leases[input.id]?[input.viewer]?.authorizes(input) == true else { throw DomainError(VPErrorCode.notAuthorized) }
        }
        if input.operation == .reverse && !allowedPorts.contains(input.port) { throw DomainError(VPErrorCode.notAuthorized) }
        if input.operation == .reverseRemove && reversing[input.id]?.contains(input.port) != true {
            throw DomainError(VPErrorCode.notAuthorized)
        }
        owned[key]?.touched = .now
        let executable = [.simulator, .ios].contains(target.info.kind) ? MobileTools.xcrun : sdk.adb
        let needsStdin = input.operation == .testPush || input.operation == .pasteText
        let timeout: Duration = input.operation == .media ? .seconds(300) : input.operation == .install ? .seconds(90) : .seconds(10)
        _ = try await sdk.run(executable, args, timeout: timeout,
                              standardInput: needsStdin ? Data(input.argument.utf8) : nil)
        record(input, id: input.id)
        if input.operation == .reverse { reversing[input.id, default: []].insert(input.port) }
        if input.operation == .reverseRemove { reversing[input.id]?.remove(input.port) }
        return nil
    }

    private func verifyBoot(_ target: MobileTarget) async throws {
        guard let entry = owned[Self.resource(target)] else { throw DomainError(VPErrorCode.notAuthorized) }
        let sdk = tools()
        switch entry.boot {
        case let .ios(token):
            let result = try await sdk.run(MobileTools.xcrun, ["simctl", "getenv", target.address, "VEIL_BOOT_ID"])
            guard String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == token else {
                throw DomainError(VPErrorCode.notAuthorized)
            }
        case let .android(child):
            guard target.info.kind == .emulator, target.transport != nil, target.avd == entry.target.address,
                  child.exitStatus == nil, child.stamp.isAlive else { throw DomainError(VPErrorCode.notAuthorized) }
            let result = try await sdk.run(sdk.adb, target.adbSelector + ["emu", "avd", "name"])
            guard String(decoding: result, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init) == target.avd else {
                throw DomainError(VPErrorCode.notAuthorized)
            }
        }
    }

    func current(id: String, token: UUID, caller: MobilePermission) -> Bool {
        guard !stopped, let grant = agents[id], grant.id == token, grant.allows(caller),
              let target = targets[id], target.info.state == "ready" else { return false }
        if grant.isPhysical {
            return [.android, .ios].contains(target.info.kind)
        }
        return owned[Self.resource(target)] != nil
    }

    private func descriptor(_ target: MobileTarget) -> JSON {
        let android = [.android, .emulator].contains(target.info.kind)
        let isPhysical = [.android, .ios].contains(target.info.kind)
        let gestures = android || interactive.contains(target.info.id)
        let canLogsAndTerminate = target.info.kind != .ios
        return ["id": JSON(target.info.id), "platform": JSON(android ? "android" : "ios"),
                "physical": JSON(isPhysical), "screenshot": true, "gesture": JSON(gestures),
                "hierarchy": JSON(android), "launch": true,
                "terminate": JSON(canLogsAndTerminate), "logs": JSON(canLogsAndTerminate)]
    }

    func accessible(_ caller: MobilePermission) -> [JSON] {
        agents.compactMap { id, grant in
            guard current(id: id, token: grant.id, caller: caller), let target = targets[id] else { return nil }
            return descriptor(target)
        }
    }

    func agentCall(_ caller: MobilePermission, id: String, tool: String, arguments: JSON) async throws -> (UUID, HostToolResult) {
        let denied = DomainError(VPErrorCode.notAuthorized)
        guard let grant = agents[id], current(id: id, token: grant.id, caller: caller), let target = targets[id] else { throw denied }
        let key = Self.resource(target)
        guard busy.insert(key).inserted else { throw DomainError(VPErrorCode.threadBusy) }
        defer { busy.remove(key) }
        if !grant.isPhysical {
            try await verifyBoot(target)
        }
        guard current(id: id, token: grant.id, caller: caller) else { throw denied }
        let sdk = tools()
        if !grant.isPhysical {
            owned[key]?.touched = .now
        }
        var result = HostToolResult(json: ["ok": true], isError: false)
        switch tool {
        case "veil_device_open":
            result.json = ["ok": true, "device": descriptor(target)]
        case "veil_device_screenshot":
            var image = try await capture(target)
            guard current(id: id, token: grant.id, caller: caller) else { throw denied }
            let lease = MobileLease.claim(nil, viewer: grant.id.uuidString, image: &image)
            agents[id]?.lastFrame = lease
            result.json = ["ok": true, "frame_id": JSON(lease.frame), "width": JSON(Int(lease.width)),
                           "height": JSON(Int(lease.height)), "untrusted": true]
            result.image = image.png
        case "veil_device_snapshot":
            guard [.emulator, .android].contains(target.info.kind) else { throw DomainError(VPErrorCode.mobileUnavailable) }
            let xml = try await sdk.run(sdk.adb, target.adbSelector + ["exec-out", "uiautomator", "dump", "/dev/tty"], limit: 2 << 20)
            guard current(id: id, token: grant.id, caller: caller) else { throw denied }
            result.json = ["ok": true, "untrusted_nodes": .array(try MobileHierarchy.parse(xml))]
        case "veil_device_logs":
            guard target.info.kind != .ios else { throw DomainError(VPErrorCode.mobileUnavailable) }
            let maxLines = max(1, min(300, arguments["max_lines"]?.int ?? 100))
            let rawData: Data
            if target.info.kind == .simulator {
                rawData = try await sdk.run(MobileTools.xcrun, ["simctl", "spawn", target.address, "log", "show", "--last", "2m", "--style", "compact"], limit: 512 << 10)
            } else {
                rawData = try await sdk.run(sdk.adb, target.adbSelector + ["logcat", "-d", "-t", String(maxLines)], limit: 256 << 10)
            }
            guard current(id: id, token: grant.id, caller: caller) else { throw denied }
            let text = String(decoding: rawData, as: UTF8.self)
            let tail = text.split(whereSeparator: \.isNewline).suffix(maxLines).map { JSON(String($0.prefix(400))) }
            result.json = ["ok": true, "lines": .array(Array(tail)), "untrusted": true]
        case "veil_device_input":
            let input = try MobileInput.parse(arguments, grant: grant)
            guard let lease = grant.lastFrame else { throw denied }
            agents[id]?.lastFrame = nil
            defer { activeGesture[id] = nil }
            if input.operation == .tap || input.operation == .swipe {
                activeGesture[id] = event(input, agent: true, lease: lease)
            }
            do {
                if target.info.kind == .simulator, SimulatorInput.handles(input.operation) {
                    guard let session = simulators[id], !lease.displayID.isEmpty else { throw DomainError(VPErrorCode.mobileUnavailable) }
                    _ = try SimulatorInput(input, width: lease.width, height: lease.height)
                    try await session.send(input, lease: lease, isolation: self)
                } else {
                    let args = try MobileCommands.arguments(input, target: target, width: lease.width, height: lease.height)
                    let executable = [.simulator, .ios].contains(target.info.kind) ? MobileTools.xcrun : sdk.adb
                    _ = try await sdk.run(executable, args)
                }
            } catch {
                guard current(id: id, token: grant.id, caller: caller) else { throw denied }
                throw error
            }
            guard current(id: id, token: grant.id, caller: caller) else { throw denied }
            record(input, id: id, agent: true, lease: lease)
        default: throw denied
        }
        guard current(id: id, token: grant.id, caller: caller) else { throw denied }
        return (grant.id, result)
    }

    private func boot(_ target: MobileTarget, key: String) async throws {
        guard target.info.state == "stopped", owned[key] == nil, busy.union(owned.keys).count <= 4 else {
            throw DomainError(VPErrorCode.mobileUnavailable)
        }
        let sdk = tools()
        switch target.info.kind {
        case .simulator:
            // A fresh boot marker lets us distinguish the same UDID rebooted
            // elsewhere. Missing or mismatched markers always fail closed.
            let token = UUID().uuidString
            _ = try await sdk.run(MobileTools.xcrun, ["simctl", "boot", target.address],
                                  timeout: .seconds(45), extra: ["SIMCTL_CHILD_VEIL_BOOT_ID": token])
            let item = Owned(target: target, boot: .ios(token), touched: .now)
            owned[key] = item
            if stopped { try? await close(item, key: key) }
        case .avd:
            guard let executable = sdk.emulator, sdk.adb != nil, MobileInventory.validName(target.address) else {
                throw DomainError(VPErrorCode.mobileUnavailable)
            }
            let child = try ChildProcess(executable: executable,
                arguments: ["-avd", target.address, "-no-window", "-no-audio"], environment: sdk.environment,
                directory: "/", pipeStdin: false)
            sdk.observer.started(child.stamp, kind: "mobile.emulator", owner: target.info.id)
            owned[key] = Owned(target: target, boot: .android(child), touched: .now)
            Task { [weak self] in
                let out = Task { for await _ in child.stdout {} }
                let err = Task { for await _ in child.stderr {} }
                _ = await child.wait()
                sdk.observer.exited(child.stamp)
                await self?.exited(key, stamp: child.stamp)
                await out.value
                await err.value
            }
        default:
            throw DomainError(VPErrorCode.notAuthorized)
        }
    }

    private func exited(_ key: String, stamp: ProcessStamp) {
        if case let .android(child) = owned[key]?.boot, child.stamp == stamp { owned[key] = nil }
    }

    private func close(_ entry: Owned, key: String) async throws {
        switch entry.boot {
        case let .android(child):
            if child.exitStatus == nil && child.stamp.isAlive { await child.terminate(grace: .seconds(5)) }
        case let .ios(token):
            let sdk = tools()
            let id = entry.target.address
            let value = try? await sdk.run(MobileTools.xcrun, ["simctl", "getenv", id, "VEIL_BOOT_ID"])
            guard let value, String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == token else {
                owned[key] = nil
                throw DomainError(VPErrorCode.notAuthorized)
            }
            disconnect(entry.target.info.id)
            _ = try await sdk.run(MobileTools.xcrun, ["simctl", "shutdown", id], timeout: .seconds(30))
        }
        owned[key] = nil
    }

    func reap(stop: Bool = false) async {
        if stop { stopped = true; agents.removeAll() }
        for (id, session) in simulators {
            let granted = agents[id].map { $0.expires > .now } ?? false
            if stop || session.canReap(granted: granted) { disconnect(id) }
        }
        guard !owned.isEmpty else { return }
        for key in Array(owned.keys) {
            guard let item = owned[key], stop || item.touched.duration(to: .now) >= .seconds(15 * 60),
                  stop || !transfers.contains(key), busy.insert(key).inserted else { continue }
            defer { busy.remove(key) }
            try? await close(item, key: key)
        }
    }
}
