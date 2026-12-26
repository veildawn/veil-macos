import SwiftUI
import VeilProtocol
import VeilUI

/// Only simulator actions that need an app ID require a sheet. The viewer
/// checks its current lease again when the form is submitted.
struct SimulatorTools: View {
    enum Action: String, Identifiable {
        case testPush, appPermission
        var id: String { rawValue }
        var title: LocalizedStringKey { self == .testPush ? "sim.push" : "sim.privacy" }
    }

    @Environment(\.dismiss) private var dismiss
    let device: VPMobileDevice
    let canSend: Bool
    let action: Action
    let submit: (VPMobileAction) -> Void

    @State private var bundle = ""
    @State private var service = "location"
    @State private var permission = "reset"
    @State private var payload = #"{"aps":{"alert":"Veil"}}"#

    private var bundleID: String { bundle.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        canSend && device.kind == .simulator && device.owned && VPMobileArguments.validBundleID(bundleID)
            && (action != .testPush || VPMobileArguments.validPush(payload))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                Text(action.title).font(.headline).fixedSize()
                Spacer(minLength: 0)
                Text(verbatim: device.displayName).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("mobile.bundle").font(.callout)
                TextField("mobile.bundle", text: $bundle, prompt: Text("devices.bundleExample"))
                    .textFieldStyle(.roundedBorder).accessibilityLabel(Text("mobile.bundle"))
                    .accessibilityIdentifier("device.sim.bundle")
                if !bundle.isEmpty && !VPMobileArguments.validBundleID(bundleID) {
                    Text("devices.invalidBundle").font(.callout).foregroundStyle(VeilTheme.warning)
                }
            }
            if action == .testPush { notification } else { privacy }
            HStack {
                Spacer()
                Button("capture.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action == .testPush ? "devices.sendPush" : "sim.apply") {
                    guard valid else { return }
                    submit(.with {
                        $0.bundleID = bundleID
                        $0.operation = action == .testPush ? .testPush : .appPermission
                        $0.argument = action == .testPush ? payload : permission
                        if action == .appPermission { $0.permissionService = service }
                    })
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!valid).accessibilityIdentifier("device.sim.apply")
            }
        }
        .frame(width: 356).padding(20)
    }

    private var notification: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("devices.pushPayload")
                Spacer()
                Text("devices.payloadSize \(payload.utf8.count)").monospacedDigit().foregroundStyle(.secondary)
            }
            TextEditor(text: $payload)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6).frame(height: 98)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(VeilTheme.border, lineWidth: 1))
                .accessibilityLabel(Text("devices.pushPayload")).accessibilityIdentifier("device.sim.payload")
            Text("sim.payload").fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(VPMobileArguments.validPush(payload) ? VeilTheme.composerSecondaryText : VeilTheme.warning)
        }.font(.callout)
    }

    private var privacy: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("devices.permissionService", selection: $service) {
                Text("sim.locationService").tag("location")
                Text("sim.photos").tag("photos")
                Text("sim.photosAdd").tag("photos-add")
                Text("sim.calendar").tag("calendar")
                Text("sim.contacts").tag("contacts")
                Text("sim.reminders").tag("reminders")
            }.accessibilityIdentifier("device.sim.service")
            Picker("sim.decision", selection: $permission) {
                Text("sim.reset").tag("reset")
                Text("sim.allow").tag("grant")
                Text("sim.deny").tag("revoke")
            }.pickerStyle(.segmented).accessibilityIdentifier("device.sim.permission")
            Text("sim.warning").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
