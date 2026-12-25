import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct AgentSessionSettingsCard: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance

    var body: some View {
        agentSectionCard {
            VStack(alignment: .leading, spacing: 12) {
                if provider.capabilities.compaction {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("agents.idle_compaction.title")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            if !provider.capabilities.reportsCacheExpiry {
                                Text("agents.idle_compaction.no_cache_expiry")
                                    .font(.system(size: 11))
                                    .foregroundStyle(VeilTheme.tertiaryText)
                            }
                        }
                        Spacer(minLength: 12)
                        Picker("agents.idle_compaction.title", selection: idleCompactionBinding) {
                            Text("agents.idle_compaction.ask").tag("ask")
                            if provider.capabilities.reportsCacheExpiry {
                                Text("agents.idle_compaction.auto").tag("auto")
                            }
                            Text("agents.idle_compaction.never").tag("never")
                        }
                        .labelsHidden()
                        .frame(maxWidth: 160, alignment: .trailing)
                    }
                }

                if provider.capabilities.longRunningGoal {
                    if provider.capabilities.compaction { Divider() }
                    Label("agents.capability.long_running_goal", systemImage: "flag.checkered")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
        }
    }

    private var idleCompactionBinding: Binding<String> {
        Binding(
            get: {
                let raw = provider.preferences.idleCompactionMode
                if raw == "auto" && !provider.capabilities.reportsCacheExpiry { return "ask" }
                return raw.isEmpty ? "ask" : raw
            },
            set: { next in
                var prefs = provider.preferences
                prefs.idleCompactionMode = next
                Task { await host.saveProviderPreferences(instance: provider.id, prefs) }
            }
        )
    }
}
