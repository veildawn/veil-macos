import AppKit
import SwiftUI
import VeilProtocol
import VeilUI
import UniformTypeIdentifiers

/// One subscription per visible viewer. Preview and input
/// ownership are independent: never infer touch capability from the lease.
struct MobileViewer: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let threadID: String
    let device: VPMobileDevice
    let viewer: String
    let isActive: Bool
    var selector: MobilePicker? = nil
    var immersive: Binding<Bool> = .constant(false)
    var stop: (() -> Void)? = nil
    var refresh: (() -> Void)? = nil
    @State var frame: VPMobileFrame?
    @State private var image: CGImage?
    @State private var usb: MobileUSBPreview?
    @State private var fallback = false
    private var hasDisplay: Bool { (frame?.contextID ?? 0) != 0 || image != nil || (usb?.pixels ?? .zero) != .zero }
    @State private var failed = false
    @State private var retry = 0
    @State private var pending = false
    @State private var transfer: VPMobileOperation?
    @State private var stageInputs = [VPMobileAction]()
    @State private var sendingInput = false
    @State private var confirmingGrant = false
    @State private var setting: SimulatorTools.Action?
    @State private var entry = ""
    @State private var operation: VPMobileOperation = .launch
    @State private var proposed: URL?
    @State private var unsupportedFile = false
    @State private var ports = [UInt32]()
    @State private var mapped = Set<UInt32>()
    @State private var exporting = false
    @State private var capturing = false
    @State private var document: MobileScreenshot?
    private var annotation: MobileMarkupDraft? { window.surfaceWindows.deviceMarkups[target] }
    @State var tab = 0
    @State private var history = false
    @State private var hovering = false
    @State private var compactOpen = false
    @State private var popoverOpen = false
    private var pinned: Bool { window.surfaceWindows.isPinned(target) }
    @State private var zoom: CGFloat = 1
    @State private var pan = CGSize.zero
    @State private var feedback: VPMobileActivity?
    @State private var flashing = false
    @GestureState private var dragHeight: CGFloat = 0
    @AppStorage("devices.panelVisible") private var panelOpen = false
    @AppStorage("devices.panelHeight") private var height = 276.0
    @AppStorage("devices.showFrame") private var bezel = true
    @AppStorage("devices.feedback") private var showFeedback = true
    @AppStorage("devices.livePreview") private var livePreview = true
    private var supportsLayer: Bool { device.kind == .ios || (device.kind == .simulator && MobilePreviewLayer.available) }

    private var simulated: Bool { !device.physical }
    private var physical: Bool { device.physical }
    private var android: Bool { device.android }
    private var nativeInput: Bool { device.kind == .simulator && frame?.simulatorInput == true }
    private var supportsTouch: Bool { android || nativeInput }
    private var grantOwner: String { frame?.agentThreadID ?? device.agentThreadID }
    private var hasGrant: Bool { !grantOwner.isEmpty }
    // Shell commands are evidence of activity only. They cannot grant access,
    // block manual input, or give the viewer a takeover action.
    private var commandStore: ThreadStore? {
        guard isActive, simulated, !failed, let store = host.cachedThreadStore(for: threadID),
              store.failed == nil, store.mobileCommandPhase != nil else { return nil }
        return store
    }
    private var commandPhase: MobilePresentation.CommandPhase? {
        guard !hasGrant || grantOwner == threadID, let store = commandStore,
              store.mobileCommandDeviceID == device.id else { return nil }
        return store.mobileCommandPhase
    }
    private var showsAgent: Bool { hasGrant || commandPhase != nil }
    private var acting: Bool { feedback != nil || commandPhase == .running }
    private var agentName: String? {
        guard showsAgent else { return nil }
        return host.mobileAgentName(for: hasGrant ? grantOwner : threadID)
    }
    private var controls: Bool { isActive && frame?.controller == true && !hasGrant && !pending && !failed
        && (transfer == nil || nativeInput) }
    private var canSend: Bool { controls && !sendingInput && transfer == nil }
    private var focus: Bool { immersive.wrappedValue && annotation == nil }
    private var target: SurfaceWindows.Target { .device(threadID, device.id) }

    var body: some View {
        GeometryReader { proxy in
            let layout = MobileWorkspace.Controls(size: proxy.size)
            let wide = layout == .sidebar
            let short = layout == .popover
            let open = wide ? panelOpen : short ? popoverOpen : compactOpen
            let drawer = open && !short && !focus && annotation == nil
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if !focus || showsAgent {
                        header(wide, short, open)
                        Divider()
                    }
                    if let annotation {
                        MobileMarkup(edit: annotation, cancel: { closeMarkup(annotation.id) }, save: { data in
                            document = MobileScreenshot(png: data, markupID: annotation.id)
                            exporting = true
                        })
                        .id(annotation.id)
                    } else {
                        stage
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                            .overlay(alignment: .top) {
                                if focus && hovering && !showsAgent { header(wide, short, open) }
                            }
                            .overlay(alignment: .bottom) {
                                if focus && hovering && hasDisplay { tools }
                            }
                        if !focus && hasDisplay {
                            Divider()
                            tools
                        }
                    }
                    if drawer && !wide { bottomPanel(height: proxy.size.height) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(VeilTheme.surface)
                if drawer && wide {
                    Divider()
                    panel.frame(width: 286).transition(.move(edge: .trailing))
                }
            }
            .onContinuousHover { phase in
                guard focus else { return }
                if case let .active(p) = phase { hovering = p.y < 62 || p.y > proxy.size.height - 56 }
                else { hovering = false }
            }
            .onChange(of: short) { _, value in if !value { popoverOpen = false } }
            .onChange(of: focus) { _, _ in hovering = false }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: drawer)
            .clipped()
            .background(VeilTheme.background)
        }
        .task(id: "\(device.id)-\(isActive)-\(retry)-\(supportsLayer && livePreview)-\(fallback)") {
            await watchDevice()
        }
        .task(id: commandStore?.mobilePresentation) {
            // A pinned viewer can stay open even when auto-follow is dismissed.
            guard let store = commandStore, store.mobileCommandDeviceID == nil,
                  let activity = store.mobilePresentation else { return }
            _ = await store.resolveMobileDevice(activity)
        }
        .task(id: usb?.id) {
            guard let usb else { return }
            await usb.run()
            guard !Task.isCancelled, self.usb === usb else { return }
            self.usb = nil
            fallback = true
        }
        .onChange(of: livePreview) { fallback = false }
        .task(id: feedback?.timestampMs) {
            guard let event = feedback else { return }
            let elapsed = max(0, Int64(Date().timeIntervalSince1970 * 1000) - event.timestampMs)
            let visible = max(850, Int64(min(3000, event.durationMs)) - elapsed + 350)
            do { try await Task.sleep(for: .milliseconds(visible)); feedback = nil } catch {}
        }
        .onDisappear { release() }
        .confirmationDialog("mobile.grant", isPresented: $confirmingGrant) {
            Button("mobile.grant") { control(.grant, argument: physical ? "physical_confirmed" : "") }
        } message: { Text(physical ? "mobile.physical.grant_warning" : "mobile.consent") }
        .onChange(of: isActive) { _, active in if !active { release() } }
        .dropDestination(for: URL.self) { urls, _ in propose(urls) }
        .alert("devices.unsupportedFile", isPresented: $unsupportedFile) {} message: {
            Text(importFormats)
        }
        .confirmationDialog("mobile.import", isPresented: Binding(get: { proposed != nil }, set: { if !$0 { proposed = nil } }),
                            presenting: proposed) { url in
            if let action = VPMobileArguments.fileOperation(for: device.kind, extension: url.pathExtension) {
                Button(action == .install ? "mobile.install" : "mobile.media") { send(action, argument: url.path) }
            }
        } message: { url in Text(verbatim: HiddenControlVisuals.visualize(url.path)) }
        .sheet(item: $setting) { action in
            SimulatorTools(device: device, canSend: canSend, action: action) { input in
                send(input.operation, argument: input.argument, touch: input)
            }
        }
        .fileExporter(isPresented: $exporting, document: document,
                      contentTypes: [.png], defaultFilename: device.displayName) { result in
            switch result {
            case .success:
                if let id = document?.markupID { closeMarkup(id) }
            case .failure:
                host.presentedError = VPVeilError(code: VPErrorCode.mobileActionFailed)
            }
            document = nil
        } onCancellation: {
            document = nil
        }
    }

    private func watchDevice() async {
        guard isActive else { return }
        let revision = retry
        usb = nil
        failed = false
        if device.kind == .emulator { await refreshPorts() }
        let decoder = MobilePreviewDecoder()
        var failures = 0
        while !Task.isCancelled, retry == revision {
            if let client = host.surfaceClient {
                let subscription = client.subscribe(.mobileWatch, VPMobileWatch.with {
                    $0.id = device.id
                    $0.viewer = viewer
                    $0.layer = supportsLayer && livePreview && !fallback
                })
                defer { client.cancel(stream: subscription.sid) }
                do {
                    for try await item in subscription.items {
                        guard !Task.isCancelled, retry == revision else { return }
                        let next = try VPMobileFrame(serializedBytes: item.payload)
                        guard next.width > 0, next.height > 0 else { break }
                        if !next.usbScreenKeys.isEmpty {
                            guard device.kind == .ios, livePreview, !fallback else { break }
                            if usb == nil || frame?.usbScreenKeys != next.usbScreenKeys {
                                usb = MobileUSBPreview(keys: next.usbScreenKeys, viewer: viewer)
                            }
                            present(next, bitmap: nil)
                            continue
                        }
                        usb = nil
                        let bitmap = next.contextID == 0 ? await decoder.decode(next.png) : nil
                        guard !Task.isCancelled, retry == revision else { return }
                        guard next.contextID != 0 || bitmap != nil else { break }
                        failures = 0
                        present(next, bitmap: bitmap)
                    }
                } catch {
                    // A lost subscription revokes local input before reconnecting.
                }
            }
            guard !Task.isCancelled, retry == revision else { return }
            usb = nil
            if let frame { suspendInput(owner: frame.agentThreadID) }
            // A booted simulator can appear before its display becomes available.
            guard simulated, failures < (hasDisplay ? 2 : 8) else { break }
            failures += 1
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
        guard !Task.isCancelled, retry == revision else { return }
        failed = true
        refresh?()
        // Keep the takeover button up to date while the display is unavailable.
        while !Task.isCancelled, retry == revision {
            let list: VPMobileInventory? = try? await host.request(.mobileList, VPEmpty())
            guard !Task.isCancelled, retry == revision else { return }
            if let list { suspendInput(owner: list.devices.first { $0.id == device.id }?.agentThreadID ?? "") }
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
        }
    }

    private func present(_ next: VPMobileFrame, bitmap: CGImage?) {
        if next.agentThreadID.isEmpty || next.recent.first?.agent != true {
            feedback = nil
        } else if let event = next.recent.first, frame?.recent.first != event,
                  event.timestampMs > Int64(Date().timeIntervalSince1970 * 1000) - 3000,
                  annotation == nil { feedback = event }
        if frame?.width != next.width || frame?.height != next.height { reset() }
        if frame?.frameID != next.frameID { stageInputs.removeAll() }
        if !next.agentThreadID.isEmpty {
            confirmingGrant = false
            setting = nil
            proposed = nil
        }
        if device.kind == .simulator && operation == .text && !next.simulatorInput { operation = .pasteText }
        if bitmap != nil || image != nil { image = bitmap }
        frame = next
        if mapped != Set(next.mappedPorts) { mapped = Set(next.mappedPorts) }
    }

    private func bottomPanel(height available: CGFloat) -> some View {
        func clamp(_ value: CGFloat) -> CGFloat { MobileWorkspace.Controls.height(value, available: available) }
        let base = clamp(height)
        return VStack(spacing: 0) {
            Divider()
            Capsule().fill(.tertiary).frame(width: 32, height: 4)
                .frame(maxWidth: .infinity).frame(height: 14).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($dragHeight) { value, state, _ in state = -value.translation.height }
                    .onEnded { height = clamp(base - $0.translation.height) })
                .accessibilityLabel(Text("devices.resize"))
                .accessibilityAdjustableAction { adjustment in
                    height = clamp(base + (adjustment == .increment ? 30 : -30))
                }
            panel
        }
        .frame(height: clamp(base + dragHeight))
        .background(VeilTheme.background).transition(.move(edge: .bottom))
    }

    private var status: LocalizedStringKey {
        if let agentName {
            if hasGrant && !acting { return "browser.controlled_by \(agentName)" }
            if !hasGrant, case .recent = commandPhase { return "mobile.agentRecent \(agentName)" }
            return "mobile.agentOperating \(agentName)"
        }
        if failed { return "devices.paused" }
        if let transfer { return transfer == .media ? "devices.importing" : "devices.installing" }
        if !hasDisplay { return "mobile.connecting" }
        if !supportsTouch { return "devices.preview" }
        return frame?.controller == true ? "mobile.control" : "mobile.watch"
    }

    private func header(_ wide: Bool, _ short: Bool, _ open: Bool) -> some View {
        HStack(spacing: 4) {
            MobileIdentity(device: device, picker: selector, status: status,
                           color: failed ? .orange : showsAgent ? .accentColor : frame == nil ? .secondary : VeilTheme.added,
                           agentName: agentName, gesture: showFeedback ? feedback : nil, deadline: frame?.grantDeadlineMs ?? 0)
            Spacer(minLength: 0)
            if pending || transfer != nil { ProgressView().controlSize(.small) }
            if hasGrant {
                Button("mobile.takeover") { control(.takeover) }
                    .buttonStyle(.borderedProminent).controlSize(.regular)
                    .fixedSize().disabled(pending).accessibilityIdentifier("device.takeover")
                    .padding(.trailing, 4)
            } else if (device.owned || physical) && annotation == nil && !focus {
                Button { confirmingGrant = true } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("mobile.grant").font(.system(size: 12, weight: .medium)).fixedSize()
                        Image(systemName: "hand.raised").frame(width: 18)
                    }
                    .padding(.horizontal, 9).frame(height: 27)
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle()).help("mobile.grant")
                .accessibilityLabel(Text("mobile.grant")).accessibilityIdentifier("device.grant")
                .disabled(!canSend)
            }
            if annotation == nil {
                if selector == nil {
                    ChromeButton("pin", help: "devices.pin", active: pinned) {
                        window.surfaceWindows.pin(target, !pinned)
                    }.accessibilityIdentifier("device.pin")
                    ChromeButton("sidebar.right", help: "devices.dock") { window.surfaceWindows.close(target) }
                        .accessibilityIdentifier("device.dock")
                } else if !focus {
                    ChromeButton("pip", help: "surface.window.detach") {
                        window.surfaceWindows.device(device, threadID: threadID, host: host, owner: window)
                    }.accessibilityIdentifier("device.detach")
                }
                if !focus {
                    ChromeButton("slider.horizontal.3", help: "devices.controls", active: open) {
                        if wide { panelOpen.toggle() }
                        else if short { popoverOpen.toggle() }
                        else { compactOpen.toggle() }
                    }
                    .accessibilityIdentifier("device.controls")
                    .popover(isPresented: $popoverOpen) { panel.frame(width: 298, height: 324) }
                }
                if selector != nil && window.isInspectorExpanded(for: threadID) {
                    ChromeButton(focus ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                 help: focus ? "devices.exitFocus" : "devices.focus", active: focus) {
                        immersive.wrappedValue.toggle()
                    }.accessibilityIdentifier("device.focus")
                }
            }
        }
        .padding(.leading, 8).padding(.trailing, 10).frame(height: 54)
        .background(VeilTheme.background)
    }

    @ViewBuilder private var stage: some View {
        if hasDisplay, let frame {
            MobileStage(image: image, usb: usb, frame: frame, device: device, bezel: bezel,
                        enabled: controls && supportsTouch, feedback: showFeedback ? feedback : nil,
                        showsAgent: isActive && showsAgent && !failed, acting: acting,
                        zoom: $zoom, pan: $pan) { touch in
                guard self.frame?.frameID == touch.frameID else { return }
                if nativeInput { enqueueInput(touch) }
                else { send(touch.operation, touch: touch) }
            }
            .opacity(failed ? 0.26 : 1)
            .overlay { if flashing { RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 3) } }
            .overlay { if failed { previewError } }
            .background {
                if focus {
                    Button("devices.focus") { immersive.wrappedValue = false }.keyboardShortcut(.cancelAction).hidden()
                }
            }
        } else if !failed {
            ProgressView("mobile.connecting").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            previewError
        }
    }

    private var previewError: some View {
        VStack(spacing: 8) {
            Label("mobile.previewFailed", systemImage: "wifi.exclamationmark").font(.headline)
            Text("mobile.check").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("devices.retry") { fallback = false; retry += 1 }.accessibilityIdentifier("device.retry")
        }
        .padding(18)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 12))
        .padding(12)
    }

    private func reset() { zoom = 1; pan = .zero }

    private func closeMarkup(_ id: UUID) {
        guard annotation?.id == id else { return }
        window.surfaceWindows.deviceMarkups[target] = nil
    }

    private func screenshot(markup: Bool) {
        guard let frame, !capturing else { return }
        capturing = true
        Task {
            defer { capturing = false }
            var png = frame.png
            if png.isEmpty {
                let capture: VPMobileFrame? = await host.call(.mobilePreview, VPMobileWatch.with {
                    $0.id = device.id; $0.viewer = viewer
                })
                guard let capture, !capture.png.isEmpty, isActive, self.frame != nil else { return }
                png = capture.png
            }
            if markup {
                window.surfaceWindows.deviceMarkups[target] = MobileMarkupDraft(threadID: threadID, png: png)
            } else {
                document = MobileScreenshot(png: png)
                exporting = true
                if !reduceMotion {
                    flashing = true
                    try? await Task.sleep(for: .milliseconds(160))
                    flashing = false
                }
            }
        }
    }

    private var tools: some View {
        HStack(spacing: 4) {
            if supportsTouch {
                if android {
                    ChromeButton("chevron.left", help: "mobile.back") { send(.back) }.disabled(!canSend)
                        .accessibilityIdentifier("device.back")
                }
                ChromeButton("circle", help: "mobile.home") { send(.home) }.disabled(!canSend)
                    .accessibilityIdentifier("device.home")
                if android {
                    ChromeButton("square", help: "mobile.recents") { send(.recents) }.disabled(!canSend)
                        .accessibilityIdentifier("device.recents")
                }
                Divider().frame(height: 15).padding(.horizontal, 2)
            }
            ChromeButton("camera", help: "mobile.save") { screenshot(markup: false) }
                .disabled(capturing || failed).accessibilityIdentifier("device.save")
            ChromeButton("pencil.and.outline", help: "capture.title") { screenshot(markup: true) }
                .disabled(capturing || failed).accessibilityIdentifier("device.markup")
            Spacer(minLength: 0)
            Menu {
                Button("devices.fit") { reset() }
                ForEach([125, 150, 200, 300, 400, 500], id: \.self) { percent in
                    Button { zoom = Double(percent) / 100; pan = .zero } label: {
                        Text(verbatim: "\(percent)%")
                    }
                }
                Divider()
                Button("devices.zoom") { zoom = min(5, zoom * 1.25) }.disabled(zoom >= 5)
                Button("devices.zoomOut") { zoom = max(1, zoom / 1.25); if zoom == 1 { reset() } }.disabled(zoom <= 1)
            } label: {
                HStack(spacing: 4) {
                    if zoom == 1 { Text("devices.fitShort") }
                    else { Text(verbatim: "\(Int((zoom * 100).rounded()))%") }
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }.font(.system(size: 12, weight: .medium)).monospacedDigit().lineLimit(1)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("devices.zoom").accessibilityLabel(Text("devices.zoom")).accessibilityIdentifier("device.zoom")
            .padding(.horizontal, 5)
            Divider().frame(height: 15).padding(.horizontal, 2)
            ChromeButton("clock.arrow.circlepath", help: "devices.recent", active: history) { history.toggle() }
                .accessibilityIdentifier("device.history")
                .popover(isPresented: $history, arrowEdge: .top) { activityPanel }
            Menu {
                Toggle("devices.bezel", isOn: $bezel)
                Toggle("devices.feedback", isOn: $showFeedback)
                if supportsLayer {
                    Toggle("mobile.live", isOn: $livePreview).accessibilityIdentifier("device.livePreview")
                }
                if simulated {
                    Divider()
                    Button("mobile.light") { send(.appearanceLight) }.disabled(!canSend)
                    Button("mobile.dark") { send(.appearanceDark) }.disabled(!canSend)
                    if device.kind == .emulator {
                        Menu("sim.rotation") { rotations }.disabled(!canSend)
                    }
                }
                if let stop, device.owned {
                    Divider()
                    Button("mobile.stop", role: .destructive, action: stop).disabled(!canSend)
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium))
                    .frame(width: 26, height: 26)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("devices.more").accessibilityLabel(Text("devices.more")).accessibilityIdentifier("device.more")
        }
        .padding(.horizontal, 11).frame(height: 44)
        .foregroundStyle(VeilTheme.primaryText).background(VeilTheme.background)
    }

    @State private var coords = ""
    @State private var commandFailed = false

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("devices.controls", selection: $tab) {
                    Text("devices.settings").tag(0)
                    Text("devices.apps").tag(1)
                    if simulated { Text("devices.debug").tag(2) }
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.regular)
                .accessibilityIdentifier("device.tabs")
                Spacer(minLength: 0)
                ChromeButton("xmark", help: "devices.closeControls") {
                    popoverOpen = false; compactOpen = false; panelOpen = false
                }.accessibilityIdentifier("device.closeControls")
            }
            .padding(.leading, 14).padding(.trailing, 9).padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if commandFailed {
                        Label("devices.actionFailed", systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(VeilTheme.warning)
                    }
                    if tab == 0 { controlSection }
                    if tab == 1 { apps.disabled(!canSend) }
                    if tab == 2 && simulated { debugTools.disabled(!canSend) }
                }
                .font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 15).padding(.vertical, 13)
            }
        }
        .controlSize(.small).background(VeilTheme.background)
    }

    private var activityPanel: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("devices.recent").font(.headline)
                Spacer()
                if let frame {
                    Text(verbatim: "\(frame.width) × \(frame.height)")
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
            }
            if hasGrant { agentInfo }
            Divider()
            if let frame, !frame.recent.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(frame.recent.enumerated()), id: \.offset) { _, event in
                            HStack(spacing: 8) {
                                Text(Date(timeIntervalSince1970: Double(event.timestampMs) / 1000),
                                     format: .dateTime.hour().minute().second())
                                    .foregroundStyle(.secondary).monospacedDigit()
                                Text(event.title).lineLimit(1)
                                Spacer(minLength: 0)
                                Text(event.agent ? "devices.agentName" : "devices.you")
                                    .foregroundStyle(event.agent ? VeilTheme.link : VeilTheme.composerSecondaryText)
                            }
                        }
                    }
                }.frame(height: min(232, CGFloat(frame.recent.count * 26)))
            } else {
                Text("devices.noActivity").foregroundStyle(.secondary)
            }
        }
        .font(.callout).frame(width: 254, alignment: .leading).padding(16).background(VeilTheme.background)
    }

    @ViewBuilder private var rotations: some View {
        Button("sim.auto") { send(.rotation, argument: "free") }
        ForEach(0..<4) { i in
            Button { send(.rotation, argument: String(i)) } label: { Text(verbatim: "\(i * 90)°") }
        }
    }

    @ViewBuilder private var controlSection: some View {
        if hasGrant { agentInfo }
        if frame != nil && !supportsTouch {
            Label(device.kind == .simulator ? "mobile.hint.simulatorInput" : "mobile.noTouch", systemImage: "hand.raised.slash")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if simulated {
            settingRow("devices.appearance") {
                Button("devices.light") { send(.appearanceLight) }
                Button("devices.dark") { send(.appearanceDark) }
            }.disabled(!canSend)
            settingRow("sim.size") {
                Menu("devices.choose") {
                    Button("sim.small") { send(.fontSize, argument: "small") }
                    Button("sim.normal") { send(.fontSize, argument: "normal") }
                    Button("sim.large") { send(.fontSize, argument: "large") }
                    Button("sim.accessibility") { send(.fontSize, argument: "accessibility") }
                }.fixedSize().accessibilityIdentifier("device.fontSize")
            }.disabled(!canSend)
        }
        if android {
            settingRow("mobile.hardware_keys") {
                Menu("devices.choose") {
                    Button("mobile.key.power") { send(.hardwareKey, argument: "power") }
                    Button("mobile.key.volume_up") { send(.hardwareKey, argument: "volumeUp") }
                    Button("mobile.key.volume_down") { send(.hardwareKey, argument: "volumeDown") }
                    Button("mobile.key.enter") { send(.hardwareKey, argument: "enter") }
                }.fixedSize().accessibilityIdentifier("device.hardwareKey")
            }.disabled(!canSend)
            if device.kind == .emulator {
                settingRow("sim.rotation") {
                    Menu("devices.choose") { rotations }.fixedSize().accessibilityIdentifier("device.rotation")
                }.disabled(!canSend)
                settingRow("sim.network") {
                    Menu("devices.choose") {
                        Button("sim.wifiOn") { send(.network, argument: "wifiOn") }
                        Button("sim.wifiOff") { send(.network, argument: "wifiOff") }
                        Button("sim.dataOn") { send(.network, argument: "dataOn") }
                        Button("sim.dataOff") { send(.network, argument: "dataOff") }
                    }.fixedSize().accessibilityIdentifier("device.network")
                }.disabled(!canSend)
            }
        }
        Divider()
        settingRow("devices.bezel") {
            Toggle("devices.bezel", isOn: $bezel).toggleStyle(.switch).labelsHidden().accessibilityIdentifier("device.bezel")
        }
        settingRow("devices.feedback") {
            Toggle("devices.feedback", isOn: $showFeedback).toggleStyle(.switch).labelsHidden().accessibilityIdentifier("device.feedback")
        }
        Divider()
        HStack {
            if let usb {
                if usb.fps > 0 { Text("mobile.usbRate \(String(usb.fps))").monospacedDigit() }
                else { Text("mobile.live") }
                Spacer()
                Text(verbatim: "\(Int(usb.pixels.width)) × \(Int(usb.pixels.height))").monospacedDigit()
            } else {
                if (frame?.contextID ?? 0) != 0 { Text("mobile.live") }
                else { Text("mobile.lowRate") }
                Spacer()
                if let frame { Text(verbatim: "\(frame.width) × \(frame.height)").monospacedDigit() }
            }
        }.foregroundStyle(.secondary)
        if device.owned { Text("mobile.resources.auto_stop").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        else if simulated { Text("devices.unmanaged").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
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
                if let thread = host.shell.threads[frame.agentThreadID] {
                    Text(verbatim: VeilLabels.title(thread)).lineLimit(2)
                } else { Text("devices.otherThread") }
            } icon: { Image(systemName: "bubble.left") }
            if frame.grantDeadlineMs > 0 {
                HStack {
                    Text("devices.remaining").foregroundStyle(.secondary)
                    Text(Date(timeIntervalSince1970: Double(frame.grantDeadlineMs) / 1000), style: .timer)
                }.font(.callout.monospacedDigit())
            }
        }
    }

    private var apps: some View {
        VStack(alignment: .leading, spacing: 10) {
            if device.kind != .ios {
                Picker("mobile.operation", selection: $operation) {
                    Text("mobile.launch").tag(VPMobileOperation.launch)
                    Text("mobile.terminate").tag(VPMobileOperation.terminate)
                    Text("mobile.url").tag(VPMobileOperation.openURL)
                    if supportsTouch { Text("mobile.text").tag(VPMobileOperation.text) }
                    if device.kind == .simulator {
                        Text(nativeInput ? "mobile.paste" : "mobile.paste_clipboard").tag(VPMobileOperation.pasteText)
                    }
                }
                .onChange(of: operation) { _, _ in entry = "" }
                .accessibilityIdentifier("device.operation")
            } else {
                Text("mobile.launch").foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                TextField(placeholder, text: $entry)
                    .textFieldStyle(.roundedBorder).onSubmit(submitEntry)
                    .accessibilityIdentifier("device.argument")
                Button(submitLabel, action: submitEntry)
                    .fixedSize().disabled(entryIssue != nil)
                    .accessibilityIdentifier("device.submit")
            }
            if !entry.isEmpty, let issue = entryIssue {
                Text(issue).font(.callout).foregroundStyle(VeilTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else if nativeInput && operation == .text {
                Text("devices.typingHint").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Button(action: chooseFile) {
                Label(device.kind == .ios ? "devices.chooseApp" : "mobile.file", systemImage: "square.and.arrow.down")
            }.accessibilityIdentifier("device.import")
            Text(importFormats).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var submitLabel: LocalizedStringKey {
        switch operation {
        case .launch: "devices.launch"
        case .terminate: "devices.quit"
        case .openURL: "devices.open"
        case .pasteText: nativeInput ? "devices.paste" : "devices.copy"
        default: "devices.type"
        }
    }

    private var argument: String {
        operation == .text || operation == .pasteText ? entry : entry.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var entryIssue: LocalizedStringKey? {
        switch operation {
        case .launch, .terminate:
            return VPMobileArguments.validBundleID(argument) ? nil : "devices.invalidBundle"
        case .openURL:
            return VPMobileArguments.validURL(argument) ? nil : "devices.invalidURL"
        case .pasteText:
            return VPMobileArguments.validPaste(argument) ? nil : "devices.invalidPaste"
        default:
            return VPMobileArguments.validText(argument, android: android) ? nil :
                (android ? "devices.invalidAndroidText" : "devices.invalidText")
        }
    }

    private func submitEntry() {
        guard entryIssue == nil else { return }
        send(operation, argument: argument)
    }

    private var importFormats: LocalizedStringKey {
        if device.kind == .ios { return "devices.iosFiles" }
        return android ? "devices.androidFiles" : "devices.simFiles"
    }

    @discardableResult
    private func propose(_ urls: [URL]) -> Bool {
        guard canSend, annotation == nil else { return false }
        guard urls.count == 1, let url = urls.first, url.isFileURL,
              VPMobileArguments.fileOperation(for: device.kind, extension: url.pathExtension) != nil else {
            unsupportedFile = true
            return false
        }
        proposed = url
        return true
    }

    @ViewBuilder private var debugTools: some View {
        if device.kind == .simulator {
            VStack(alignment: .leading, spacing: 6) {
                Text("sim.location").foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("sim.coords", text: $coords).textFieldStyle(.roundedBorder)
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .onSubmit { applyLocation() }.accessibilityIdentifier("device.location")
                    Button("devices.apply") { applyLocation() }
                        .fixedSize().disabled(!validLocation).accessibilityIdentifier("device.applyLocation")
                }
                if !coords.isEmpty && !validLocation {
                    Text("sim.example").font(.callout).foregroundStyle(VeilTheme.warning)
                }
            }
            Button("sim.clear") { send(.clearLocation) }.accessibilityIdentifier("device.clearLocation")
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
            if ports.isEmpty && mapped.isEmpty {
                Text("devices.noPorts").foregroundStyle(.secondary)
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

    private var location: String { coords.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validLocation: Bool { VPMobileArguments.location(location) != nil }

    private func applyLocation() {
        guard validLocation else { return }
        send(.setLocation, argument: location)
    }

    /// Preserve rapid keystrokes and repeated taps in order. A change of
    /// ownership or display invalidates the whole queue, including repeats.
    private func enqueueInput(_ action: VPMobileAction) {
        guard controls, nativeInput, stageInputs.count < 64 else { return }
        guard transfer == nil || action.operation != .pasteText else { NSSound.beep(); return }
        var input = action
        input.id = device.id
        input.viewer = viewer
        input.threadID = threadID
        stageInputs.append(input)
        guard !sendingInput else { return }
        sendingInput = true
        Task {
            defer { sendingInput = false }
            while !stageInputs.isEmpty {
                let next = stageInputs.removeFirst()
                guard controls, nativeInput, next.frameID == frame?.frameID else {
                    stageInputs.removeAll()
                    return
                }
                let reply: VPEmpty? = await host.call(.mobileAction, next)
                if reply == nil { stageInputs.removeAll(); return }
            }
        }
    }

    private func send(_ op: VPMobileOperation, argument: String = "", port: UInt32 = 0, touch: VPMobileAction? = nil) {
        guard canSend else { return }
        var input = touch ?? VPMobileAction()
        input.id = device.id
        input.viewer = viewer
        input.threadID = threadID
        input.frameID = frame?.frameID ?? input.frameID
        input.operation = op
        if !argument.isEmpty || touch == nil { input.argument = argument }
        if port != 0 { input.port = port }
        let isTransfer = op == .install || op == .media
        if isTransfer { transfer = op } else { pending = true }
        commandFailed = false
        Task {
            let result: VPEmpty? = await host.call(.mobileAction, input)
            if isTransfer { transfer = nil } else { pending = false }
            if result != nil {
                if op == .text || op == .pasteText { entry = "" }
                if op == .clearLocation { coords = "" }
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
        guard !pending, operation == .takeover || canSend else { return }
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
            let result: VPEmpty? = await host.call(.mobileAction, input)
            pending = false
            if result != nil {
                suspendInput(owner: operation == .grant ? threadID : "")
                refresh?()
            }
            retry += 1
        }
    }

    // Only a fresh preview can enable input. Keep the last image for context,
    // but never send a touch with an old frame or show its previous grant.
    private func suspendInput(owner: String) {
        stageInputs.removeAll()
        feedback = nil
        var paused = frame ?? VPMobileFrame()
        paused.controller = false
        paused.frameID = ""
        if owner.isEmpty || owner != paused.agentThreadID { paused.grantDeadlineMs = 0 }
        paused.agentThreadID = owner
        frame = paused
    }

    private func release() {
        stageInputs.removeAll()
        usb = nil; fallback = false
        frame = nil; image = nil; feedback = nil; entry = ""
        let action = VPMobileAction.with { $0.id = device.id; $0.viewer = viewer; $0.operation = .release }
        Task { let _: VPEmpty? = try? await host.request(.mobileAction, action) }
    }

    private func refreshPorts() async {
        let result: VPLocalServiceList? = try? await host.request(.localServices, VPLocalServiceListRequest.with { $0.threadID = threadID })
        ports = Set(result?.services.map(\.port) ?? []).sorted()
    }

    private func chooseFile() {
        // The key window can be the composer, a popover, or a different chat.
        guard canSend, let owner = window.surfaceWindows.window(for: target) ?? window.nsWindow else { return }
        let panel = NSOpenPanel()
        panel.treatsFilePackagesAsDirectories = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = importTypes
        panel.beginSheetModal(for: owner) { result in
            if result == .OK { propose(panel.urls) }
        }
    }

    private var importTypes: [UTType] {
        if device.kind == .ios { return [.applicationBundle, UTType(filenameExtension: "ipa") ?? .data] }
        let app: UTType = android ? UTType(filenameExtension: "apk") ?? .data : .applicationBundle
        return [app, .jpeg, .png, .heic, .mpeg4Movie, .quickTimeMovie]
    }
}

private struct MobileScreenshot: FileDocument {
    static var readableContentTypes: [UTType] { [.png] }
    var png: Data
    var markupID: UUID?
    init(png: Data, markupID: UUID? = nil) { self.png = png; self.markupID = markupID }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        png = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: png) }
}
