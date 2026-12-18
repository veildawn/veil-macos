import SwiftUI
import VeilUI
import VeilClientRuntime
import VeilProtocol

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

    var body: some View {
        VStack(spacing: 10) {
            if model.failed {
                switch model.status.failure {
                case "busy": Text("browser.install.busy")
                case "signature", "checksum", "archive", "stale", "expired": Text("browser.install.invalid")
                case "incompatible": Text("browser.update.incompatible")
                case "startup", "rollback": Text("browser.update.startup")
                case "download" where model.status.installed: Text("browser.update.failure")
                default: Text("browser.install.failed")
                }
                Button("usage.action.retry", action: retry)
            } else if model.status.state == "checking" {
                ProgressView("browser.update.checking").controlSize(.small)
            } else {
                if model.status.state == "verifying" { Text("browser.install.verifying") }
                else if model.status.transfer == "delta" { Text("browser.update.delta") }
                else if model.status.transfer == "fallback" { Text("browser.update.fallback") }
                else { Text("browser.install.downloading") }
                ProgressView(value: Double(model.status.received), total: Double(max(1, model.status.total)))
                    .frame(maxWidth: 260)
                if model.status.total > 0 {
                    let received = ByteCountFormatter.string(fromByteCount: model.status.received, countStyle: .file)
                    let total = ByteCountFormatter.string(fromByteCount: model.status.total, countStyle: .file)
                    Text(verbatim: "\(received) / \(total)").font(.caption.monospacedDigit())
                }
            }
            if model.cancellable || model.failed { Button("action.cancel", action: cancel) }
        }
        .padding()
    }
}

struct BrowserComponentSettings: View {
    @Environment(HostStore.self) private var host
    @State private var model = BrowserInstallation()
    @State private var confirming: VPSurfaceComponentRequest.Action?
    @State private var lastAction: VPSurfaceComponentRequest.Action = .status
    var allowRemoval = true
    let refresh: () async -> Void

    var body: some View {
        VStack {
            if model.busy || model.failed {
                BrowserInstallProgress(model: model, cancel: {
                    if model.failed { model.status.state = model.status.installed ? "ready" : "missing" }
                    else { model.cancel() }
                }, retry: { run(lastAction == .status ? (model.status.installed ? .check : .install) : lastAction) })
            } else if !model.status.version.isEmpty {
                HStack {
                    Text(verbatim: model.status.version)
                    Text(verbatim: ByteCountFormatter.string(fromByteCount: model.status.total, countStyle: .file))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if model.ready {
                        if allowRemoval {
                            Button("browser.update.check") { run(.check) }
                            Menu {
                                if !model.status.previousVersion.isEmpty {
                                    Button("browser.update.rollback") { confirming = .rollback }
                                }
                                Button("browser.update.cleanup") { confirming = .cleanup }
                                Divider()
                                Button("action.remove", role: .destructive) { confirming = .remove }
                            } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).fixedSize()
                            .accessibilityLabel(Text("browser.update.manage"))
                        }
                    } else {
                        Button("browser.install.button") { run(.install) }.buttonStyle(PrimaryCapsuleStyle())
                    }
                }
                if model.ready && allowRemoval {
                    if !model.status.availableVersion.isEmpty {
                        HStack {
                            Text(verbatim: "→ " + model.status.availableVersion)
                            Text(verbatim: ByteCountFormatter.string(fromByteCount: model.status.updateBytes, countStyle: .file))
                            Spacer()
                            Button("browser.update.now") { run(.update) }
                        }
                    } else if model.status.lastChecked > 0 {
                        Text("browser.update.current").font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("browser.update.auto", isOn: Binding(
                        get: { model.status.automatic },
                        set: { run($0 ? .enableUpdates : .disableUpdates) }
                    ))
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
