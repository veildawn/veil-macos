import AppKit
import SwiftUI
import VeilProtocol
import VeilUI
import UniformTypeIdentifiers

/// A visible viewer has at most one capture in flight. Preview and input
/// ownership are independent: never infer touch capability from the lease.
struct MobileViewer: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let threadID: String
    let device: VPMobileDevice
    let viewer: String
    let isActive: Bool
    var selector: AnyView? = nil
    var immersive: Binding<Bool> = .constant(false)
    var stop: (() -> Void)? = nil
    var refresh: (() -> Void)? = nil
    @State var frame: VPMobileFrame?
    @State var image: NSImage?
    @State private var failed = false
    @State private var retry = 0
    @State private var pending = false
    @State private var confirmingGrant = false
    @State private var setting: VPMobileOperation?
    @State private var entry = ""
    @State private var operation: VPMobileOperation = .launch
    @State private var proposed: URL?
    @State private var ports = [UInt32]()
    @State private var mapped = Set<UInt32>()
    @State private var exporting = false
    @State private var captured = Data()
    @State private var annotation: SurfaceCapture?
    @State var tab = 0
    @State private var history = false
    @State private var hovering = false
    @State private var compactOpen = false
    @State private var pinned = true
    @State private var zoom: CGFloat = 1
    @State private var pan = CGSize.zero
    @State private var feedback: VPMobileActivity?
    @State private var flashing = false
    @GestureState private var dragHeight: CGFloat = 0
    @AppStorage("devices.panelVisible") private var panelOpen = true
    @AppStorage("devices.panelHeight") private var height = 268.0
    @AppStorage("devices.showFrame") private var bezel = true
    @AppStorage("devices.feedback") private var showFeedback = true

    private var simulated: Bool { !device.physical }
    private var physical: Bool { device.physical }
    private var android: Bool { device.android }
    private var agent: Bool { frame?.agentThreadID.isEmpty == false }
    private var controls: Bool { isActive && frame?.controller == true && !agent && !pending && !failed }
    private var focus: Bool { immersive.wrappedValue && annotation == nil }
    private var target: SurfaceWindows.Target { .device(threadID, device.id) }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 670
            let open = wide ? panelOpen : compactOpen
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if !focus || hovering || agent {
                        header(wide, open)
                        Divider()
                    }
                    if let annotation {
                        MobileMarkup(capture: annotation, name: device.displayName,
                                     cancel: { self.annotation = nil },
                                     save: { captured = $0; exporting = true })
                        .id(annotation.id)
                    } else {
                        stage
                        if failed {
                            HStack {
                                Label("mobile.previewFailed", systemImage: "wifi.exclamationmark")
                                Button("mobile.refresh") { retry += 1 }
                            }.padding(6).font(.caption)
                        }
                        if (!focus || hovering) && image != nil { tools.padding(.top, 6).padding(.bottom, 14) }
                    }
                    if open && !wide && !focus && annotation == nil {
                        let upper = max(95, proxy.size.height * 0.53)
                        let base = min(upper, height)
                        VStack(spacing: 0) {
                            Divider()
                            Capsule().fill(.tertiary).frame(width: 35, height: 4)
                                .frame(maxWidth: .infinity).frame(height: 14).contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .updating($dragHeight) { value, state, _ in state = -value.translation.height }
                                    .onEnded { height = min(upper, max(95, base - $0.translation.height)) })
                            panel
                        }
                        .frame(height: min(upper, max(95, base + dragHeight)))
                        .background(.background).transition(.move(edge: .bottom))
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary.opacity(0.24))
                if wide && open && !focus && annotation == nil {
                    Divider()
                    panel.frame(width: 282).padding(.top, 12).padding(.bottom, 8).transition(.move(edge: .trailing))
                }
            }
            .onContinuousHover { phase in
                if case let .active(p) = phase { hovering = p.y < 52 || p.y > proxy.size.height - 63 }
                else { hovering = false }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: open)
            .clipped()
            .background(VeilTheme.background)
        }
        .task(id: "\(isActive)-\(retry)") {
            guard isActive else { return }
            failed = false
            if device.kind == .emulator { await refreshPorts() }
            while !Task.isCancelled {
                let next: VPMobileFrame? = try? await host.request(.mobilePreview, VPMobileWatch.with {
                    $0.id = device.id; $0.viewer = viewer
                })
                guard !Task.isCancelled else { break }
                guard let next, next.width > 0, next.height > 0, let bitmap = NSImage(data: next.png) else {
                    failed = true
                    refresh?()
                    break
                }
                if let event = next.recent.first, event.agent, let prior = frame, prior.recent.first != event,
                   showFeedback, annotation == nil { feedback = event }
                if frame?.width != next.width || frame?.height != next.height { reset() }
                image = bitmap
                frame = next
                mapped = Set(next.mappedPorts)
                do { try await Task.sleep(for: .milliseconds(450)) } catch { break }
            }
        }
        .task(id: feedback?.timestampMs) {
            guard feedback != nil else { return }
            do { try await Task.sleep(for: .milliseconds(850)); feedback = nil } catch {}
        }
        .onDisappear { release() }
        .confirmationDialog("mobile.grant", isPresented: $confirmingGrant) {
            Button("mobile.grant") { control(.grant, argument: physical ? "physical_confirmed" : "") }
        } message: { Text(physical ? "mobile.physical.grant_warning" : "mobile.consent") }
        .onChange(of: isActive) { _, active in if !active { release() } }
        .dropDestination(for: URL.self) { urls, _ in
            guard controls, annotation == nil, urls.count == 1, let file = urls.first, file.isFileURL else { return false }
            proposed = file
            return true
        }
        .confirmationDialog("mobile.import", isPresented: Binding(get: { proposed != nil }, set: { if !$0 { proposed = nil } }),
                            presenting: proposed) { url in
            let ext = url.pathExtension.lowercased()
            if (android ? ["apk"] : physical ? ["app", "ipa"] : ["app"]).contains(ext) {
                Button("mobile.install") { send(.install, argument: url.path) }
            } else if device.kind != .ios && ["jpg","jpeg","heic","png","mov","mp4"].contains(ext) {
                Button("mobile.media") { send(.media, argument: url.path) }
            } else { Text("mobile.unavailable") }
        } message: { url in Text(verbatim: url.path) }
        .sheet(isPresented: Binding(get: { setting != nil }, set: { if !$0 { setting = nil } })) {
            SimulatorTools(device: device, canSend: controls, initial: setting ?? .fontSize) { input in
                send(input.operation, argument: input.argument, touch: input)
            }
        }
        .fileExporter(isPresented: $exporting, document: MobileScreenshot(png: captured),
                      contentType: .png, defaultFilename: device.displayName) { outcome in
            captured = Data()
            if case .failure = outcome { host.presentedError = VPVeilError(code: VPErrorCode.mobileActionFailed) }
        }
    }

    private var status: LocalizedStringKey {
        if failed { return "devices.paused" }
        if agent { return "mobile.agent" }
        if !android { return "devices.preview" }
        return frame?.controller == true ? "mobile.control" : "mobile.watch"
    }

    private func header(_ wide: Bool, _ open: Bool) -> some View {
        HStack(spacing: 3) {
            selector
            if frame != nil || failed {
                Button { history.toggle() } label: {
                    HStack(spacing: 4) {
                        Circle().fill(failed ? Color.orange : agent ? .purple : .green).frame(width: 6, height: 6)
                        Text(status).lineLimit(1)
                    }.font(.caption).foregroundStyle(.secondary).padding(4)
                }.buttonStyle(.plain).popover(isPresented: $history) {
                    ScrollView { recentView(showAgent: true) }.padding().frame(width: 288, height: 260)
                }
                if agent || (failed && (device.owned || physical)) {
                    Button("mobile.takeover") { control(.takeover) }
                        .buttonStyle(.borderedProminent).controlSize(.small).disabled(pending)
                }
            }
            Spacer(minLength: 0)
            if annotation == nil {
                if selector == nil {
                    ChromeButton("pin", help: "devices.pin", active: pinned) {
                        pinned.toggle()
                        window.surfaceWindows.pin(target, pinned)
                    }
                    ChromeButton("sidebar.right", help: "surface.window.dock") { window.surfaceWindows.close(target) }
                } else if !focus {
                    ChromeButton("rectangle.portrait.and.arrow.right", help: "surface.window.detach") {
                        window.surfaceWindows.device(device, threadID: threadID, host: host, owner: window)
                    }.accessibilityIdentifier("device.detach")
                }
                if !focus {
                    ChromeButton("slider.horizontal.3", help: "devices.controls", active: open) {
                        if wide { panelOpen.toggle() } else { compactOpen.toggle() }
                    }
                }
                if selector != nil && window.isInspectorExpanded(for: threadID) {
                    ChromeButton(focus ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                 help: "devices.focus", active: focus) { immersive.wrappedValue.toggle() }
                }
            }
        }
        .padding(.horizontal, 8).frame(height: 42).background(.background)
    }

    @ViewBuilder private var stage: some View {
        if let image, let frame {
            MobileStage(image: image, frame: frame, device: device, bezel: bezel,
                        enabled: controls && android, feedback: showFeedback ? feedback : nil,
                        zoom: $zoom, pan: $pan) { touch in
                guard self.frame?.frameID == touch.frameID else { return }
                send(touch.operation, touch: touch)
            }
            .opacity(failed ? 0.48 : 1)
            .overlay { if flashing { RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 3) } }
            .overlay(alignment: .bottom) {
                if let feedback, showFeedback { Text(feedback.title).font(.caption).padding(6).background(.regularMaterial, in: Capsule()) }
            }
            .background {
                if focus {
                    Button("devices.focus") { immersive.wrappedValue = false }.keyboardShortcut(.cancelAction).hidden()
                }
            }
        } else if !failed {
            ProgressView("mobile.connecting").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("mobile.previewFailed", systemImage: "iphone.slash", description: Text("mobile.check"))
        }
    }

    private func reset() { zoom = 1; pan = .zero }

    private var tools: some View {
        HStack(spacing: 3) {
            if android {
                ChromeButton("chevron.left", help: "mobile.back") { send(.back) }.disabled(!controls)
                ChromeButton("circle", help: "mobile.home") { send(.home) }.disabled(!controls)
                ChromeButton("square", help: "mobile.recents") { send(.recents) }.disabled(!controls)
                Divider().frame(height: 14)
            }
            ChromeButton("camera", help: "mobile.save") {
                if let frame {
                    captured = frame.png; exporting = true
                    if !reduceMotion {
                        flashing = true
                        Task { try? await Task.sleep(for: .milliseconds(160)); flashing = false }
                    }
                }
            }
            ChromeButton("pencil.tip", help: "capture.title") {
                if let frame { annotation = SurfaceCapture(threadID: threadID, png: frame.png) }
            }
            if simulated {
                Menu {
                    Button("mobile.light") { send(.appearanceLight) }
                    Button("mobile.dark") { send(.appearanceDark) }
                } label: { Image(systemName: "circle.lefthalf.filled") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(!controls)
                .help("devices.appearance")
            }
            if device.kind == .emulator {
                ChromeButton("rotate.right", help: "sim.rotation") { setting = .rotation }.disabled(!controls)
            }
            Menu {
                Button("devices.zoom") { zoom = min(5, zoom * 1.25) }
                Button("devices.fit") { reset() }.keyboardShortcut("0", modifiers: .command)
                Toggle("devices.bezel", isOn: $bezel)
                if let stop, device.owned {
                    Divider()
                    Button("mobile.stop", role: .destructive, action: stop).disabled(!controls)
                }
            } label: { Image(systemName: "ellipsis").frame(width: 22) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("devices.more")
        }.padding(.horizontal, 10).frame(height: 38)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(.secondary.opacity(0.22))).shadow(color: .black.opacity(0.08), radius: 3, y: 2)
    }

    @State private var fontSizeArg = "normal"
    @State private var rotationArg = "free"
    @State private var networkArg = "wifiOn"
    @State private var coords = ""
    @State private var commandFailed = false
    @State var expandRecent = false

    private var panel: some View {
        VStack(spacing: 8) {
            Picker("devices.controls", selection: $tab) {
                Text("devices.controls").tag(0)
                Text("devices.apps").tag(1)
                Text("devices.debug").tag(2)
            }.labelsHidden().pickerStyle(.segmented)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if tab == 0 { controlSection }
                    if tab == 1 { apps.disabled(!controls) }
                    if tab == 2 { debugTools.disabled(!controls) }
                    if commandFailed {
                        Label("devices.actionFailed", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Divider()
                    Text("devices.deviceInfo").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(verbatim: device.displayName).font(.callout).fontWeight(.medium)
                    HStack {
                        Text("mobile.lowRate")
                        if let frame { Text(verbatim: "\(frame.width) × \(frame.height)").monospacedDigit() }
                    }.font(.caption).foregroundStyle(.secondary)
                    if !device.version.isEmpty { Text(verbatim: device.version).font(.caption).foregroundStyle(.secondary) }
                    if device.owned { Text("mobile.resources.auto_stop").font(.caption).foregroundStyle(.secondary) }
                }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            }
        }.padding(.horizontal, 12).controlSize(.small)
        .background(VeilTheme.background)
    }

    @ViewBuilder private var controlSection: some View {
        if agent {
            agentInfo
        } else if device.owned || physical {
            Button("mobile.grant") { confirmingGrant = true }.disabled(!controls)
        }
        if !android {
            Label("mobile.noTouch", systemImage: "hand.raised.slash").font(.caption).foregroundStyle(.secondary)
            Text("devices.previewHint").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if simulated {
            settingRow("devices.appearance") {
                HStack(spacing: 6) {
                    Button("mobile.light") { send(.appearanceLight) }
                    Button("mobile.dark") { send(.appearanceDark) }
                }.buttonStyle(.bordered).disabled(!controls)
            }
            settingRow("sim.size") {
                Picker("sim.size", selection: $fontSizeArg) {
                    Text("sim.small").tag("small")
                    Text("sim.normal").tag("normal")
                    Text("sim.large").tag("large")
                    Text("sim.accessibility").tag("accessibility")
                }.labelsHidden().pickerStyle(.menu).frame(maxWidth: 128)
            }.disabled(!controls)
        }
        if android {
            settingRow("mobile.hardware_keys") {
                Menu {
                    Button("mobile.key.power") { send(.hardwareKey, argument: "power") }
                    Button("mobile.key.volume_up") { send(.hardwareKey, argument: "volumeUp") }
                    Button("mobile.key.volume_down") { send(.hardwareKey, argument: "volumeDown") }
                    Button("mobile.key.enter") { send(.hardwareKey, argument: "enter") }
                } label: { Image(systemName: "ellipsis.circle") }
                .labelsHidden().menuStyle(.borderlessButton).fixedSize().disabled(!controls)
            }
            if device.kind == .emulator {
                settingRow("sim.rotation") {
                    Picker("sim.rotation", selection: $rotationArg) {
                        Text("sim.auto").tag("free")
                        Text("0°").tag("0")
                        Text("90°").tag("1")
                        Text("180°").tag("2")
                        Text("270°").tag("3")
                    }.labelsHidden().pickerStyle(.menu).frame(maxWidth: 110)
                }.disabled(!controls)
                settingRow("sim.network") {
                    Picker("sim.network", selection: $networkArg) {
                        Text("sim.wifiOn").tag("wifiOn")
                        Text("sim.wifiOff").tag("wifiOff")
                        Text("sim.dataOn").tag("dataOn")
                        Text("sim.dataOff").tag("dataOff")
                    }.labelsHidden().pickerStyle(.menu).frame(maxWidth: 128)
                }.disabled(!controls)
            }
        }
        Divider()
        Toggle("devices.feedback", isOn: $showFeedback).toggleStyle(.switch)
        VStack(alignment: .leading, spacing: 4) {
            Button { expandRecent.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: expandRecent ? "chevron.down" : "chevron.right").font(.caption2)
                    Text("devices.recent")
                    Spacer()
                    if let frame, !frame.recent.isEmpty { Text(frame.recent.count, format: .number).foregroundStyle(.secondary) }
                }.font(.callout).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expandRecent { recentView(showAgent: false) }
        }
    }

    private func settingRow<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 6)
            content()
        }
    }

    @ViewBuilder private var agentInfo: some View {
        if let frame, !frame.agentThreadID.isEmpty {
            Label {
                Text(verbatim: host.shell.threads[frame.agentThreadID].map(VeilLabels.title) ?? frame.agentThreadID)
            } icon: { Image(systemName: "sparkles") }
            if frame.grantDeadlineMs > 0 {
                HStack {
                    Text("devices.remaining").foregroundStyle(.secondary)
                    Text(Date(timeIntervalSince1970: Double(frame.grantDeadlineMs) / 1000), style: .timer)
                }.font(.caption.monospacedDigit())
            }
        }
    }

    private func recentView(showAgent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showAgent { agentInfo }
            if let frame, !frame.recent.isEmpty {
                ForEach(Array(frame.recent.enumerated()), id: \.offset) { _, event in
                    HStack(spacing: 7) {
                        Text(Date(timeIntervalSince1970: Double(event.timestampMs) / 1000), format: .dateTime.hour().minute().second())
                            .foregroundStyle(.secondary).monospacedDigit()
                        Image(systemName: event.agent ? "sparkles" : "person")
                            .foregroundStyle(event.agent ? .purple : .secondary)
                        Text(event.title)
                    }.font(.caption)
                }
            } else { Text("devices.noActivity").foregroundStyle(.secondary).font(.caption) }
        }.padding(.top, 5)
    }

    private var apps: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("mobile.operation", selection: $operation) {
                if device.kind != .ios { Text("mobile.url").tag(VPMobileOperation.openURL) }
                Text("mobile.launch").tag(VPMobileOperation.launch)
                if device.kind != .ios { Text("mobile.terminate").tag(VPMobileOperation.terminate) }
                if android { Text("mobile.text").tag(VPMobileOperation.text) }
                if device.kind == .simulator { Text("mobile.paste_clipboard").tag(VPMobileOperation.pasteText) }
            }.labelsHidden().onChange(of: operation) { _, _ in entry = "" }
            TextField(placeholder, text: $entry)
                .onSubmit { if !entry.isEmpty { send(operation, argument: entry) } }
            Button("mobile.send") { send(operation, argument: entry) }.disabled(entry.isEmpty)
            Divider()
            Button("mobile.file") { chooseFile() }
        }
    }

    @ViewBuilder private var debugTools: some View {
        if device.kind == .simulator {
            VStack(alignment: .leading, spacing: 6) {
                Text("sim.location").foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("sim.coords", text: $coords).textFieldStyle(.roundedBorder)
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .onSubmit { applyLocation() }
                    Button("devices.apply") { applyLocation() }
                        .fixedSize().disabled(coords.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            Button("sim.clear") { send(.clearLocation) }
            if device.owned {
                Divider()
                Button("sim.push") { setting = .testPush }
                Button("sim.privacy") { setting = .appPermission }
            }
        } else if device.kind == .emulator {
            HStack {
                Text("devices.portMapping").foregroundStyle(.secondary)
                Spacer()
                Button("mobile.findPorts") { Task { await refreshPorts() } }.controlSize(.small)
            }
            ForEach(mapped.sorted(), id: \.self) { port in
                let address = "localhost:\(port)"
                HStack(spacing: 8) {
                    Label { Text(verbatim: address).font(.caption.monospaced()) } icon: { Image(systemName: "link") }
                    Spacer()
                    Button { send(.reverseRemove, port: port) } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain).help(Text("mobile.unmap \(String(port))"))
                }
            }
            ForEach(ports.filter { !mapped.contains($0) }, id: \.self) { port in
                let address = "localhost:\(port)"
                Button { send(.reverse, port: port) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle").foregroundStyle(.secondary)
                        Text(verbatim: address).font(.caption.monospaced())
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(Text("mobile.map \(String(port))"))
            }
        } else {
            Text(verbatim: device.version).foregroundStyle(.secondary)
        }
    }

    private var placeholder: LocalizedStringKey {
        switch operation {
        case .text: "mobile.ascii"
        case .pasteText: "mobile.paste_clipboard.placeholder"
        case .launch, .terminate: "mobile.bundle"
        default: "mobile.http"
        }
    }

    private func applyLocation() {
        let value = coords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        send(.setLocation, argument: value)
    }

    private func send(_ op: VPMobileOperation, argument: String = "", port: UInt32 = 0, touch: VPMobileAction? = nil) {
        guard controls else { return }
        var input = touch ?? VPMobileAction()
        input.id = device.id
        input.viewer = viewer
        input.threadID = threadID
        input.frameID = frame?.frameID ?? input.frameID
        input.operation = op
        if !argument.isEmpty || touch == nil { input.argument = argument }
        if port != 0 { input.port = port }
        pending = true
        commandFailed = false
        Task {
            defer { pending = false }
            let result: VPEmpty? = await host.call(.mobileAction, input)
            if let result {
                _ = result
                if op == .text || op == .pasteText { entry = "" }
                if op == .reverse { mapped.insert(port) }
                if op == .reverseRemove { mapped.remove(port) }
                if op == .shutdown { refresh?() }
            } else {
                commandFailed = true
                try? await Task.sleep(for: .seconds(4))
                commandFailed = false
            }
        }
    }

    private func control(_ operation: VPMobileOperation, argument: String = "") {
        guard !pending, operation == .takeover || controls else { return }
        let input = VPMobileAction.with {
            $0.id = device.id
            $0.operation = operation
            $0.viewer = viewer
            $0.frameID = frame?.frameID ?? ""
            $0.threadID = threadID
            $0.argument = argument
        }
        pending = true
        Task {
            let _: VPEmpty? = await host.call(.mobileAction, input)
            pending = false
            retry += 1
        }
    }

    private func release() {
        frame = nil; image = nil; entry = ""
        let action = VPMobileAction.with { $0.id = device.id; $0.viewer = viewer; $0.operation = .release }
        Task { let _: VPEmpty? = try? await host.request(.mobileAction, action) }
    }

    private func refreshPorts() async {
        let result: VPLocalServiceList? = try? await host.request(.localServices, VPLocalServiceListRequest.with { $0.threadID = threadID })
        ports = Set(result?.services.map(\.port) ?? []).sorted()
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = device.kind == .simulator || device.kind == .ios
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if device.kind == .simulator {
            panel.allowedContentTypes = [.applicationBundle, .jpeg, .png, .heic, .mpeg4Movie, .quickTimeMovie]
        } else if device.kind == .ios {
            panel.allowedContentTypes = [.applicationBundle, UTType(filenameExtension: "ipa") ?? .data]
        } else {
            panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data, .jpeg, .png, .heic, .mpeg4Movie, .quickTimeMovie]
        }
        if panel.runModal() == .OK, let url = panel.url { proposed = url }
    }
}

private struct MobileScreenshot: FileDocument {
    static var readableContentTypes: [UTType] { [.png] }
    var png: Data
    init(png: Data) { self.png = png }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        png = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: png) }
}

extension VPMobileActivity {
    var title: LocalizedStringKey {
        switch operation {
        case .tap: "mobile.tap"
        case .swipe: "mobile.swipe"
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
        case .pasteText: "mobile.paste_clipboard"
        case .text: "mobile.text"
        case .boot: "mobile.start"
        case .shutdown: "mobile.stop"
        default: "mobile.operation"
        }
    }
}

