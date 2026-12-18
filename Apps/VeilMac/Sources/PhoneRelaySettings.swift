import SwiftUI
import VeilProtocol
import VeilUI

struct PhoneRelaySettings: View {
    let status: VPMobileRemoteStatusResponse
    @Binding var editing: Bool
    let save: (String, String) async throws -> Void

    @State private var code = ""
    @State private var saving = false
    @State private var failure: LocalizedStringKey?

    static func message(for error: Error, fallback: LocalizedStringKey) -> LocalizedStringKey {
        guard let remote = error as? VPRemoteError else { return fallback }
        if remote.code == VPErrorCode.mobileUnavailable { return "phone_access.component_unavailable" }
        guard remote.code == VPErrorCode.mobileActionFailed else { return fallback }
        switch remote.error.args["reason"] {
        case "management_unreachable": return "phone_access.unreachable"
        case "management_denied": return "phone_access.denied"
        case "invalid_ticket": return "phone_access.ticket_failed"
        case "management_failed": return "phone_access.relay_failed"
        default: return fallback
        }
    }

    private var connection: (text: LocalizedStringKey, color: Color) {
        switch status.relayConnection {
        case .connected: ("phone_access.connected", VeilTheme.added)
        case .connecting: ("phone_access.connecting", VeilTheme.link)
        case .unavailable: ("phone_access.reconnecting", VeilTheme.warning)
        case .denied: ("phone_access.connection_denied", VeilTheme.danger)
        default: ("phone_access.offline", VeilTheme.secondaryText)
        }
    }

    private var enrollment: MobileRelayConfiguration? {
        try? MobileRelayConfiguration(enrollmentCode: code)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                serverButton
                if !editing, !status.relayURL.isEmpty, !status.relayManaged,
                   status.sidecarAvailable, !status.running {
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(status.enrollmentPending ? "phone_access.retry_registration" : "phone_access.reconnect") {
                            Task { await commit(address: status.relayURL, code: "") }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    }
                }
            }
            if !editing, let failure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
            }
            if editing {
                Divider()
                if status.running {
                    Label("phone_access.locked", systemImage: "lock")
                        .foregroundStyle(VeilTheme.secondaryText)
                } else {
                    editor
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .onDisappear { cancel() }
    }

    private var serverButton: some View {
        Button {
            if editing {
                cancel()
            } else {
                failure = nil
                editing = true
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "server.rack").foregroundStyle(VeilTheme.secondaryText)
                Text("phone_access.custom").fontWeight(.medium)
                Spacer(minLength: 8)
                Group {
                    if status.relayURL.isEmpty {
                        Text("phone_access.optional")
                    } else {
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(verbatim: status.relayURL).lineLimit(1).truncationMode(.middle)
                            HStack(spacing: 6) {
                                if status.enrollmentPending {
                                    Text("phone_access.pending")
                                } else if status.relayRegistered {
                                    Text("phone_access.registered")
                                }
                                Circle().fill(connection.color).frame(width: 7, height: 7)
                                Text(connection.text)
                            }
                            .font(.caption)
                        }
                    }
                    if status.relayManaged {
                        Text("phone_access.managed").font(.caption)
                    } else {
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                            .rotationEffect(.degrees(editing ? 90 : 0))
                    }
                }
                .foregroundStyle(VeilTheme.composerSecondaryText)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(status.relayManaged || saving)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            SecureField("phone_access.enroll", text: $code)
                .textFieldStyle(.roundedBorder)
            if let enrollment {
                LabeledContent("phone_access.server") {
                    Text(verbatim: enrollment.origin).textSelection(.enabled)
                }
            }
            let invalid = !code.isEmpty && enrollment == nil
            Text(failure ?? (invalid ? "phone_access.invalid_code" : "phone_access.apply"))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(failure != nil || invalid ? VeilTheme.danger : VeilTheme.composerSecondaryText)
            HStack {
                if saving {
                    ProgressView().controlSize(.small)
                    Text("phone_access.registering").foregroundStyle(VeilTheme.secondaryText)
                } else if !status.relayURL.isEmpty {
                    Button("phone_access.remove_relay", role: .destructive) {
                        Task { await commit(address: "", code: "") }
                    }
                }
                Spacer()
                Button("action.cancel") { cancel() }.buttonStyle(SecondaryCapsuleStyle())
                Button("action.save") {
                    guard let enrollment else { return }
                    Task { await commit(address: enrollment.origin, code: enrollment.enrollmentCode) }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(enrollment == nil)
            }
        }
        .disabled(saving)
        .onChange(of: code) { _, _ in failure = nil }
    }

    private func cancel() {
        code = ""
        editing = false
        failure = nil
    }

    private func commit(address: String, code: String) async {
        guard !saving, !status.running, !status.relayManaged else { return }
        failure = nil
        saving = true
        defer { saving = false }
        do {
            try await save(address, code)
            cancel()
        } catch {
            failure = Self.message(for: error, fallback: "phone_access.save_failed")
        }
    }
}
