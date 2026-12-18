import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

/// All pairing and revoke controls stay on the local Mac UI.
struct SettingsPhoneAccessSection: View {
    @Environment(HostStore.self) private var host
    @State private var status: VPMobileRemoteStatusResponse?
    @State private var editingRelay = false
    @State private var savingRelay = false
    @State private var canSend = false
    @State private var expired = false
    @State private var inviteAllowsSending = false
    @State private var invite: String?
    @State private var qrImage: NSImage?
    @State private var copiedGeneration: Int?
    @State private var inviteDeadline: ContinuousClock.Instant?
    @State private var runningAction = false
    @State private var statusRevision = 0
    @State private var statusFailed = false
    @State private var actionFailure: LocalizedStringKey?
    @State private var detailsTarget: VPMobileRemoteDevice?
    @State private var mediaTarget: VPMobileRemoteDevice?
    @State private var manageTarget: VPMobileRemoteDevice?
    @State private var revokeTarget: VPMobileRemoteDevice?
    @State private var updatingDevice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if let status, host.isConnected, status.sidecarAvailable, status.hasPending {
                approval(status.pending)
            } else if let invite, host.isConnected, status?.sidecarAvailable == true {
                invitation(invite)
            } else {
                setup
            }

            if let message = actionFailure ?? (host.isConnected && statusFailed ? LocalizedStringKey("phone_access.failed") : nil) {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if host.isConnected, let status {
                PhoneRelaySettings(status: status, editing: $editingRelay) { address, code in
                    savingRelay = true
                    defer { savingRelay = false }
                    actionFailure = nil
                    let _: VPEmpty = try await host.request(.mobileRemoteConfigure, VPMobileRemoteConfigureRequest.with {
                        $0.relayURL = address
                        $0.enrollmentCode = code
                    })
                    statusRevision += 1
                    await refresh()
                }
                .disabled(runningAction)
            }
            if host.isConnected, let status, status.sidecarAvailable {
                if status.devices.isEmpty && !status.running && !status.hasPending && invite == nil {
                    instructions
                } else {
                    devices(status)
                }
            }
        }
        .foregroundStyle(VeilTheme.primaryText)
        .confirmationDialog("phone_access.details_confirm", isPresented: Binding(
            get: { detailsTarget != nil }, set: { if !$0 { detailsTarget = nil } }
        ), titleVisibility: .visible, presenting: detailsTarget) { device in
            Button("phone_access.details", role: .destructive) {
                Task { await changeDetails(device.endpointID, enabled: true) }
            }
        } message: { device in
            Text(verbatim: device.deviceName + "\n" + String(localized: "phone_access.details_warning"))
        }
        .confirmationDialog("phone_access.media_confirm", isPresented: Binding(
            get: { mediaTarget != nil }, set: { if !$0 { mediaTarget = nil } }
        ), titleVisibility: .visible, presenting: mediaTarget) { device in
            Button("phone_access.media", role: .destructive) {
                Task { await changeDetails(device.endpointID, media: true, enabled: true) }
            }
        } message: { device in
            Text(verbatim: device.deviceName + "\n" + String(localized: "phone_access.media_warning"))
        }
        .confirmationDialog("phone_access.manage_confirm", isPresented: Binding(
            get: { manageTarget != nil }, set: { if !$0 { manageTarget = nil } }
        ), titleVisibility: .visible, presenting: manageTarget) { device in
            Button("phone_access.level_manage", role: .destructive) {
                Task { await changeAccess(device.endpointID, to: .manage) }
            }
        } message: { device in
            Text(verbatim: device.deviceName + "\n" + String(localized: "phone_access.all_manage"))
        }
        .confirmationDialog("phone_access.revoke_confirm", isPresented: Binding(
            get: { revokeTarget != nil }, set: { if !$0 { revokeTarget = nil } }
        ), presenting: revokeTarget) { device in
            Button("phone_access.revoke", role: .destructive) { Task { await revoke(device.endpointID) } }
        } message: { device in
            Text(verbatim: device.deviceName)
        }
        .onDisappear { clearInvite() }
        .task(id: host.isConnected) {
            status = nil
            actionFailure = nil
            canSend = false
            expired = false
            clearInvite()
            guard host.isConnected else { return }
            while !Task.isCancelled {
                if !runningAction { await refresh() }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private var setup: some View {
        VStack(spacing: 0) {
            if status?.devices.isEmpty != false {
                VStack(spacing: 9) {
                    Image("PhonePairing")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 204, height: 136)
                        .shadow(color: VeilTheme.accent.opacity(0.12), radius: 14, y: 7)
                        .accessibilityHidden(true)
                        .padding(.bottom, 8)
                    Text("phone_access.connect")
                        .font(.system(size: 21, weight: .semibold))
                    Text("phone_access.access")
                        .font(.system(size: 13))
                        .foregroundStyle(VeilTheme.composerSecondaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 420)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 28)
                .frame(maxWidth: .infinity)
                .background {
                    ZStack {
                        RadialGradient(colors: [VeilTheme.badge.opacity(0.17), .clear],
                                       center: .init(x: 0.5, y: 0.32), startRadius: 0, endRadius: 320)
                        ForEach([250, 360, 480], id: \.self) { diameter in
                            Circle()
                                .stroke(VeilTheme.link.opacity(0.09), lineWidth: 1)
                                .frame(width: CGFloat(diameter), height: CGFloat(diameter))
                        }
                        .offset(y: -36)
                    }
                    .mask(LinearGradient(colors: [.white, .white, .clear], startPoint: .top, endPoint: .bottom))
                }
                .clipped()
            } else {
                HStack(spacing: 16) {
                    Image("PhonePairing").resizable().scaledToFit().frame(width: 94).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("phone_access.add").font(.headline)
                        Text("phone_access.access").font(.callout).foregroundStyle(VeilTheme.composerSecondaryText)
                    }
                    Spacer(minLength: 0)
                }
                .padding(20)
            }

            if host.isConnected {
                if let status, status.sidecarAvailable {
                    Divider()
                    HStack(spacing: 16) {
                        Toggle(isOn: $canSend) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("phone_access.allow_sending").font(.system(size: 13, weight: .medium))
                                Text(canSend ? "phone_access.sending" : "phone_access.readonly")
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.composerSecondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        Spacer(minLength: 0)
                        Button { Task { await begin() } } label: {
                            HStack(spacing: 7) {
                                if runningAction {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "qrcode")
                                }
                                Text("phone_access.invite")
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(PrimaryCapsuleStyle())
                        .disabled(editingRelay || savingRelay)
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 18)
                    .disabled(runningAction)
                    if expired {
                        Label("phone_access.expired", systemImage: "clock")
                            .font(.callout).foregroundStyle(VeilTheme.secondaryText)
                            .padding(.bottom, 16)
                    }
                } else if status != nil {
                    Label("phone_access.component_unavailable", systemImage: "info.circle")
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.bottom, 22)
                } else if !statusFailed {
                    ProgressView().controlSize(.small).padding(.bottom, 22)
                }
            }
        }
        .background(VeilTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("phone_access.how")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            instruction("qrcode.viewfinder", "phone_access.step_scan")
            instruction("checkmark.shield", "phone_access.step_verify")
            instruction("iphone", "phone_access.manage")
        }
    }

