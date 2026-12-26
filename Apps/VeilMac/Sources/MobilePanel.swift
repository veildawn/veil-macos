import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

extension VPMobileDevice {
    var symbol: String { tablet ? "ipad" : android ? "smartphone" : "iphone" }
}

extension HostStore {
    func mobileAgentName(for threadID: String) -> String {
        let store = cachedThreadStore(for: threadID)
        let turn = store?.activeTurn
        let thread = shell.threads[threadID] ?? store?.thread
        if let id = turn?.memberID ?? thread?.memberID, !id.isEmpty,
           let member = team.member(id: id), !member.name.isEmpty {
            return HiddenControlVisuals.visualize(member.name)
        }
        if let id = turn?.selection.instanceID ?? thread?.selection.instanceID,
           let provider = shell.providers[id] {
            return HiddenControlVisuals.visualize(VeilLabels.instance(provider))
        }
        if let driver = turn?.driver ?? thread?.driver, !driver.isEmpty { return VeilLabels.driver(driver) }
        return String(localized: "devices.agentName")
    }
}

struct MobilePicker {
    let split: Bool
    let visible: Binding<Bool>
    let toggle: () -> Void
    let content: () -> AnyView
}

/// A single target for switching devices. The lower line remains visible
/// while the device is booting, waiting for its first frame or reconnecting.
struct MobileIdentity: View {
    let device: VPMobileDevice
    let picker: MobilePicker?
    let status: LocalizedStringKey
    let color: Color
    var agentName: String?
    var gesture: VPMobileActivity?
    var deadline: Int64 = 0

    var body: some View {
        if let picker {
            Button(action: picker.toggle) { identity }
                .buttonStyle(HoverHighlightStyle())
                .help(picker.split ? "devices.toggleList" : "devices.switch")
                .accessibilityIdentifier("device.switch")
                .popover(isPresented: picker.visible, arrowEdge: .bottom, content: picker.content)
        } else {
            identity
        }
    }

