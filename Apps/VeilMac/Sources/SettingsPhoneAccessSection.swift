import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

/// All pairing and revoke controls stay on the local Mac UI.
struct SettingsPhoneAccessSection: View {
    @Environment(HostStore.self) private var host
    @State private var status: VPMobileRemoteStatusResponse?
    @State private var threads: [VPThreadSummary] = []
    @State private var selected = ""
    @State private var canSend = false
    @State private var invite: String?
    @State private var qrImage: NSImage?
    @State private var copiedGeneration: Int?
    @State private var inviteDeadline: ContinuousClock.Instant?
    @State private var runningAction = false
    @State private var statusFailed = false
    @State private var actionFailed = false
    @State private var revokeTarget: VPMobileRemoteDevice?

    var body: some View {
        SettingsCard(title: "phone_access.title", subtitle: "phone_access.explain", scope: .host) {
            if !host.isConnected {
                Text(host.connection.statusKey)
            } else if let status, status.sidecarAvailable {
                VStack(alignment: .leading, spacing: 12) {
                    if status.running {
                        HStack {
                            Label("phone_access.listening", systemImage: "dot.radiowaves.left.and.right")
                            Spacer()
                            Button("phone_access.stop") { Task { await stop() } }
                                .buttonStyle(SecondaryCapsuleStyle())
                                .disabled(runningAction)
                        }
                    }
                    if let invite {
                        if let image = qrImage {
                            Image(nsImage: image)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 244, height: 244)
                                .padding(10)
                                .background(.white, in: RoundedRectangle(cornerRadius: 10))
                                .accessibilityLabel(Text("phone_access.code"))
                        }
                        Text(qrImage == nil ? "phone_access.qr_unavailable" : "phone_access.scan")
                            .font(.caption)
                            .foregroundStyle(VeilTheme.secondaryText)
                        Button(copiedGeneration == nil ? "phone_access.copy" : "phone_access.copied") {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            let item = NSPasteboardItem()
                            item.setString(invite, forType: .string)
                            item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
                            item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
                            if pasteboard.writeObjects([item]) { copiedGeneration = pasteboard.changeCount }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    } else if !status.hasPending {
                        Picker("phone_access.thread", selection: $selected) {
                            Text("phone_access.choose_thread").tag("")
                            ForEach(threads, id: \.id) { row in
                                Text(row.title.isEmpty ? String(localized: "phone_access.untitled") : row.title).tag(row.id)
                            }
                        }
                        .onChange(of: selected) { _, _ in canSend = false }
                        Toggle("phone_access.allow_sending", isOn: $canSend)
                            .toggleStyle(.switch)
                            .disabled(!selectedAllowsSending)
                        Button("phone_access.invite") { Task { await begin() } }
                            .buttonStyle(PrimaryCapsuleStyle())
                            .disabled(selected.isEmpty || runningAction)
                    }
                    if status.hasPending {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("phone_access.request")
                                .font(.headline)
                            Text(verbatim: status.pending.device.deviceName)
                            Text(verbatim: String(status.pending.device.endpointID.prefix(10)))
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                            Text(status.pending.device.canSend ? "phone_access.grant_send" : "phone_access.grant_read")
                                .font(.caption)
                            HStack {
                                Button("phone_access.deny") { Task { await decide(false) } }
                                    .buttonStyle(SecondaryCapsuleStyle())
                                Button("phone_access.approve") { Task { await decide(true) } }
                                    .buttonStyle(PrimaryCapsuleStyle())
                            }.disabled(runningAction)
                        }
                    }
                    if !status.devices.isEmpty {
                        Divider()
                        ForEach(status.devices, id: \.endpointID) { device in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: device.deviceName)
                                    Text(verbatim: String(device.endpointID.prefix(10)))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(VeilTheme.secondaryText)
                                }
                                Spacer()
                                Button("phone_access.revoke") { revokeTarget = device }
                                    .buttonStyle(SecondaryCapsuleStyle())
                                    .disabled(runningAction)
                            }
                        }
                    }
                }
            } else if status == nil && !statusFailed {
                ProgressView().controlSize(.small)
            } else if status != nil {
                Text("phone_access.component_unavailable")
                    .font(.caption)
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            if actionFailed || statusFailed {
                Text("phone_access.failed").font(.caption).foregroundStyle(VeilTheme.danger)
            }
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
            clearInvite()
            guard host.isConnected else { return }
            await loadThreads()
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private var selectedAllowsSending: Bool {
        threads.contains { $0.id == selected && $0.lifecycle == .active && $0.chatKind == .unspecified }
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

    private func loadThreads() async {
        if let list = try? await host.request(.threadList, VPThreadListRequest.with { $0.limit = 80 }) {
            threads = list.threads.filter { $0.lifecycle == .active || $0.lifecycle == .later }
        }
    }

    private func refresh() async {
        let received = try? await host.request(.mobileRemoteStatus, VPEmpty())
        if received?.hasPending == true || received?.running != true ||
            inviteDeadline.map({ $0 <= .now }) == true {
            clearInvite()
        }
        guard !Task.isCancelled else { return }
        statusFailed = received == nil
        status = received
    }

    private func begin() async {
        await action {
            let response = try await host.request(.mobileRemoteBegin, VPMobileRemoteBeginRequest.with {
                $0.threadID = selected
                $0.allowSending = canSend && selectedAllowsSending
            })
            qrImage = PhoneInviteQR.render(response.invite)
            invite = response.invite
            // Keep the QR visible for no longer than the five-minute host window.
            inviteDeadline = .now + .seconds(295)
        }
    }

    private func decide(_ allow: Bool) async {
        guard let status, status.hasPending else { return }
        let pending = status.pending.approvalID
        await action {
            let _: VPEmpty = try await host.request(.mobileRemoteDecide, VPMobileRemoteDecideRequest.with {
                $0.approvalID = pending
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

    private func action(_ run: () async throws -> Void) async {
        guard !runningAction else { return }
        runningAction = true
        actionFailed = false
        defer { runningAction = false }
        do { try await run() } catch { actionFailed = true }
        await refresh()
    }
}
