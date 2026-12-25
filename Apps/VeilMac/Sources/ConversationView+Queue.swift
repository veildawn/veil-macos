import AppKit
import SwiftUI
import Observation
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension ThreadPageContent {
    var pendingModelSwitch: Bool {
        guard let active = store.activeTurn, let thread else { return false }
        return ModelCatalog.switchesModel(from: active, to: thread.selection, in: provider)
    }

    var canSteerActiveTurn: Bool {
        guard let active = store.activeTurn, [.running, .waitingRequest].contains(active.status),
              !store.timeline.activeCompactionTurns.contains(active.id) else { return false }
        guard let provider = host.shell.providers[active.selection.instanceID], provider.capabilities.steer else { return false }
        return !provider.models.contains { $0.id == active.selection.model && $0.nonInteractiveApprovals }
    }

    var queuedDisplayItems: [QueuedTurnDisplay] {
        store.queuedTurns.map { entry in
            let inputItem = entry.item ?? store.model.items[entry.turn.inputItemID]
            let preview: String
            if let inputItem, inputItem.kind == .notice {
                preview = NoticeRowView.text(inputItem.notice, status: inputItem.status)
            } else {
                preview = (inputItem?.text ?? "")
                    .components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
            }
            let routeLabel: String?
            if let current = thread?.selection, entry.turn.selection != current {
                let targetProvider = host.shell.providers[entry.turn.selection.instanceID]
                let formatted = VeilLabels.selectionModel(entry.turn.selection, in: targetProvider)
                routeLabel = formatted.isEmpty ? targetProvider.map(VeilLabels.instance) : formatted
            } else {
                routeLabel = nil
            }
            return QueuedTurnDisplay(
                id: entry.id,
                preview: preview,
                attachmentCount: entry.item?.attachments.count ?? 0,
                routeLabel: routeLabel,
                isCompaction: entry.item?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "/compact",
                steerHint: .attachment(media: host.shell.providers[entry.turn.selection.instanceID]?.capabilities.steeringMedia ?? .unspecified,
                                       types: entry.item?.attachments.map(\.mediaType) ?? [], steering: true),
                steerable: entry.item?.kind == .userMessage && entry.turn.selection == store.activeTurn?.selection
                    && entry.turn.memberID == store.activeTurn?.memberID && entry.turn.roleID == store.activeTurn?.roleID
            )
        }
    }
}