    private var identity: some View {
        let symbol = picker?.split == true ? "list.bullet" : device.symbol
        return HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 20, height: 26)
                .foregroundStyle(VeilTheme.primaryText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(verbatim: device.displayName).font(.system(size: 13, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    if picker != nil && picker?.split == false {
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 5) {
                    Circle().fill(color).frame(width: 6, height: 6)
                    if let agentName {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 5) {
                                Text(status)
                                if let gesture {
                                    Text("·").accessibilityHidden(true)
                                    Text(gesture.title)
                                } else if deadline > 0 {
                                    Text(Date(timeIntervalSince1970: Double(deadline) / 1000), style: .timer)
                                        .monospacedDigit().frame(width: 40, alignment: .leading)
                                }
                            }.fixedSize()
                            Text(status).fixedSize()
                            Text(verbatim: agentName).truncationMode(.middle).accessibilityLabel(Text(status))
                        }
                        .help(Text(status))
                    } else {
                        Text(status).layoutPriority(1)
                        if !device.version.isEmpty {
                            ViewThatFits(in: .horizontal) {
                                Text(verbatim: "·  \(device.systemVersion)").fixedSize()
                                Color.clear.frame(width: 0, height: 0)
                            }
                        }
                    }
                }
                .font(.system(size: 11)).foregroundStyle(VeilTheme.composerSecondaryText).lineLimit(1)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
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
    @State private var showEnvironment = false
    @State private var expandedIssue: String?
    @FocusState private var searching: Bool
    @State private var immersive = false
    @State private var query = ""
    @State private var filter = MobileWorkspace.Filter.all
    @State private var folded = Set<Int>()
    @State private var focused: String?
    @State private var initialized = false
    @AppStorage("devices.listVisible") private var listVisible = false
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
            let wide = proxy.size.width >= 736
            HStack(spacing: 0) {
                if selection == nil || (wide && listVisible && !immersive) {
                    library.frame(width: selection == nil ? nil : 258)
                    if selection != nil { Divider() }
                }
                if let device = selection {
                    let target = SurfaceWindows.Target.device(threadID, device.id)
                    let detached = window.surfaceWindows.contains(target)
                    let split = wide && !immersive
                    let switcher = MobilePicker(split: split, visible: $picker, toggle: {
                        if split { listVisible.toggle() } else { picker.toggle() }
                    }, content: {
                        AnyView(library.frame(width: 330, height: 480))
                    })
                    if device.state == "ready" && !detached {
                        MobileViewer(threadID: threadID, device: device, viewer: viewer, isActive: isActive,
                                     selector: switcher, immersive: $immersive,
                                     stop: { stopping = device }, refresh: { refresh += 1 })
                            .id(device.id)
                    } else {
                        VStack(spacing: 0) {
                            HStack {
                                MobileIdentity(device: device, picker: switcher,
                                               status: detached ? "devices.floating" : hint(device.state),
                                               color: detached ? VeilTheme.added : .secondary)
                                Spacer(minLength: 0)
                                ChromeButton("arrow.clockwise", help: "mobile.refresh") { refresh += 1 }
                            }.padding(.horizontal, 8).frame(height: 54)
                            Divider()
                            if detached { DetachedSurface(target: target).frame(maxWidth: .infinity, maxHeight: .infinity) }
                            else { placeholder(device) }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(VeilTheme.background)
        }
        .onChange(of: picker) { _, visible in
            if visible { focused = selectedID; searching = true }
        }
        .onChange(of: window.isInspectorExpanded(for: threadID)) { _, expanded in if !expanded { immersive = false } }
        .onChange(of: window.pendingDevices[threadID], initial: true) { _, requested in
            guard let requested else { return }
            window.pendingDevices.removeValue(forKey: threadID)
            // Use the resolved row immediately, even if the panel's last scan
            // predates the boot. Later inventory refreshes keep this selection.
            var current = inventory ?? VPMobileInventory()
            current.devices.removeAll { $0.id == requested.id }
            current.devices.insert(requested, at: 0)
            inventory = current
            initialized = true
            focused = nil
            select(requested)
            refresh += 1
        }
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
        if let device = selection, device.physical && device.state != "ready" { selectedID = nil }
        if let device = selection, !device.physical, device.state == "ready" { last = device.id }
        else { immersive = false }
    }

    private func select(_ device: VPMobileDevice) {
        if device.physical && device.state != "ready" {
            expandedIssue = expandedIssue == device.id ? nil : device.id
            return
        }
        picker = false
        let target = SurfaceWindows.Target.device(threadID, device.id)
        if window.surfaceWindows.contains(target) { window.surfaceWindows.show(target); return }
        if device.physical {
            confirming = device
            return
        }
        if device.state == "ready" { last = device.id } else { immersive = false }
        selectedID = device.id
    }

    private func perform(_ operation: VPMobileOperation, _ device: VPMobileDevice) {
        guard !device.physical else { return }
        if operation == .boot {
            guard booting == nil, device.state == "stopped" else { return }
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
        MobileWorkspace.groups(in: devices, query: query, filter: filter, favorites: favorites)
    }

    private func starred(_ d: VPMobileDevice) -> Bool { favorites.split(separator: ",").contains(Substring(d.id)) }

    private var library: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Text("inspector.tab.devices").font(.system(size: 15, weight: .semibold))
                Spacer(minLength: 0)
                if loading { ProgressView().controlSize(.small).accessibilityLabel(Text("mobile.refresh")) }
                ChromeButton("arrow.clockwise", help: "mobile.refresh") { refresh += 1 }
                    .disabled(loading).accessibilityIdentifier("devices.refresh")
                if selection != nil {
                    ChromeButton(picker ? "xmark" : "sidebar.left", help: "devices.hideList") {
                        if picker { picker = false } else { listVisible = false }
                    }
                }
            }
            .padding(.leading, 15).padding(.trailing, 10).frame(height: 46)
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("mobile.search", text: $query)
                        .textFieldStyle(.plain).focused($searching)
                        .accessibilityIdentifier("devices.search")
                        .onSubmit { if let d = results.first(where: { $0.id == focused }) ?? results.first { select(d) } }
                        .onKeyPress(.upArrow) { move(-1); return .handled }
                        .onKeyPress(.downArrow) { move(1); return .handled }
                        .onKeyPress(.escape) {
                            guard !query.isEmpty else { return .ignored }
                            query = ""
                            return .handled
                        }
                    if !query.isEmpty {
                        Button { query = ""; searching = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain).accessibilityLabel(Text("devices.clearSearch"))
                    }
                }
                .font(.system(size: 12)).padding(.horizontal, 9).frame(height: 29)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke(searching ? Color.accentColor : VeilTheme.border, lineWidth: searching ? 1.5 : 1))
                Picker("mobile.all", selection: $filter) {
                    Text("devices.all").tag(MobileWorkspace.Filter.all)
                    Text("mobile.running").tag(MobileWorkspace.Filter.running)
                    Text("devices.ios").tag(MobileWorkspace.Filter.ios)
                    Text("devices.android").tag(MobileWorkspace.Filter.android)
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small)
                .frame(maxWidth: .infinity).accessibilityIdentifier("devices.filter")
            }
            .padding(.horizontal, 13).padding(.bottom, 10)
            if selection == nil && !picker && isActive && !devices.isEmpty && query.isEmpty && filter == .all {
                InspectorGuide(topic: .mobile)
            }
            if failure {
                HStack {
                    Label("mobile.listFailed", systemImage: "exclamationmark.circle")
                    Spacer()
                    Button("mobile.refresh") { refresh += 1 }
                }.font(.callout).padding(12)
            }
            if results.isEmpty {
                emptyLibrary
            } else {
                deviceRows
            }
            Divider()
            resources
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VeilTheme.sidebar)
        .onChange(of: query) { _, _ in focused = nil }
        .onChange(of: filter) { _, _ in focused = nil }
        .onChange(of: searching) { _, active in if !active { focused = nil } }
    }

    private var emptyLibrary: some View {
        let filtered = !query.isEmpty || filter != .all
        return VStack(spacing: 10) {
            if inventory == nil && loading {
                ProgressView("devices.searching").controlSize(.small)
            } else {
                Image(systemName: filtered ? "magnifyingglass" : "iphone.and.arrow.forward")
                    .font(.system(size: 26, weight: .light)).foregroundStyle(.secondary)
                Text(filtered ? "devices.noMatches" : "mobile.empty").font(.headline)
                if filtered {
                    Button("devices.resetFilters") { query = ""; filter = .all }
                } else if let first = inventory?.issues.first {
                    Text(hint(first)).foregroundStyle(.secondary).font(.callout).multilineTextAlignment(.center)
                    Button("devices.environment") { showEnvironment = true }
                } else {
                    Button("mobile.refresh") { refresh += 1 }
                }
            }
        }
        .padding(.horizontal, 16).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var deviceRows: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                        if !group.1.isEmpty {
                            let collapsed = folded.contains(index) && query.isEmpty
                            Button {
                                if !folded.insert(index).inserted { folded.remove(index) }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 9, weight: .semibold)).frame(width: 11)
                                    Text(LocalizedStringKey(group.0))
                                    Text(group.1.count, format: .number).monospacedDigit()
                                    Spacer(minLength: 0)
                                }
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(VeilTheme.composerSecondaryText)
                                .padding(.horizontal, 6).frame(height: 27).contentShape(Rectangle())
                            }
                            .buttonStyle(HoverHighlightStyle())
                            .accessibilityIdentifier("devices.group.\(index)")
                            .padding(.top, index == 0 ? 0 : 7)
                            if !collapsed {
                                ForEach(group.1, id: \.id) { d in row(d).id(d.id) }
                            }
                        }
                    }
                }.padding(.horizontal, 8).padding(.bottom, 12)
            }
            .onChange(of: focused) { _, id in if let id { reader.scrollTo(id) } }
            .onChange(of: selectedID) { _, id in if let id { reader.scrollTo(id) } }
        }
    }

    private var resources: some View {
        let running = devices.filter { !$0.physical && $0.state == "ready" }
        let bytes = running.reduce(UInt64(0)) { $0 &+ $1.memoryBytes }
        let owned = running.filter(\.owned).count
        return HStack(spacing: 6) {
            Image(systemName: "cpu").foregroundStyle(.secondary)
            Text("mobile.resources.summary \(running.count) \(owned)").lineLimit(1)
            Spacer(minLength: 0)
            ChromeButton("info.circle", help: "devices.environment") { showEnvironment.toggle() }
                .accessibilityIdentifier("devices.environment")
                .popover(isPresented: $showEnvironment) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("devices.environment").font(.headline)
                        Text("mobile.resources.summary \(running.count) \(owned)")
                        if bytes > 0 {
                            let memory = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
                            Label { Text(verbatim: memory) } icon: { Image(systemName: "memorychip") }
                        }
                        Text("mobile.resources.auto_stop").foregroundStyle(.secondary)
                        if let issues = inventory?.issues, !issues.isEmpty {
                            Divider()
                            ForEach(issues, id: \.self) { key in
                                Label(hint(key), systemImage: "wrench.and.screwdriver")
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Button("mobile.refresh") { refresh += 1 }.disabled(loading)
                    }.font(.callout).padding(16).frame(width: 285, alignment: .leading)
                }
        }
        .font(.system(size: 11)).foregroundStyle(VeilTheme.composerSecondaryText)
        .padding(.leading, 14).padding(.trailing, 8).frame(height: 38)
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
        let active = (focused ?? selectedID) == d.id
        let sharing = !d.agentThreadID.isEmpty
        let detached = window.surfaceWindows.contains(.device(threadID, d.id))
        let offline = d.physical && d.state != "ready"
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { select(d) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: d.symbol).font(.system(size: 19, weight: .regular))
                            .foregroundStyle(active ? Color.accentColor : VeilTheme.primaryText)
                            .frame(width: 22, height: 27)
                            .overlay(alignment: .bottomTrailing) {
                                if d.state == "ready" {
                                    Circle().fill(sharing ? Color.accentColor : VeilTheme.added)
                                        .frame(width: 8, height: 8)
                                        .overlay(Circle().stroke(VeilTheme.sidebar, lineWidth: 1.5))
                                }
                            }
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Text(verbatim: d.displayName).font(.system(size: 13, weight: .medium))
                                    .lineLimit(1).truncationMode(.middle)
                                if starred(d) { Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange) }
                            }
                            HStack(spacing: 5) {
                                Text(verbatim: d.systemVersion)
                                Text("·").accessibilityHidden(true)
                                if sharing {
                                    Text("browser.controlled_by \(host.mobileAgentName(for: d.agentThreadID))")
                                        .layoutPriority(1)
                                } else {
                                    Text(d.owned && d.state == "ready" ? "mobile.owned" : hint(d.state))
                                        .layoutPriority(1)
                                }
                                if d.owned && d.idleDeadlineMs > 0 && d.id != selectedID {
                                    let deadline = Date(timeIntervalSince1970: Double(d.idleDeadlineMs) / 1000)
                                    if deadline.timeIntervalSinceNow < 72 {
                                        Text(deadline, style: .timer).foregroundStyle(.orange).monospacedDigit()
                                            .help("mobile.resources.auto_stop")
                                    }
                                }
                            }
                            .font(.system(size: 11)).foregroundStyle(VeilTheme.composerSecondaryText).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if detached { Image(systemName: "macwindow").foregroundStyle(.secondary) }
                        else if offline { Image(systemName: expandedIssue == d.id ? "chevron.up" : "info.circle").foregroundStyle(.secondary) }
                        else if active { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                    .padding(.leading, 7).padding(.trailing, 6).frame(minHeight: 48).contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .accessibilityIdentifier("devices.row.\(d.id)")
                if d.state == "stopped" && !d.physical {
                    ChromeButton("play.fill", help: "mobile.start") { perform(.boot, d) }
                        .disabled(booting != nil)
                        .accessibilityIdentifier("devices.start.\(d.id)")
                }
            }
            if offline, expandedIssue == d.id {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(d.issues, id: \.self) { Text(hint($0)).fixedSize(horizontal: false, vertical: true) }
                    Button("mobile.refresh") { refresh += 1 }.disabled(loading)
                }.font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 40).padding(.trailing, 8).padding(.bottom, 10)
            }
        }
        .padding(.trailing, 4)
        .background(active ? Color.accentColor.opacity(0.11) : .clear, in: RoundedRectangle(cornerRadius: 8))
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
            if d.state == "stopped" && !d.physical { Button("mobile.start") { perform(.boot, d) }.disabled(booting != nil) }
            if d.owned { Button("mobile.stop", role: .destructive) { stopping = d }.disabled(sharing) }
        }
    }

    private func placeholder(_ d: VPMobileDevice) -> some View {
        VStack(spacing: 15) {
            Image(systemName: d.symbol).font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
            Text(verbatim: d.displayName).font(.headline)
            if d.state == "starting" { ProgressView("mobile.starting").controlSize(.small) }
            else if d.state == "stopped" { Button("mobile.start") { perform(.boot, d) }.buttonStyle(.borderedProminent).disabled(booting != nil) }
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

extension VPMobileActivity {
    var isHold: Bool {
        operation == .swipe && x == endX && y == endY && durationMs >= 450
    }

    var title: LocalizedStringKey {
        switch operation {
        case .tap: "mobile.tap"
        case .swipe: isHold ? "mobile.hold" : "mobile.swipe"
        case .home: "mobile.home"
        case .back: "mobile.back"
        case .recents: "mobile.recents"
        case .launch: "mobile.launch"
        case .terminate: "mobile.terminate"
        case .openURL: "mobile.url"
        case .appearanceLight: "mobile.light"
        case .appearanceDark: "mobile.dark"
        case .fontSize: "sim.size"
        case .rotation: "sim.rotation"
        case .network: "sim.network"
        case .setLocation: "sim.location"
        case .clearLocation: "sim.clear"
        case .testPush: "sim.push"
        case .appPermission: "sim.privacy"
        case .install: "mobile.install"
        case .media: "mobile.media"
        case .takeover: "mobile.takeover"
        case .grant: "mobile.grant"
        case .hardwareKey: "mobile.hardware_keys"
        case .reverse, .reverseRemove: "devices.portMapping"
        case .pasteText: "mobile.paste_clipboard"
        case .text: "mobile.text"
        case .boot: "mobile.start"
        case .shutdown: "mobile.stop"
        default: "mobile.operation"
        }
    }
}
