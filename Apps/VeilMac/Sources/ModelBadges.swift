import SwiftUI
import VeilProtocol
import VeilUI

/// Shared by the picker, search results and account inspector. Only visible
/// catalogs poll, and reopening a menu reuses the last minute's sample.
@MainActor @Observable
final class ModelLoadStore {
    private struct Sample {
        let levels: [String: String]
        let expires = ContinuousClock.now + .seconds(60)
    }
    private var samples: [String: Sample] = [:]
    @ObservationIgnored private var pending = Set<String>()

    func label(_ model: VPModelInfo, in instance: String) -> String? {
        guard model.reportsLoad, let sample = samples[instance], sample.expires > .now else { return nil }
        switch sample.levels[model.id] {
        case "busy": return String(localized: "agents.models.busy")
        case "congested": return String(localized: "agents.models.congested")
        case "queued": return String(localized: "agents.models.queued")
        case "unavailable": return String(localized: "agents.models.unavailable")
        default: return nil
        }
    }

    func monitor(_ instances: Set<String>, host: HostStore) async {
        while !instances.isEmpty, !Task.isCancelled {
            for id in instances where !Task.isCancelled {
                guard samples[id].map({ $0.expires <= .now }) ?? true, pending.insert(id).inserted else { continue }
                let response = try? await host.request(.providerUsage, VPProviderUsageRequest.with {
                    $0.instanceID = id
                    $0.modelLoadOnly = true
                })
                pending.remove(id)
                guard !Task.isCancelled else { return }
                samples[id] = Sample(levels: response?.modelLoad ?? [:])
            }
            let next = instances.compactMap { samples[$0]?.expires }.min() ?? .now
            try? await Task.sleep(until: max(next, .now + .seconds(1)), clock: .continuous)
        }
    }
}

extension VPModelInfo {
    var freeLabel: String? {
        switch freeAccess {
        case .free: String(localized: "agents.models.free")
        case .limited: String(localized: "agents.models.limited_free")
        default: nil
        }
    }
}

struct ModelBadges: View {
    @Environment(HostStore.self) private var host
    let model: VPModelInfo
    let instance: String

    var body: some View {
        if let text = model.freeLabel {
            pill(text, tint: VeilTheme.added)
        }
        if let text = host.modelLoads.label(model, in: instance) {
            pill(text, tint: VeilTheme.warning)
        }
    }

    private func pill(_ text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.12), in: Capsule())
            .fixedSize()
    }
}

/// Keep the model name readable beside the shortcut in the narrow thread picker.
struct ModelPickerName: View {
    @Environment(HostStore.self) private var host
    let name: String
    let model: VPModelInfo?
    let instance: String

    var body: some View {
        let title = Text(verbatim: name)
            .font(.system(size: 13))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(model?.providerID.isEmpty == false ? .middle : .tail)
        if let model, model.freeLabel != nil || host.modelLoads.label(model, in: instance) != nil {
            let badges = ModelBadges(model: model, instance: instance)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { title; badges }.fixedSize()
                VStack(alignment: .leading, spacing: 2) {
                    title
                    HStack(spacing: 5) { badges }
                }
                .padding(.vertical, 4)
            }
        } else {
            title
        }
    }
}
