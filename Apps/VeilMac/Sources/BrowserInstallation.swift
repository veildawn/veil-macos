import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

@MainActor @Observable
final class BrowserInstallation {
    var profile = ""
    var showProgress = false
    var status = VPSurfaceComponentResponse()
    private var cancelled = false
    private var running = false
    var failed: Bool { status.state == "failed" }
    var busy: Bool { running || ["checking", "downloading", "verifying", "removing"].contains(status.state) }
    var ready: Bool { ["ready", "external"].contains(status.state) }
    var cancellable: Bool { running && !cancelled }

    func cancel() { cancelled = true }

    @discardableResult
    func perform(_ action: VPSurfaceComponentRequest.Action, host: HostStore) async -> Bool {
        guard let client = host.surfaceClient, !running else { return false }
        running = action == .install || action == .update
        defer { running = false }
        cancelled = false
        var waiter = ""
        do {
            let first = try await client.call(.surfaceComponent, VPSurfaceComponentRequest.with { $0.action = action },
                                              as: VPSurfaceComponentResponse.self)
            status = first
            showProgress = true
            waiter = first.waiterID
            while ["checking", "downloading", "verifying", "removing"].contains(status.state) {
                if cancelled { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(350))
                status = try await client.call(.surfaceComponent, VPSurfaceComponentRequest(), as: VPSurfaceComponentResponse.self)
            }
            return ready && !cancelled && !Task.isCancelled
        } catch {
            if !waiter.isEmpty {
                Task {
                    _ = try? await client.call(.surfaceComponent, VPSurfaceComponentRequest.with {
                        $0.action = .cancel
                        $0.waiterID = waiter
                    }, as: VPSurfaceComponentResponse.self)
                }
            }
            showProgress = true
            status.state = cancelled || Task.isCancelled ? (status.installed ? "ready" : "missing") : "failed"
            return false
        }
    }
}

struct BrowserInstallProgress: View {
    let model: BrowserInstallation
    var cancel: () -> Void
    var retry: () -> Void

    var inline = false

    private var message: Text {
        if model.failed {
            switch model.status.failure {
            case "busy": return Text("browser.install.busy")
            case "signature", "checksum", "archive", "stale", "expired": return Text("browser.install.invalid")
            case "incompatible": return Text("browser.update.incompatible")
            case "startup", "rollback": return Text("browser.update.startup")
            case "download" where model.status.installed: return Text("browser.update.failure")
            default: return Text("browser.install.failed")
            }
        }
        switch model.status.state {
        case "checking": return Text("browser.update.checking")
        case "verifying": return Text("browser.install.verifying")
        case "removing": return Text("browser.install.removing")
        default:
            if model.status.transfer == "delta" { return Text("browser.update.delta") }
            if model.status.transfer == "fallback" { return Text("browser.update.fallback") }
            return Text("browser.install.downloading")
        }
    }

    private var downloading: Bool { model.status.state == "downloading" }

    @ViewBuilder private var sizeLabel: some View {
        if downloading, model.status.total > 0 {
            let received = ByteCountFormatter.string(fromByteCount: model.status.received, countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: model.status.total, countStyle: .file)
            Text(verbatim: "\(received) / \(total)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    @ViewBuilder private var actions: some View {
        if model.failed { Button("usage.action.retry", action: retry) }
        if model.cancellable || model.failed { Button("action.cancel", action: cancel) }
    }

    private var bar: some View {
        let total = Double(model.status.total)
        let fraction = total > 0 ? min(1, max(0, Double(model.status.received) / total)) : nil
        return ProgressView(value: fraction)
            .progressViewStyle(.linear)
            .accessibilityLabel(message)
    }

    var body: some View {
        if inline {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    if !model.failed && !downloading { ProgressView() }
                    message.fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    sizeLabel
                    actions
                }
                .font(.callout)
                .controlSize(.small)
                if downloading { bar }
            }
        } else {
            VStack(spacing: 10) {
                message
                if downloading {
                    bar.frame(maxWidth: 260)
                    sizeLabel
                } else if !model.failed {
                    ProgressView().controlSize(.small)
                }
                actions
            }
            .padding()
        }
    }
}

struct BrowserComponentSettings: View {
    @Environment(HostStore.self) private var host
    let model: BrowserInstallation
    @State private var confirming: VPSurfaceComponentRequest.Action?
    @State private var lastAction: VPSurfaceComponentRequest.Action = .status
    var allowRemoval = true
    let refresh: () async -> Void

    private var hasUpdate: Bool {
        model.ready && allowRemoval && !model.status.availableVersion.isEmpty
    }

    private var versionRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("browser.install.version \(model.status.version)")
                        .font(.system(size: 12, weight: .medium))
                    if model.status.total > 0 {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: model.status.total, countStyle: .file))
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                }
                if hasUpdate {
                    let size = ByteCountFormatter.string(fromByteCount: model.status.updateBytes, countStyle: .file)
                    Text(verbatim: "→ \(model.status.availableVersion) · \(size)")
                        .font(.caption)
                        .foregroundStyle(VeilTheme.accent)
                } else if model.ready && allowRemoval && model.status.lastChecked > 0 {
                    Text("browser.update.current")
                        .font(.caption)
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            Spacer(minLength: 0)
            if !model.ready {
                Button("browser.install.button") { run(.install) }.buttonStyle(PrimaryCapsuleStyle())
            } else if allowRemoval {
                if hasUpdate {
                    Button("browser.update.now") { run(.update) }
                } else {
                    Button("browser.update.check") { run(.check) }
                }
                Menu {
                    if hasUpdate {
                        Button("browser.update.check") { run(.check) }
                        Divider()
                    }
                    if !model.status.previousVersion.isEmpty {
                        Button("browser.update.rollback") { confirming = .rollback }
                    }
                    Button("browser.update.cleanup") { confirming = .cleanup }
                    Divider()
                    Button("action.remove", role: .destructive) { confirming = .remove }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text("browser.update.manage"))
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                if model.busy || model.failed {
                    BrowserInstallProgress(model: model, cancel: {
                        if model.failed { model.status.state = model.status.installed ? "ready" : "missing" }
                        else { model.cancel() }
                    }, retry: {
                        run(lastAction == .status ? (model.status.installed ? .check : .install) : lastAction)
                    }, inline: allowRemoval)
                } else if !model.status.version.isEmpty {
                    versionRow
                }
            }

            if allowRemoval && model.status.installed && !model.status.version.isEmpty {
                Divider().overlay(VeilTheme.separator)
                SettingsRow("browser.update.auto") {
                    Toggle("browser.update.auto", isOn: Binding(
                        get: { model.status.automatic },
                        set: { run($0 ? .enableUpdates : .disableUpdates) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(model.busy || model.failed)
                }
            }
        }
        .confirmationDialog("browser.update.manage", isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }
        ), presenting: confirming) { action in
            switch action {
            case .rollback: Button("browser.update.rollback") { run(.rollback) }
            case .cleanup: Button("browser.update.cleanup", role: .destructive) { run(.cleanup) }
            default: Button("action.remove", role: .destructive) { run(.remove) }
            }
        } message: { action in
            if action == .rollback {
                Text(verbatim: model.status.version + " → " + model.status.previousVersion)
            } else {
                Text("browser.update.keepData")
            }
        }
        .task(id: host.connection == .connected) {
            guard host.connection == .connected else { return }
            if await model.perform(.status, host: host), !allowRemoval { await refresh() }
        }
    }

    private func run(_ action: VPSurfaceComponentRequest.Action) {
        lastAction = action
        Task {
            await model.perform(action, host: host)
            await refresh()
        }
    }
}