    private func instruction(_ icon: String, _ title: LocalizedStringKey) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(VeilTheme.link)
                .frame(width: 32, height: 32)
                .background(VeilTheme.badge.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func countdown(to deadline: ContinuousClock.Instant) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let remaining = max(0, Int(ContinuousClock.now.duration(to: deadline).components.seconds))
            HStack(spacing: 8) {
                ZStack {
                    Circle().stroke(VeilTheme.border, lineWidth: 2)
                    Circle().trim(from: 0, to: min(1, CGFloat(remaining) / 295))
                        .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 14, height: 14)
                Text("phone_access.remaining")
                Text(verbatim: String(format: "%d:%02d", remaining / 60, remaining % 60))
                    .monospacedDigit()
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(remaining <= 30 ? VeilTheme.warning : VeilTheme.link)
            .accessibilityElement(children: .combine)
        }
    }

    private func invitation(_ code: String) -> some View {
        HStack(spacing: 24) {
            if let image = qrImage {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 244, height: 244)
                    .padding(10)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel(Text("phone_access.code"))
            }
            VStack(alignment: .leading, spacing: 14) {
                Text(qrImage == nil ? "phone_access.code" : "phone_access.scan_title")
                    .font(.title2.weight(.semibold))
                Text(qrImage == nil ? "phone_access.qr_unavailable" : "phone_access.scan")
                    .foregroundStyle(VeilTheme.composerSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if let route = try? MobilePairingWire.decodeInvite(code) {
                    let label: LocalizedStringKey = route.relay == nil ? "phone_access.direct" :
                        (route.addresses.isEmpty ? "phone_access.custom" : "phone_access.dual")
                    Label(label, systemImage: "network").font(.callout)
                }
                if let inviteDeadline { countdown(to: inviteDeadline) }
                Label(inviteAllowsSending ? "phone_access.all_create" : "phone_access.all_read", systemImage: "lock")
                    .font(.callout)
                Button { copyInvite(code) } label: {
                    Label(copiedGeneration == nil ? "phone_access.copy" : "phone_access.copied",
                          systemImage: copiedGeneration == nil ? "doc.on.doc" : "checkmark")
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    private func copyInvite(_ code: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(code, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        if pasteboard.writeObjects([item]) { copiedGeneration = pasteboard.changeCount }
    }

    private func approval(_ pending: VPMobileRemotePending) -> some View {
        let device = pending.device
        return VStack(spacing: 12) {
            Image(systemName: "iphone.badge.checkmark")
                .font(.system(size: 34))
                .foregroundStyle(VeilTheme.link)
                .accessibilityHidden(true)
            Text("phone_access.verify").font(.title2.weight(.semibold))
            Text(verbatim: device.deviceName).font(.headline)
            Text(verbatim: String(device.endpointID.prefix(10)))
                .font(.system(size: 24, weight: .medium, design: .monospaced))
                .tracking(2)
                .textSelection(.enabled)
            Text("phone_access.request").foregroundStyle(VeilTheme.composerSecondaryText)
            Text(scopeLabel(device)).font(.headline)
            HStack(spacing: 12) {
                Button("phone_access.deny") { Task { await decide(false, id: pending.approvalID) } }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("phone_access.approve") { Task { await decide(true, id: pending.approvalID) } }
                    .buttonStyle(PrimaryCapsuleStyle())
            }
            .disabled(runningAction)
            .padding(.top, 6)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    private func devices(_ status: VPMobileRemoteStatusResponse) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("phone_access.devices")
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if status.running {
                    Label("phone_access.listening", systemImage: "dot.radiowaves.left.and.right")
                        .foregroundStyle(VeilTheme.added)
                        .font(.caption)
                    Button("phone_access.stop") { Task { await stop() } }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(runningAction)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                if status.devices.isEmpty {
                    HStack(spacing: 16) {
                        Image(systemName: "iphone")
                            .font(.system(size: 26))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("phone_access.empty").font(.system(size: 13, weight: .medium))
                            Text("phone_access.manage").font(.callout).foregroundStyle(VeilTheme.composerSecondaryText)
                        }
                    }
                    .padding(20)
                }
                ForEach(status.devices, id: \.endpointID) { device in
                    if device.endpointID != status.devices.first?.endpointID { Divider() }
                    HStack(spacing: 14) {
                        Image(systemName: "iphone").font(.title).foregroundStyle(VeilTheme.link)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(verbatim: device.deviceName).font(.headline).lineLimit(1)
                                Text(device.threadID == MobilePairingWire.Grant.allThreads
                                     ? "phone_access.scope_all" : "phone_access.scope_one")
                                    .font(.caption)
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .fixedSize()
                            }
                            Text(verbatim: String(device.endpointID.prefix(10)))
                                .font(.callout.monospaced())
                                .foregroundStyle(VeilTheme.secondaryText)
                                .help("phone_access.fingerprint")
                            Toggle("phone_access.details", isOn: Binding(
                                get: { device.canViewDetails },
                                set: { enabled in
                                    if enabled { detailsTarget = device }
                                    else { Task { await changeDetails(device.endpointID, enabled: false) } }
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(runningAction || status.pending.device.endpointID == device.endpointID)
                            Toggle("phone_access.media", isOn: Binding(
                                get: { device.canViewMedia },
                                set: { enabled in
                                    if enabled { mediaTarget = device }
                                    else { Task { await changeDetails(device.endpointID, media: true, enabled: false) } }
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(runningAction || status.pending.device.endpointID == device.endpointID)
                        }
                        Spacer()
                        if updatingDevice == device.endpointID {
                            ProgressView().controlSize(.small)
                        }
                        accessPicker(device)
                            .disabled(runningAction || status.pending.device.endpointID == device.endpointID)
                        Button("phone_access.revoke") { revokeTarget = device }
                            .buttonStyle(SecondaryCapsuleStyle())
                            .disabled(runningAction)
                    }
                    .padding(18)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            if !status.devices.isEmpty {
                Text("phone_access.edit_hint")
                    .font(.callout).foregroundStyle(VeilTheme.composerSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func accessPicker(_ device: VPMobileRemoteDevice) -> some View {
        let all = device.threadID == MobilePairingWire.Grant.allThreads
        let current: VPMobileAccess = device.canManage ? .manage : device.canCreate ? .sendAndCreate : device.canSend ? .send : .readOnly
        return Picker("phone_access.permission", selection: Binding(
            get: { current },
            set: { access in
                guard access != current else { return }
                if access == .manage { manageTarget = device; return }
                Task { await changeAccess(device.endpointID, to: access) }
            }
        )) {
            Text("phone_access.level_read").tag(VPMobileAccess.readOnly)
            Text("phone_access.level_send").tag(VPMobileAccess.send)
            if all {
                Text("phone_access.level_create").tag(VPMobileAccess.sendAndCreate)
                Text("phone_access.level_manage").tag(VPMobileAccess.manage)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .help(Text(scopeLabel(device)))
    }

    private func changeDetails(_ endpoint: String, media: Bool = false, enabled: Bool) async {
        guard !runningAction else { return }
        updatingDevice = endpoint
        defer { updatingDevice = nil }
        await action(failure: "phone_access.change_failed") {
            let _: VPEmpty = try await host.request(.mobileRemoteSetAccess, VPMobileRemoteSetAccessRequest.with {
                $0.endpointID = endpoint
                if media { $0.allowMedia = enabled } else { $0.allowDetails = enabled }
            })
        }
    }

    private func changeAccess(_ endpoint: String, to access: VPMobileAccess) async {
        guard !runningAction else { return }
        updatingDevice = endpoint
        defer { updatingDevice = nil }
        await action(failure: "phone_access.change_failed") {
            let _: VPEmpty = try await host.request(.mobileRemoteSetAccess, VPMobileRemoteSetAccessRequest.with {
                $0.endpointID = endpoint
                $0.access = access
            })
        }
    }

    private func scopeLabel(_ device: VPMobileRemoteDevice) -> LocalizedStringKey {
        if device.threadID == MobilePairingWire.Grant.allThreads {
            if device.canManage { return "phone_access.all_manage" }
            if device.canCreate { return "phone_access.all_create" }
            return device.canSend ? "phone_access.all_send" : "phone_access.all_read"
        }
        return device.canSend ? "phone_access.grant_send" : "phone_access.grant_read"
    }

    private func clearInvite() {
        invite = nil
        qrImage = nil
        if let copiedGeneration, NSPasteboard.general.changeCount == copiedGeneration {
            NSPasteboard.general.clearContents()
        }
        copiedGeneration = nil
        inviteDeadline = nil
    }

    private func refresh() async {
        let revision = statusRevision
        let received = try? await host.request(.mobileRemoteStatus, VPEmpty())
        guard !Task.isCancelled, revision == statusRevision else { return }
        if let deadline = inviteDeadline, deadline <= .now {
            expired = true
            clearInvite()
        } else if received?.hasPending == true || received?.running != true {
            clearInvite()
        }
        statusFailed = received == nil
        status = received
    }

    private func begin() async {
        await action {
            let allowSending = canSend
            let response = try await host.request(.mobileRemoteBegin, VPMobileRemoteBeginRequest.with {
                $0.threadID = MobilePairingWire.Grant.allThreads
                $0.allowSending = allowSending
            })
            inviteAllowsSending = allowSending
            canSend = false
            expired = false
            qrImage = PhoneInviteQR.render(response.invite)
            invite = response.invite
            // Keep the QR visible for no longer than the five-minute host window.
            inviteDeadline = .now + .seconds(295)
        }
    }

    private func decide(_ allow: Bool, id: String) async {
        guard status?.pending.approvalID == id else { return }
        await action {
            let _: VPEmpty = try await host.request(.mobileRemoteDecide, VPMobileRemoteDecideRequest.with {
                $0.approvalID = id
                $0.allow = allow
            })
            clearInvite()
        }
    }

    private func revoke(_ endpoint: String) async {
        await action {
            let _: VPEmpty = try await host.request(.mobileRemoteRevoke, VPMobileRemoteRevokeRequest.with { $0.endpointID = endpoint })
        }
    }

    private func stop() async {
        await action {
            let _: VPEmpty = try await host.request(.mobileRemoteStop, VPEmpty())
            clearInvite()
        }
    }

    private func action(failure: LocalizedStringKey = "phone_access.failed", _ run: () async throws -> Void) async {
        guard !runningAction else { return }
        statusRevision += 1
        runningAction = true
        actionFailure = nil
        defer { runningAction = false }
        do { try await run() } catch {
            actionFailure = PhoneRelaySettings.message(for: error, fallback: failure)
        }
        await refresh()
    }
}
