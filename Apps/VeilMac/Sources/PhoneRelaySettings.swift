import SwiftUI
import VeilProtocol
import VeilUI

struct PhoneRelaySettings: View {
    let status: VPMobileRemoteStatusResponse
    @Binding var editing: Bool
    let save: (String, String) async throws -> Void

    @State private var custom = false
    @State private var address = ""
    @State private var code = ""
    @State private var saving = false
    @State private var failed = false

    private var validation: LocalizedStringKey? {
        guard custom else { return nil }
        do {
            _ = try MobileRelayConfiguration(address: address, code: code)
            return nil
        } catch MobilePairingWire.Failure.unauthorized {
            return "phone_access.invalid_code"
        } catch {
            return "phone_access.address_hint"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                if editing {
                    cancel()
                } else {
                    address = status.relayURL
                    custom = !address.isEmpty
                    editing = true
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "server.rack").foregroundStyle(VeilTheme.secondaryText)
                    Text("phone_access.server").fontWeight(.medium)
                    Spacer(minLength: 8)
                    Group {
                        if editing {
                            Text(custom ? "phone_access.custom" : "phone_access.direct")
                        } else if status.relayURL.isEmpty {
                            Text("phone_access.direct")
                        } else {
                            Text(verbatim: status.relayURL).lineLimit(1).truncationMode(.middle)
                        }
                        if status.enrollmentPending && !editing { Text("phone_access.pending").font(.caption) }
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

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("phone_access.server", selection: $custom) {
                Text("phone_access.direct").tag(false)
                Text("phone_access.custom").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            if custom {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    GridRow {
                        Text("phone_access.server")
                        TextField("https://relay.example.com", text: $address)
                            .accessibilityLabel(Text("phone_access.server"))
                            .autocorrectionDisabled()
                    }
                    GridRow {
                        Text("phone_access.enroll")
                        SecureField("phone_access.optional", text: $code)
                            .accessibilityLabel(Text("phone_access.enroll"))
                    }
                }
                .textFieldStyle(.roundedBorder)
            }
            Text(failed ? "phone_access.save_failed" : validation ?? "phone_access.apply")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(failed || (validation != nil && !address.isEmpty) ? VeilTheme.danger : VeilTheme.composerSecondaryText)
            HStack {
                Spacer()
                Button("action.cancel") { cancel() }.buttonStyle(SecondaryCapsuleStyle())
                Button("action.save") { Task { await commit() } }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(validation != nil)
            }
        }
        .disabled(saving)
        .onChange(of: custom) { _, _ in
            code = ""
            failed = false
        }
        .onChange(of: address) { _, _ in failed = false }
        .onChange(of: code) { _, _ in failed = false }
    }

    private func cancel() {
        code = ""
        editing = false
        failed = false
    }

    private func commit() async {
        guard !saving, validation == nil, !status.running, !status.relayManaged else { return }
        saving = true
        defer { saving = false }
        do {
            try await save(custom ? address : "", custom ? code : "")
            cancel()
        } catch {
            failed = true
        }
    }
}
