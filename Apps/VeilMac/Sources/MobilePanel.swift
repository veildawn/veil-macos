import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

extension VPMobileDevice {
    var physical: Bool { kind == .android || kind == .ios }
    var android: Bool { [.android, .avd, .emulator].contains(kind) }
    var tablet: Bool { name.localizedCaseInsensitiveContains("ipad") || name.localizedCaseInsensitiveContains("tablet") }
    var displayName: String { HiddenControlVisuals.visualize(name) }
    var symbol: String { tablet ? "ipad" : android ? "smartphone" : "iphone" }
}

struct MobilePanel: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let threadID: String
    let isActive: Bool
    @State private var inventory: VPMobileInventory?
    @State private var selectedID: String?
    @State private var viewer = UUID().uuidString
    @State private var refresh = 0
    @State private var loading = false
    @State private var booting: VPMobileDevice?
    @State private var failure = false
    @State private var confirming: VPMobileDevice?
    @State private var stopping: VPMobileDevice?
    @State private var picker = false
    @State private var immersive = false
    @State private var query = ""
    @State private var filter = 0
    @State private var folded = Set<Int>()
    @State private var focused: String?
    @State private var initialized = false
    @AppStorage("devices.listVisible") private var listVisible = true
    @AppStorage("devices.last") private var last = ""
    @AppStorage("devices.favorites") private var favorites = ""

    private var devices: [VPMobileDevice] { inventory?.devices ?? [] }
    private var selection: VPMobileDevice? {
        guard let selectedID else { return nil }
        if let booting, booting.id == selectedID { return booting }
        return devices.first { $0.id == selectedID }
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 660
            HStack(spacing: 0) {
                if selection == nil || (wide && listVisible && !immersive) {
                    library.frame(width: selection == nil ? nil : 242)
                    if selection != nil { Divider() }
                }
                if let device = selection {
                    let target = SurfaceWindows.Target.device(threadID, device.id)
                    let detached = window.surfaceWindows.contains(target)
                    let name = Button {
                        if wide && !immersive { listVisible.toggle() } else { picker.toggle() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: device.symbol)
                            Text(verbatim: device.displayName).lineLimit(1).fontWeight(.medium)
                            Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                        }.padding(4).contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle()).help("mobile.all")
                    .popover(isPresented: $picker, arrowEdge: .bottom) { library.frame(width: 310, height: 460) }
                    if device.state == "ready" && !detached {
                        MobileViewer(threadID: threadID, device: device, viewer: viewer, isActive: isActive,
                                     selector: AnyView(name), immersive: $immersive,
                                     stop: { stopping = device }, refresh: { refresh += 1 })
                            .id(device.id)
                    } else {
                        VStack(spacing: 0) {
                            HStack { name; Spacer() }.padding(8)
                            Divider()
                            if detached { DetachedSurface(target: target) }
                            else { placeholder(device) }
                        }.frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(VeilTheme.background)
        }
        .onChange(of: window.isInspectorExpanded(for: threadID)) { _, expanded in if !expanded { immersive = false } }
        .task(id: "\(isActive)-\(refresh)") {
            guard isActive else { return }
            repeat {
                loading = true
                let result: VPMobileInventory? = try? await host.request(.mobileList, VPEmpty())
                guard !Task.isCancelled else { return }
                loading = false
                failure = result == nil
                if let result { reconcile(result) }
                do { try await Task.sleep(for: .seconds(booting != nil || selection?.state == "starting" ? 2 : 12)) }
                catch { return }
            } while !Task.isCancelled
        }
        .confirmationDialog("mobile.physical", isPresented: showing($confirming), presenting: confirming) { device in
            Button("mobile.connect") {
                guard devices.contains(where: { $0.id == device.id && $0.state == "ready" }) else { return }
                selectedID = device.id
            }
        } message: { _ in Text("mobile.privacy") }
        .confirmationDialog("mobile.stop", isPresented: showing($stopping), presenting: stopping) { device in
            Button("mobile.stop", role: .destructive) { perform(.shutdown, device) }
        } message: { device in Text(verbatim: device.displayName) }
    }

    private func showing(_ value: Binding<VPMobileDevice?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func reconcile(_ result: VPMobileInventory) {
        inventory = result
        if !initialized {
            initialized = true
            selectedID = MobileWorkspace.initial(result.devices, thread: threadID, last: last)
        } else if let id = selectedID, booting?.id != id {
            selectedID = MobileWorkspace.successor(id, in: result.devices)
        }
        if let device = selection, !device.physical, device.state == "ready" { last = device.id }
        else { immersive = false }
    }

    private func select(_ device: VPMobileDevice) {
        picker = false
        let target = SurfaceWindows.Target.device(threadID, device.id)
        if window.surfaceWindows.contains(target) { window.surfaceWindows.show(target); return }
        if device.physical {
            if device.state == "ready" { confirming = device }
            return
        }
        if device.state == "ready" { last = device.id } else { immersive = false }
        selectedID = device.id
    }

    private func perform(_ operation: VPMobileOperation, _ device: VPMobileDevice) {
        guard !device.physical else { return }
        if operation == .boot {
            guard booting == nil else { return }
            select(device)
            booting = device
            booting?.state = "starting"
        }
        Task {
            let _: VPEmpty? = await host.call(.mobileAction, VPMobileAction.with {
                $0.id = device.id; $0.viewer = viewer; $0.operation = operation
            })
            if operation == .boot { booting = nil }
            refresh += 1
        }
    }

    private var groups: [(String, [VPMobileDevice])] {
        let filtered = devices.filter { device in
            let matches = query.isEmpty || (device.name + " " + device.version).localizedCaseInsensitiveContains(query)
            return matches && (filter == 0 || (filter == 1 && device.state == "ready") ||
                               filter == (device.android ? 3 : 2))
        }.sorted { starred($0) && !starred($1) }
        return [
            ("mobile.running", filtered.filter { !$0.physical && ["ready", "starting"].contains($0.state) }),
            ("mobile.physicalGroup", filtered.filter(\.physical)),
            ("mobile.simulator", filtered.filter { $0.kind == .simulator && $0.state == "stopped" }),
            ("mobile.emulator", filtered.filter { !$0.physical && $0.android && !["ready", "starting"].contains($0.state) })
        ]
    }

    private func starred(_ d: VPMobileDevice) -> Bool { favorites.split(separator: ",").contains(Substring(d.id)) }

    private var library: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("inspector.tab.devices").font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                ChromeButton("arrow.clockwise", help: "mobile.refresh") { refresh += 1 }
                if selection != nil {
                    ChromeButton("sidebar.left", help: "mobile.all") {
                        if picker { picker = false } else { listVisible = false }
                    }
                }
            }
            TextField("mobile.search", text: $query).textFieldStyle(.roundedBorder)
                .onSubmit { if let d = results.first(where: { $0.id == focused }) ?? results.first { select(d) } }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onKeyPress(.downArrow) { move(1); return .handled }
            Picker("mobile.all", selection: $filter) {
                Text("devices.all").tag(0)
                Text("mobile.running").tag(1)
                Text("devices.ios").tag(2)
                Text("devices.android").tag(3)
            }.labelsHidden().pickerStyle(.segmented).controlSize(.small)
            if failure { Text("mobile.listFailed").foregroundStyle(.orange) }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if results.isEmpty && !loading { Text("mobile.empty").foregroundStyle(.secondary) }
                        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                            if !group.1.isEmpty {
                                Button {
                                    if !folded.insert(index).inserted { folded.remove(index) }
                                } label: {
                                    HStack {
                                        Image(systemName: folded.contains(index) && query.isEmpty ? "chevron.right" : "chevron.down")
                                        Text(LocalizedStringKey(group.0))
                                        Spacer()
                                        Text(group.1.count, format: .number)
                                    }.font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.vertical, 5)
                                }.buttonStyle(.plain)
                                .padding(.top, index == 0 ? 0 : 6)
                                if !folded.contains(index) || !query.isEmpty {
                                    ForEach(group.1, id: \.id) { d in row(d).id(d.id) }
                                }
                            }
                        }
                        ForEach(inventory?.issues ?? [], id: \.self) { key in
                            Label(hint(key), systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal, 1)
                }.onChange(of: focused) { _, id in if let id { reader.scrollTo(id) } }
            }
            Divider()
            let running = devices.filter { $0.state == "ready" }
            let bytes = running.reduce(UInt64(0)) { $0 + $1.memoryBytes }
            Label("mobile.resources.summary \(running.count) \(running.filter(\.owned).count)", systemImage: "memorychip")
            if bytes > 0 { Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)) }
            if running.contains(where: \.owned) { Text("mobile.resources.auto_stop").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(11).font(.caption).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VeilTheme.sidebar)
        .onChange(of: query) { _, _ in focused = nil }
    }

    private var results: [VPMobileDevice] { groups.flatMap { $0.1 } }

    private func move(_ step: Int) {
        let items = results
        guard !items.isEmpty else { return }
        folded.removeAll()
        let next = (items.firstIndex { $0.id == focused } ?? (step > 0 ? -1 : items.count)) + step
        focused = items[min(items.count - 1, max(0, next))].id
    }

    private func row(_ d: VPMobileDevice) -> some View {
        HStack(spacing: 5) {
            Button { select(d) } label: {
                HStack(spacing: 8) {
                    Image(systemName: d.symbol).font(.system(size: 16)).frame(width: 19)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: d.displayName).fontWeight(.medium).lineLimit(1)
                        HStack(spacing: 4) {
                            if !d.version.isEmpty { Text(verbatim: d.version) }
                            if d.owned { Text("mobile.owned") } else { Text(hint(d.state)) }
                        }.font(.caption).foregroundStyle(.secondary)
                        ForEach(d.issues, id: \.self) { Text(hint($0)).font(.caption).foregroundStyle(.secondary) }
                        if d.owned && d.idleDeadlineMs > 0 && d.id != selectedID {
                            let deadline = Date(timeIntervalSince1970: Double(d.idleDeadlineMs) / 1000)
                            if deadline.timeIntervalSinceNow < 72 {
                                Label { Text(deadline, style: .timer) } icon: { Image(systemName: "clock") }
                                    .font(.caption).foregroundStyle(.orange).help("mobile.resources.auto_stop")
                            }
                        }
                    }
                    Spacer(minLength: 0)
                    if starred(d) { Image(systemName: "star.fill").foregroundStyle(.yellow) }
                    if window.surfaceWindows.contains(.device(threadID, d.id)) { Image(systemName: "macwindow") }
                    else if !d.agentThreadID.isEmpty { Image(systemName: "sparkles").foregroundStyle(.purple) }
                    else if d.state == "ready" { Circle().fill(.green).frame(width: 6, height: 6) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if d.state == "stopped" && !d.physical {
                ChromeButton("play", help: "mobile.start") { perform(.boot, d) }.disabled(booting != nil)
            }
        }.padding(7)
        .background((focused ?? selectedID) == d.id ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            Button(starred(d) ? LocalizedStringKey("devices.unstar") : LocalizedStringKey("devices.star")) {
                var ids = favorites.split(separator: ",").map(String.init).filter { $0 != d.id }
                if !starred(d) { ids.append(d.id) }
                favorites = ids.suffix(128).joined(separator: ",")
            }
            Button("devices.copyID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(d.id, forType: .string)
            }
            if d.state == "stopped" && !d.physical { Button("mobile.start") { perform(.boot, d) } }
            if d.owned { Button("mobile.stop", role: .destructive) { stopping = d } }
        }
    }

    private func placeholder(_ d: VPMobileDevice) -> some View {
        VStack(spacing: 15) {
            Image(systemName: d.symbol).font(.system(size: 64, weight: .thin)).foregroundStyle(.secondary)
            Text(verbatim: d.displayName).font(.headline)
            if d.state == "starting" { ProgressView("mobile.starting").controlSize(.small) }
            else if d.state == "stopped" { Button("mobile.start") { perform(.boot, d) }.disabled(booting != nil) }
            else {
                ForEach(d.issues, id: \.self) { Text(hint($0)).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                Button("mobile.refresh") { refresh += 1 }
            }
            if failure { Text("mobile.listFailed").font(.caption).foregroundStyle(.orange) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func hint(_ key: String) -> LocalizedStringKey {
        switch key {
        case "adb": "mobile.hint.adb"
        case "avd": "mobile.hint.avd"
        case "emulator": "mobile.hint.emulator"
        case "xcode": "mobile.hint.xcode"
        case "runtime": "mobile.hint.runtime"
        case "devicectl": "mobile.hint.devicectl"
        case "developer": "mobile.hint.developer"
        case "diskImage": "mobile.hint.diskImage"
        case "locked": "mobile.hint.locked"
        case "pairing": "mobile.hint.pairing"
        case "offline": "mobile.hint.offline"
        case "unauthorized": "mobile.hint.unauthorized"
        case "ready": "mobile.ready"
        case "starting": "mobile.starting"
        case "stopped": "mobile.stopped"
        default: "mobile.unavailable"
        }
    }
}
