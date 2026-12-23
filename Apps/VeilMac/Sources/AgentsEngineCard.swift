import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

// MARK: - Layer 1: Shared CLI Engine Card

struct AgentEngineHeaderCard: View {
    @Environment(HostStore.self) private var host
    let group: AgentEngineGroup
    let setup: SetupStore
    let onRefresh: () -> Void
    let onDiagnostics: () -> Void
    let onPrimarySetup: () -> Void
    let onShowOutput: () -> Void

    private var primary: VPProviderInstance { group.primary }
    private var next: SetupNextStep? { SetupNextStep.of(primary, running: setup.isRunning) }

    private var appUpdateURL: URL? {
        guard !primary.installedAppVersion.isEmpty, !primary.checkedUpdateVersion.isEmpty,
              primary.executablePath.hasSuffix(".app"),
              [.cannotAutoUpdate, .notLoggedIn, .versionTooLow].contains(primary.state) else { return nil }
        return URL(fileURLWithPath: primary.executablePath, isDirectory: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    identity.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    actions.fixedSize()
                }
                VStack(alignment: .leading, spacing: 10) {
                    identity
                    actions
                }
            }
            statusCallout
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 14) {
                    if let intro = VeilLabels.agentIntro(group.driver) {
                        Text(verbatim: intro).foregroundStyle(VeilTheme.secondaryText)
                    }
                    metadataGrid
                    capabilitiesMatrix
                }
                .padding(.vertical, 10)
            } label: {
                Text("agents.engine.details").fontWeight(.medium)
            }
            .font(.callout)
        }
    }

    private var identity: some View {
        HStack(spacing: 12) {
            AgentTile(group.driver, size: 42)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(verbatim: VeilLabels.driver(group.driver))
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    // The state reads at a glance; a running setup states itself below.
                    if !setup.isRunning {
                        agentBadge(primary.state == .unsupported ? String(localized: "agents.coming_soon") : VeilLabels.providerState(primary),
                                   tint: primary.agentStatusTint)
                    }
                }
                if setup.isRunning && setup.isInstall {
                    Text("install.versionPending")
                        .font(.callout)
                        .foregroundStyle(VeilTheme.secondaryText)
                } else if setup.isRunning && !setup.progress.current.isEmpty {
                    Text(verbatim: String(localized: "agents.version \(setup.progress.current)"))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(VeilTheme.secondaryText)
                } else if !primary.updateFromVersion.isEmpty {
                    HStack(spacing: 6) {
                        if !setup.isRunning && !primary.checkedUpdateVersion.isEmpty {
                            Text(verbatim: String(localized: "agents.version_arrow \(primary.updateFromVersion) \(primary.checkedUpdateVersion)"))
                                .foregroundStyle(VeilTheme.link)
                        } else {
                            Text(verbatim: String(localized: "agents.version \(primary.updateFromVersion)"))
                        }
                        if let source = primary.installSourceLabel {
                            Text(verbatim: "·")
                            Text(verbatim: source)
                        }
                    }
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                } else if let intro = VeilLabels.agentIntro(group.driver) {
                    // Nothing is installed: say what the engine is instead of a version.
                    Text(verbatim: intro)
                        .font(.callout)
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(action: onDiagnostics) {
                Label("agents.diagnostics", systemImage: "stethoscope")
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(host.connection != .connected)
            engineActionControl
            // One place to re-check the engine, whatever state it is in. Retry already is one,
            // and an engine Veil does not support yet has nothing to re-check.
            if !setup.isRunning, next != .retry, !group.isUnsupported {
                refreshButton
            }
        }
    }

    private var refreshButton: some View {
        Button(action: onRefresh) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.clockwise")
                Text("agents.refresh")
            }
        }
        .buttonStyle(SecondaryCapsuleStyle())
        .disabled(host.connection != .connected)
    }

    @ViewBuilder private var engineActionControl: some View {
        if setup.loginProgress?.active == true {
            Button("login.details", action: onShowOutput).buttonStyle(PrimaryCapsuleStyle())
        } else if setup.isRunning && setup.setupStage != nil {
            Button(setup.detailsTitle, action: onShowOutput).buttonStyle(PrimaryCapsuleStyle())
        } else if setup.isRunning {
            HStack(spacing: 6) {
                Button("setup.output.show", action: onShowOutput)
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("setup.action.cancel") {
                    Task { await host.cancelSetup(instance: primary.id) }
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
        } else if let appUpdateURL {
            Button("agents.open_for_update \(VeilLabels.driver(group.driver))") {
                Task {
                    do {
                        try await ExternalAppLauncher.open(appUpdateURL)
                    } catch {
                        NSAlert(error: error).runModal()
                    }
                }
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(host.connection != .connected)
        } else if primary.state == .notLoggedIn && primary.usesModelProviders {
            Button("setup.action.configure_providers", action: onPrimarySetup)
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(host.connection != .connected)
        } else if primary.state == .notLoggedIn && !primary.availableVersion.isEmpty {
            Button(primary.manualUpdateHint ? "setup.manualReview" : "setup.action.update", action: onPrimarySetup)
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(host.connection != .connected)
        } else if next == .logIn {
            // Signing in is the step that unlocks everything below it.
            if primary.capabilities.accountLoginTargets.isEmpty {
                Button("setup.action.log_in", action: onPrimarySetup)
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(host.connection != .connected)
            } else {
                CapsuleMenu("setup.action.log_in") { AccountLoginButtons(provider: primary) }
                    .disabled(host.connection != .connected)
            }
        } else if let next, [.setUp, .update, .copyCommand, .retry].contains(next) {
            Button(action: {
                if next == .retry { onRefresh() } else { onPrimarySetup() }
            }) {
                Text(next == .copyCommand || (next == .update && primary.manualUpdateHint) ? "setup.manualReview" : next.title)
            }
            .buttonStyle(AnyCapsule(primary: next.isProminent || next == .retry))
            .disabled(host.connection != .connected)
        }
    }

    private var metadataGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 185), spacing: 10, alignment: .top)], spacing: 10) {
            metaBox(title: "agents.detail.path") {
                if primary.executablePath.isEmpty {
                    Text("agents.engine.no_path").foregroundStyle(VeilTheme.secondaryText)
                } else {
                    let displayPath = (primary.executablePath as NSString).abbreviatingWithTildeInPath
                    HStack(spacing: 6) {
                        Text(verbatim: displayPath)
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: primary.executablePath))
                        Spacer(minLength: 0)
                        Button {
                            copy(primary.executablePath)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .help(Text("agents.copy_path"))
                        .accessibilityLabel(Text("agents.copy_path"))
                    }
                }
            }
            metaBox(title: "agents.detail.checked") {
                if primary.checkedAtMs > 0 {
                    Text(Date(timeIntervalSince1970: TimeInterval(primary.checkedAtMs) / 1000), format: .relative(presentation: .named))
                } else {
                    Text("agents.engine.never_checked").foregroundStyle(VeilTheme.secondaryText)
                }
            }
        }
    }

    private func metaBox<Content: View>(title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.secondaryText)
            content()
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(VeilTheme.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
    }

    @ViewBuilder private var statusCallout: some View {
        if let stage = setup.setupStage {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SetupStatusLabel(setup: setup, stage: stage)
                    Spacer()
                    if !setup.isRunning {
                        Button(setup.detailsTitle, action: onShowOutput).buttonStyle(SecondaryCapsuleStyle())
                    } else if let reported = setup.progress.reportedVersion {
                        SetupReportedVersion(version: reported, isInstall: setup.isInstall)
                            .font(.callout)
                    }
                }
                if setup.isRunning { SetupMetrics(setup: setup, stage: stage) }
            }
            .padding(10)
            .background(stage.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
        }
        if setup.loginProgress?.active != true && (!setup.isRunning || setup.setupStage == nil) {
            providerCallout
        }
    }

    @ViewBuilder private var providerCallout: some View {
        if appUpdateURL != nil {
            Label("agents.app_update_hint", systemImage: "arrow.triangle.2.circlepath")
                .font(.callout).foregroundStyle(VeilTheme.secondaryText)
        } else if primary.state == .updateAvailable {
            Label("agents.engine.non_disruptive_update", systemImage: "arrow.triangle.2.circlepath")
                .font(.callout).foregroundStyle(VeilTheme.secondaryText)
        }
        // The same banners as the MCP workspace, so both pages warn alike.
        if primary.state == .versionTooLow {
            mcpCalloutBanner(icon: "exclamationmark.triangle.fill", tint: VeilTheme.warning) {
                Text(verbatim: primary.updateRequirement)
            }
        } else if primary.state == .cannotAutoUpdate && appUpdateURL == nil {
            mcpCalloutBanner(icon: "exclamationmark.triangle.fill", tint: VeilTheme.warning) {
                Text(verbatim: String(localized: "agents.manual_update \(primary.installSourceLabel ?? VeilLabels.installSource(.unknown) ?? "")"))
            }
        } else if primary.hasError && primary.state != .notLoggedIn {
            mcpCalloutBanner(icon: "exclamationmark.circle.fill",
                             tint: primary.state == .error ? VeilTheme.danger : VeilTheme.warning) {
                Text(verbatim: ErrorText.describe(primary.error))
            }
        }
    }

    private var capabilitiesMatrix: some View {
        let caps = primary.capabilities
        let allModes: [VPRuntimeMode] = [.supervised, .autoAcceptEdits, .auto, .fullAccess]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("agents.capabilities.modes")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                FlowWrap(spacing: 6) {
                    ForEach(allModes, id: \.self) { mode in
                        let supported = caps.permissionModes.contains(mode)
                        let native = caps.modeSupport.nativeModeLabel(for: mode)
                        capabilityPill(
                            label: Text(verbatim: VeilLabels.mode(mode)),
                            supported: supported,
                            tooltip: supported ? (native ?? VeilLabels.mode(mode)) : String(localized: "agents.capabilities.unsupported")
                        )
                    }
                }
            }
            HStack(spacing: 6) {
                Text("agents.capabilities.features")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                FlowWrap(spacing: 6) {
                    featureChip("agents.cap.steer", supported: caps.steer)
                    featureChip("agents.cap.resume", supported: caps.resume)
                    featureChip("agents.cap.compaction", supported: caps.compaction)
                    featureChip("agents.cap.images", supported: caps.imageInput)
                    featureChip("agents.cap.subagents", supported: caps.nativeSubagents)
                    featureChip(mcpLabel(caps.mcp), supported: caps.mcp == .http || caps.mcp == .stdio)
                    featureChip("agents.cap.account_usage", supported: caps.accountUsage)
                }
            }
        }
    }

    private func mcpLabel(_ mcp: VPMcpSupport) -> LocalizedStringKey {
        switch mcp {
        case .http: "agents.cap.mcp_http"
        case .stdio: "agents.cap.mcp_stdio"
        default: "agents.cap.mcp_none"
        }
    }

    private func featureChip(_ key: LocalizedStringKey, supported: Bool) -> some View {
        capabilityPill(label: Text(key), supported: supported, tooltip: nil)
    }

    private func capabilityPill(label: Text, supported: Bool, tooltip: String?) -> some View {
        let chip = HStack(spacing: 4) {
            Image(systemName: supported ? "checkmark" : "minus")
                .font(.system(size: 9.5, weight: .bold))
            label
                .strikethrough(!supported, color: VeilTheme.tertiaryText)
        }
        .font(.system(size: 11.5, weight: supported ? .medium : .regular))
        .foregroundStyle(supported ? VeilTheme.primaryText : VeilTheme.tertiaryText)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(supported ? VeilTheme.background : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border.opacity(supported ? 1 : 0.6)))
        .opacity(supported ? 1 : 0.7)

        return Group {
            if let tooltip { chip.help(Text(verbatim: tooltip)) } else { chip }
        }
    }
}

/// Launches an external app bundle without inheriting an Electron host's
/// runtime environment. `NSWorkspace.openApplication` passes Veil's
/// environment through, so `ELECTRON_RUN_AS_NODE=1` (present when Veil itself
/// was started by an Electron app or tool) makes another Electron app exit on
/// launch. Launching through `open` with those variables removed mirrors a
/// Finder launch while preserving the rest of the user's environment.
enum ExternalAppLauncher {
    static func open(_ appURL: URL) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", appURL.path]
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("ELECTRON_") {
            environment.removeValue(forKey: key)
        }
        process.environment = environment
        let stderr = Pipe()
        process.standardError = stderr
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            let detail = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = detail.flatMap { $0.isEmpty ? nil : $0 } ?? appURL.path
            throw NSError(domain: "com.veildawn.veil.external-open", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}
