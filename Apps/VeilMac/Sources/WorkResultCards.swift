import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

struct WorkResultCards: View {
    @Environment(\.timelineApprovalItemIDs) private var approvals
    @State private var cache = WorkResultCardCache()
    let items: [VPItem]
    let inlineDiff: Bool
    let turnActive: Bool
    let filesSummarized: Bool
    let workspaceRoot: String?
    let openFileDiff: ((String) -> Void)?
    let onExpandDiff: () -> Void
    let openLog: () -> Void

    init(
        items: [VPItem],
        filesSummarized: Bool = false,
        inlineDiff: Bool = false,
        turnActive: Bool = false,
        workspaceRoot: String? = nil,
        openFileDiff: ((String) -> Void)? = nil,
        onExpandDiff: @escaping () -> Void = {},
        openLog: @escaping () -> Void
    ) {
        self.items = items
        self.filesSummarized = filesSummarized
        self.inlineDiff = inlineDiff
        self.turnActive = turnActive
        self.workspaceRoot = workspaceRoot
        self.openFileDiff = openFileDiff
        self.onExpandDiff = onExpandDiff
        self.openLog = openLog
    }

    var body: some View {
        // The folded turn already links to its diff. Keep exceptions visible.
        let cards = cache.results(for: items, excluding: approvals).filter { card in
            guard filesSummarized, case .fileChange(let model) = card else { return true }
            return model.hasWarning || model.hasFailure
        }
        if !cards.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(cards) { card in
                    switch card {
                    case .generatedImage(_, let url):
                        LocalMediaCard(generatedImage: url).id(url)
                    case .fileChange(let model):
                        FileChangeResultCard(
                            model: model,
                            source: inlineDiff ? items.first : nil,
                            turnActive: turnActive,
                            workspaceRoot: workspaceRoot,
                            openFileDiff: openFileDiff,
                            onExpandDiff: onExpandDiff
                        )
                    case .testRun(let model):
                        TestRunResultCard(
                            model: model,
                            openLog: openLog
                        )
                    case .localService(let model):
                        LocalServiceResultCard(
                            model: model,
                            openLog: openLog
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Card Views

private struct FileChangeResultCard: View {
    @Environment(\.veilOpenFileLink) private var openFile
    let model: FileChangeCardModel
    let source: VPItem?
    let turnActive: Bool
    @Environment(\.timelineDetails) private var details
    @State private var expandedPaths: Set<String> = []
    let workspaceRoot: String?
    let openFileDiff: ((String) -> Void)?

    let onExpandDiff: () -> Void
    @State private var hoveredPath: String?
    @State private var isExpanded = false

    private let collapsedLimit = 3

    var body: some View {
        if model.entries.count == 1, let entry = model.entries.first, !model.hasFailure, !model.hasWarning {
            fileRow(entry)
        } else {
            groupedFiles
        }
    }

    private var groupedFiles: some View {
        let visibleEntries = isExpanded ? model.entries : Array(model.entries.prefix(collapsedLimit))
        let hiddenCount = max(0, model.entries.count - collapsedLimit)
        let allFailed = model.hasFailure && !model.entries.contains { $0.hasAppliedChange }

        return CardContainer(borderTint: allFailed ? .red : (model.hasWarning ? .orange : nil)) {
            HStack(spacing: 6) {
                Image(systemName: allFailed ? "xmark.circle.fill" : "doc.text.magnifyingglass")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(allFailed ? Color.red : Color.secondary)

                Text("inspector.changes")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(verbatim: "\(model.entries.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08), in: Capsule())

                Spacer(minLength: 4)

                DiffStatBadge(additions: model.totalAdditions, deletions: model.totalDeletions)
            }

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(visibleEntries) { entry in
                    fileRow(entry)
                }

                if hiddenCount > 0 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold))
                            Text(verbatim: isExpanded ? "\(collapsedLimit)" : "+\(hiddenCount)")
                                .font(.caption.monospacedDigit())
                        }
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private func fileRow(_ entry: FileChangeEntry) -> some View {
        let path = ActivityPathFormatter.relative(entry.path, workspaceRoot: workspaceRoot)
        let showDiff = entry.hasAppliedChange ? openFileDiff : nil
        let canExpand = showDiff != nil && source?.turnID.isEmpty == false &&
            source?.threadID.isEmpty == false && !entry.isSensitive &&
            !path.hasPrefix("/") && !path.hasPrefix("~/") && !path.split(separator: "/").contains("..")
        let expanded = canExpand && (source.flatMap { details?.isExpanded($0.id, path: entry.path) }
                                     ?? expandedPaths.contains(entry.path))
        let name = (path as NSString).lastPathComponent
        let directory = String(path.dropLast(name.count))
        let content = HStack(spacing: 7) {
            if entry.isSensitive || entry.isDeleted {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(entry.isSensitive ? .orange : .red)
            } else {
                Image(systemName: "doc.plaintext")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            (Text(verbatim: HiddenControlVisuals.visualize(directory)).foregroundColor(.secondary)
                + Text(verbatim: HiddenControlVisuals.visualize(name)).fontWeight(.medium))
                .font(.system(size: 13))
                .foregroundStyle(entry.isDeleted ? .secondary : .primary)
                .strikethrough(entry.isDeleted, color: .red.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.head)

            Spacer(minLength: 4)

            if entry.hasFailure {
                HStack(spacing: 4) {
                    Image(systemName: "xmark.circle.fill").accessibilityHidden(true)
                    Text(entry.hasAppliedChange ? "result.file.partial_failure" : "result.file.failed")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
                .fixedSize()
            }

            DiffStatBadge(additions: UInt64(entry.additions), deletions: UInt64(entry.deletions))

            if canExpand {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .foregroundStyle(.secondary)
            } else if showDiff != nil {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())

        HStack(spacing: 8) {
            if let openFileDiff = showDiff {
                if canExpand {
                    Button {
                        if !expanded { onExpandDiff() }
                        if let details, let source {
                            details.toggle(source.id, path: entry.path)
                        } else if !expandedPaths.insert(entry.path).inserted {
                            expandedPaths.remove(entry.path)
                        }
                    } label: { content }
                    .help(Text(expanded ? "result.file.collapse" : "result.file.inline"))
                    .accessibilityHint(Text(expanded ? "result.file.collapse" : "result.file.inline"))
                    Button { openFileDiff(entry.path) } label: {
                        Image(systemName: "arrow.up.right")
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(.secondary)
                    .help(Text("result.file.sidebar"))
                    .accessibilityLabel(Text("result.file.sidebar"))
                } else {
                    Button { openFileDiff(entry.path) } label: { content }
                        .help(Text("result.file.diff"))
                        .accessibilityHint(Text("result.file.diff"))
                }
                if let openFile, !entry.isDeleted && !entry.isSensitive {
                    Button { openFile(.init(path: entry.path)) } label: {
                        Image(systemName: "doc.text.magnifyingglass")
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(.secondary)
                    .help(Text("result.file.preview"))
                    .accessibilityLabel(Text("result.file.preview"))
                }
            } else if let openFile, !entry.isDeleted && !entry.isSensitive {
                Button { openFile(.init(path: entry.path)) } label: { content }
                    .help(Text(verbatim: entry.path))
            } else {
                content
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 5)
        .background(hoveredPath == entry.path ? Color.primary.opacity(0.045) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .onHover { inside in hoveredPath = inside ? entry.path : nil }

        if expanded, let source, let openFileDiff = showDiff {
            InlineTurnDiff(threadID: source.threadID, turnID: source.turnID, path: path,
                           turnActive: turnActive, openReview: { openFileDiff(entry.path) })
                .id(entry.path)
        }
    }
}

private struct TestRunResultCard: View {
    let model: TestRunCardModel
    let openLog: () -> Void

    var body: some View {
        Button(action: openLog) {
            CardContainer(borderTint: model.state == .failed ? .red : nil) {
                HStack(spacing: 6) {
                    StatusIcon(state: model.state)

                    Text(model.header)
                        .font(.callout.monospaced().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    Image(systemName: "terminal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(Text("inspector.tab.terminal"))
                        .accessibilityLabel(Text("inspector.tab.terminal"))
                }

                Divider().opacity(0.4)

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(model.entries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                if model.entries.count > 1 {
                                    StatusIcon(state: entry.state)
                                    Text(entry.runner)
                                        .font(.caption.monospaced().weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }

                                if let passed = entry.passedCount {
                                    MetricPill(symbol: "checkmark", value: "\(passed)", tint: .green)
                                }
                                if let failed = entry.failedCount, failed > 0 {
                                    MetricPill(symbol: "xmark", value: "\(failed)", tint: .red)
                                }

                                Spacer(minLength: 0)
                            }

                            if let failure = entry.firstFailureLine {
                                Text(failure)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                            } else if let summary = entry.summaryLine {
                                Text(summary)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }
}

private struct LocalServiceResultCard: View {
    let model: LocalServiceCardModel
    let openLog: () -> Void

    var body: some View {
        CardContainer(borderTint: model.state == .failed ? .red : nil) {
            HStack(spacing: 6) {
                StatusIcon(state: model.state)

                Text(model.header)
                    .font(.callout.monospaced().weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                Button(action: openLog) {
                    Image(systemName: "terminal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text("inspector.tab.terminal"))
                .accessibilityLabel(Text("inspector.tab.terminal"))
            }

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.entries) { entry in
                    HStack(spacing: 6) {
                        Image(systemName: entry.isVerifiedReady ? "network" : "clock")
                            .font(.caption)
                            .foregroundStyle(entry.isVerifiedReady ? Color.green : Color.secondary)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.displayOrigin)
                                    .font(.subheadline.monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Text(entry.techName)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            if let summary = entry.safeSummary {
                                Text(summary)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(entry.state == .failed ? Color.red : Color.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }

                        Spacer(minLength: 4)

                        if entry.isVerifiedReady || (entry.state == .passed && (200...299).contains(entry.httpStatus ?? 0)) {
                            Button {
                                NSWorkspace.shared.open(entry.rootURL)
                            } label: {
                                Image(systemName: "arrow.up.right.square")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(4)
                                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                            .help(Text("browser.open_external"))
                            .accessibilityLabel(Text("browser.open_external"))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Shared UI Primitives

private struct CardContainer<Content: View>: View {
    let borderTint: Color?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder((borderTint ?? Color.primary).opacity(borderTint == nil ? 0.12 : 0.45), lineWidth: 1)
        )
    }
}

private struct StatusIcon: View {
    let state: CardRunState

    var body: some View {
        switch state {
        case .passed:
            Image(systemName: "checkmark.circle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.green)
        case .running:
            Image(systemName: "clock.arrow.circlepath")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.red)
        }
    }
}

private struct DiffStatBadge: View {
    let additions: UInt64
    let deletions: UInt64

    var body: some View {
        HStack(spacing: 4) {
            if additions > 0 {
                Text(verbatim: "+\(additions)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.green)
            }
            if deletions > 0 {
                Text(verbatim: "-\(deletions)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.red)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct MetricPill: View {
    let symbol: String
    let value: String
    let tint: Color

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
    }
}
