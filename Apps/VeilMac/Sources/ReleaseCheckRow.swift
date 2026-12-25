import Combine
import Sparkle
import SwiftUI
import VeilClientRuntime
import VeilUI

/// Share one update session across the menu, settings and welcome sheet.
@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = AppUpdates()
    let source: ReleaseCheck?
    @Published private(set) var canCheck = false
    private var controller: SPUStandardUpdaterController?

    private override init() {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let info = Bundle.main.infoDictionary ?? [:]
        let candidate = ReleaseCheck(repository: info["VeilReleaseRepository"] as? String ?? "",
                                     installed: info["CFBundleShortVersionString"] as? String ?? "",
                                     architecture: arch)
        source = candidate?.feed.absoluteString == info["SUFeedURL"] as? String ? candidate : nil
        super.init()
        guard source != nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)

        // Check even on a recent relaunch, before Sparkle schedules its first cycle.
        if updater.automaticallyChecksForUpdates {
            updater.checkForUpdatesInBackground()
        }
    }

    func check() {
        controller?.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        HostLauncher.notePendingUpdate(version: item.versionString)
    }
}

struct ReleaseCheckRow: View {
    @ObservedObject private var updates = AppUpdates.shared

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 54, height: 54)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(verbatim: Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Veil")
                        .font(.headline)
                    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                        Text(verbatim: version).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if let source = updates.source {
                    HStack(spacing: 5) {
                        Text("release.public")
                        Text(verbatim: source.repository)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                } else {
                    Text("release.unconfigured").font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if updates.source != nil {
                Button("release.check") { updates.check() }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(!updates.canCheck)
            }
        }
    }
}
