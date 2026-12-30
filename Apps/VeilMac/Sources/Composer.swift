import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// A file on its way into a message (THR-04): referenced in place when it is
/// in the workspace, otherwise uploaded to the host first.
typealias ComposerAttachment = DraftAttachment

extension DraftAttachment {
    nonisolated static func thumbnail(from data: Data? = nil, file: URL? = nil) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            let source = data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                ?? file.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
            guard let source,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 240
                  ] as CFDictionary) else { return nil }
            let result = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination) ? result as Data : nil
        }.value
    }
}

private enum AttachmentReadError: Error { case unreadable, tooLarge }

private struct ModelButtonBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// The floating prompt box: text, then a row with attachments, the permission
/// mode, the model picker, and send or stop (THR-03, APR-01, MA-20).
struct ComposerCard<Accessory: View>: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isThreadPageActive) private var pageActive
    @Environment(\.isSecondarySplitPane) private var isSecondarySplitPane
    @Binding var draft: String
    @Binding var attachments: [ComposerAttachment]
    /// `@thread` references on the next message (THR-04).
    @Binding var threadRefs: [ComposerThreadRef]
    /// `@model` one-shot routing for the next message (MA-23); nil keeps the
    /// thread's own selection.
    @Binding var roleID: String
    var roles: [VPRoleProfile] = []
    var allowsFirstTurnModel = true
    @Binding var route: VPModelSelection?
    /// Inline diff review comments queued for the next message (WS-04).
    @Binding var reviewComments: [ReviewComment]
    /// `@browser` tab mentions queued for the next message.
    @Binding var browserPageRefs: [DraftBrowserPageRef]
    /// Browser viewer element annotations / image crops queued for the next message.
    @Binding var browserAnnotations: [DraftBrowserAnnotation]
    /// Files inside it are referenced in place rather than uploaded.
    let workspace: String?
    /// The thread the composer writes to: file completion searches its
    /// workspace and it stays out of the thread completion. Nil before the
    /// thread exists, which turns the file section off.
    let fileThreadID: String?
    var projectID: String? = nil
    /// In a team chat (MA-50) members bring their own model and permission, so
    /// the picker and the mode are not shown, and `@` offers the members first.
    var chat: ThreadChatConfig? = nil
    let placeholder: String
    let provider: VPProviderInstance?
    let mode: VPRuntimeMode
    let selection: VPModelSelection
    /// Picking another agent hands this thread over to it (MA-21); otherwise a new thread.
    let inThread: Bool
    let running: Bool
    var limited = false
    var canSteer = false
    var pendingModelSwitch = false
    var activeProvider: VPProviderInstance?
    var canStop: Bool? = nil
    let enabled: Bool
    var submissionEnabled: Bool = true
    let changeMode: (VPRuntimeMode) -> Void
    let changeSelection: (VPModelSelection) -> Void
    let send: () -> Void
    var sendQueued: (() -> Void)? = nil
    var sendBackground: (() -> Void)? = nil
    let stop: () -> Void
    /// Creation-context member assignee & `@member` picker support (MAC-16).
    var selectedMember: VPTeamMember? = nil
    var assignMember: ((VPTeamMember) -> Void)? = nil
    /// Optional pill label on the primary send button (e.g. "Dispatch" in task intent, MAC-18).
    var sendLabel: String? = nil
    /// When embedded, the launch container draws the focus ring around the editor and its controls.
    var embeddedFocus: Binding<Bool>? = nil
    @ViewBuilder let accessory: Accessory
    @State private var emojiTarget = ComposerEmojiTarget()
    @State private var showingEmoji = false
    @State private var height: CGFloat = ComposerTextView.minHeight
    @State private var editorFocused = false
    @State private var isComposing = false
    @State private var picker = PanelPresentation()
    @State private var completion = CompletionModel()
    @State private var completionPanel = PanelPresentation()
    @State private var clickAcceptNonce = 0
    @State private var fileSearch: Task<Void, Never>?
    @State private var workspaceSkills: [VPWorkspaceSkill] = []
    @State private var workspaceSkillsKey = ""
    @State private var isDropTargeted = false
    @State private var quickLookURL: URL?
    @State private var previewImage: ComposerAttachment?
    @State private var recorder = DesktopRecorder()

    private var effectiveProvider: VPProviderInstance? {
        if let routeID = roles.first(where: { $0.id == roleID })?.selection.instanceID ?? route?.instanceID, !routeID.isEmpty, let target = host.shell.providers[routeID] {
            return target
        }
        if !selection.instanceID.isEmpty, let target = host.shell.providers[selection.instanceID] {
            return target
        }
        return provider
    }

    @State private var resolvingReferences = false

    private var canSend: Bool {
        isEnabled && enabled && submissionEnabled && !resolvingReferences && attachments.allSatisfy(\.isReady)
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !reviewComments.isEmpty || !browserPageRefs.isEmpty || !browserAnnotations.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if usesDefaultDelivery, pendingModelSwitch, let provider = effectiveProvider {
                let target = activeProvider?.id == provider.id
                    ? VeilLabels.selectionModel(selection, in: provider, fallbackDriver: provider.driver)
                    : VeilLabels.instance(provider)
                DeliveryHintRow(.modelSwitch(target))
            }
            if let deliveryHint { DeliveryHintRow(deliveryHint) }
            inputCard
        }
    }

    private var inputCardSurface: some View {
        VStack(alignment: .leading, spacing: 8) {
            recordingErrorBanner
            referenceStrip
            editor
            composerToolbar
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background {
            // Clicking the empty margins focuses the editor, without taking
            // clicks or text selection away from the controls above it.
            inputCardBackdrop
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: VeilTheme.Metrics.composerRadius, style: .continuous)
                    .strokeBorder(VeilTheme.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }

    private var inputCardAttached: some View {
        inputCardSurface
        .onDrop(of: ComposerDropHelper.acceptedTypes, isTargeted: $isDropTargeted) { providers in
            ComposerDropHelper.handleDrop(
                providers: providers,
                onFiles: { add($0) },
                onImageData: { data in
                    upload(data, name: String(localized: "composer.attachment.pasted_image"), type: .png)
                }
            )
        }
        .veilQuickLookPreview($quickLookURL)
        .sheet(item: $previewImage) { item in
            ComposerImagePreview(name: item.name, data: item.previewPNG ?? item.thumbnailPNG ?? Data())
        }
        .onAppear { consumeQueuedDropsIfNeeded() }
        .onChange(of: isEnabled) { _, enabled in
            guard !enabled else { return }
            picker.dismiss()
            completionChanged(nil)
        }
    }

    private var inputCardWatched: some View {
        inputCardAttached
        .onChange(of: host.droppedURLsByThread[fileThreadID ?? ""]) { consumeQueuedDropsIfNeeded() }
        // Keep one panel alive when ViewThatFits moves the button to another row.
        .backgroundPreferenceValue(ModelButtonBounds.self) { bounds in
            modelPickerBackground(bounds: bounds)
        }
        // Match both edges of the composer, including in a narrow split pane.
        .background {
            completionPanelBackground
        }
    }

    private var inputCard: some View {
        inputCardWatched
        .task(id: commandWorkspaceKey) { await loadCommandSkills() }
        .onChange(of: effectiveProvider?.id) {
            refilterSlashLikeCompletion()
        }
        .onChange(of: effectiveProvider?.slashCommands) {
            refilterSlashLikeCompletion()
        }
        .onChange(of: host.agentLibrary.catalog.revision) {
            refilterSlashLikeCompletion()
        }
        .onChange(of: host.agentLibrary.loaded) {
            refilterSlashLikeCompletion()
        }
        #if DEBUG
        // Screenshots: `-VeilPicker open` opens the model picker at launch.
        .task {
            guard UserDefaults.standard.string(forKey: "VeilPicker") == "open" else { return }
            try? await Task.sleep(for: .seconds(1.5))
            picker.isOpen = true
        }
        #endif
    }

    @ViewBuilder private var recordingErrorBanner: some View {
        if let recordingError = recorder.lastError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(VeilTheme.danger)
                Text(verbatim: recordingError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.danger)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    recorder.clearError()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                .buttonStyle(.plain)
                .help(Text("action.dismiss"))
                .accessibilityLabel(Text("action.dismiss"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(VeilTheme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder private var referenceStrip: some View {
        if !attachments.isEmpty || !roleID.isEmpty || route != nil || !reviewComments.isEmpty || !browserPageRefs.isEmpty || !browserAnnotations.isEmpty {
            ScrollView(.horizontal) {
                referenceChips
            }
            .scrollIndicators(.never)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var referenceChips: some View {
        HStack(spacing: 6) {
            ForEach(attachments) { item in
                attachmentView(item)
            }
            if !roleID.isEmpty {
                RefChip(text: roles.first(where: { $0.id == roleID && !$0.name.isEmpty })?.name ?? roleID, icon: "person.2") {
                    roleID = ""
                }
            }
            if let route {
                RefChip(text: routeLabel(route), icon: "cpu") {
                    self.route = nil
                }
                .help(Text("composer.chip.route"))
            }
            ForEach(reviewComments) { comment in
                RefChip(text: comment.chipLabel, icon: "text.bubble") {
                    reviewComments.removeAll { $0.id == comment.id }
                }
                .help(Text(verbatim: comment.body))
            }
            ForEach(browserPageRefs) { pageRef in
                RefChip(text: pageRef.chipLabel, icon: "globe") {
                    browserPageRefs.removeAll { $0.id == pageRef.id }
                }
                .help(Text(verbatim: pageRef.url))
            }
            ForEach(browserAnnotations) { note in
                RefChip(text: note.chipLabel, icon: "viewfinder") {
                    browserAnnotations.removeAll { $0.id == note.id }
                }
                .help(Text(verbatim: note.note))
            }
        }
    }

    private var composerToolbar: some View {
        ComposerToolbar {
            inputOptions
        } status: {
            if chat == nil { quotaButton }
            accessory
        } picker: {
            if chat == nil { modelButton }
        } send: {
            if let sendQueued, wantsSteer, canSteer, canSend {
                Button("composer.queue", action: sendQueued)
                    .buttonStyle(SecondaryCapsuleStyle())
            }
            sendButton
        }
    }

    private var inputCardBackdrop: some View {
        Group {
            if embeddedFocus != nil {
                Color.clear.contentShape(Rectangle())
            } else {
                ComposerSurface(focused: $editorFocused)
            }
        }
        .onTapGesture { if !isSecondarySplitPane { window.focusComposer() } }
    }

    @ViewBuilder
    private func modelPickerBackground(bounds: Anchor<CGRect>?) -> some View {
        GeometryReader { geometry in
            if let bounds {
                let button = geometry[bounds]
                let anchor = inThread ? button : CGRect(origin: .zero, size: geometry.size)
                let hasRates = picker.isOpen && host.shell.providers.values.contains {
                    $0.isReady && $0.models.contains(where: \.hasCreditMultiplier)
                }
                let layout = ModelPickerPanel.Layout(inThread: inThread, hasRates: hasRates)
                FloatingPanel(presentation: picker, size: layout.size,
                              placement: inThread ? .centeredAbove(minHeight: ModelPickerPanel.minHeight)
                                                  : .outsideComposer(minHeight: ModelPickerPanel.minHeight)) {
                    ModelPickerPanel(selection: selection, mode: mode, layout: layout, change: changeSelection, changeMode: changeMode,
                                     selectedMemberID: selectedMember?.id,
                                     chooseMember: assignMember,
                                     close: { picker.dismiss(returningFocus: $0) })
                        .environment(host)
                        .environment(window)
                }
                .frame(width: anchor.width, height: anchor.height)
                .position(x: anchor.midX, y: anchor.midY)
            }
        }
    }

    private var completionPanelBackground: some View {
        GeometryReader { geometry in
            FloatingPanel(presentation: completionPanel,
                          size: CGSize(width: geometry.size.width, height: CompletionPanel.height(for: completion)),
                          placement: .outsideComposer(minHeight: CompletionPanel.minHeight), passive: true) {
                CompletionPanel(model: completion) { clickAcceptNonce &+= 1 }
                    .environment(host)
            }
        }
    }

    // Pasted and restored drafts can bypass the completion panel entirely.
    private var commandWorkspaceKey: String? {
        guard completion.trigger == .slash || completion.trigger == .dollar || !TimelineCommand.tokens(in: draft).isEmpty else { return nil }
        return "\(fileThreadID ?? "")|\(projectID ?? "")|\(workspace ?? "")|\(host.connection == .connected)"
    }

    private func loadCommandSkills() async {
        guard let key = commandWorkspaceKey else { return }
        if workspaceSkillsKey != key {
            workspaceSkills = []
            workspaceSkillsKey = ""
        }
        guard host.connection == .connected else { return }
        if !host.agentLibrary.loaded { await host.agentLibrary.load(host) }
        guard !Task.isCancelled, workspaceSkillsKey != key, fileThreadID != nil || projectID != nil else { return }
        let fetched = await host.workspaceSkills(threadID: fileThreadID, projectID: projectID)
        guard !Task.isCancelled else { return }
        workspaceSkills = fetched
        workspaceSkillsKey = key
        refilterSlashLikeCompletion()
    }

    private var draftCommands: [String: TimelineCommand] {
        let tokens = Set(TimelineCommand.tokens(in: draft).map { $0.lowercased() })
        guard !tokens.isEmpty else { return [:] }
        return SlashCompletionResolver.catalog(
            inThread: inThread, projectID: projectID, provider: effectiveProvider,
            library: host.agentLibrary.catalog, libraryLoaded: host.agentLibrary.loaded,
            workspaceSkills: workspaceSkills, matching: tokens
        )
    }

    private var editor: some View {
        ComposerTextView(text: $draft, threadRefs: $threadRefs, resolvingReferences: $resolvingReferences,
                         commands: draftCommands, currentThread: fileThreadID, resolveReference: { id in
                             if let thread = host.shell.threads[id] { return VeilLabels.title(thread) }
                             let response: VPThreadSearchResponse? = try? await host.request(.threadSearch, .with { $0.query = id })
                             return response?.matches.first(where: { $0.thread.id == id }).map { VeilLabels.title($0.thread) }
                         }, height: $height, focused: embeddedFocus ?? $editorFocused, isComposing: $isComposing,
                         enabled: isEnabled && (inThread || enabled),
                         emojiTarget: emojiTarget, focusRequest: pageActive && !isSecondarySplitPane ? window.focusRequest : nil, clickAcceptNonce: clickAcceptNonce, submit: { if canSend { send() } },
                         submitBackground: sendBackground.map { bg in { if canSend { bg() } } },
                         pasteFiles: { urls in add(urls) },
                         pasteVideo: { data, type in
                             guard data.count <= 6 * 1024 * 1024 else { host.presentAttachmentTooLarge(); return }
                             let movie: UTType = type.preferredMIMEType == nil ? .quickTimeMovie : type
                             upload(data, name: String(localized: "composer.attachment.pasted_video") + "." + (movie.preferredFilenameExtension ?? "mov"), type: movie)
                         },
                         pasteImage: { data in upload(data, name: String(localized: "composer.attachment.pasted_image"), type: .png) },
                         pasteLongText: { text in upload(Data(text.utf8), name: String(localized: "composer.attachment.pasted_text"), type: .plainText) },
                         completionChanged: completionChanged, completionKey: completionKey,
                         completionReplacement: { acceptReplacementText() })
            .padding(.horizontal, -ComposerTextView.horizontalInset)
            // Let a crowded thread dock shorten a long draft without
            // replacing the text view or losing its selection.
            .frame(minHeight: inThread ? ComposerTextView.minHeight : height, idealHeight: height, maxHeight: height)
            .overlay(alignment: .topLeading) {
                if draft.isEmpty && threadRefs.isEmpty && !isComposing {
                    Text(verbatim: placeholder)
                        .font(.system(size: 14))
                        .lineLimit(1)
                        .foregroundStyle(VeilTheme.composerSecondaryText)
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                }
            }
    }

    @ViewBuilder private var quotaButton: some View {
        if inThread, let provider = effectiveProvider, provider.canQueryUsage {
            ComposerQuotaButton(provider: provider)
                .id(provider.id)
        }
    }

    private var modelButton: some View {
        ModelPickerButton(provider: provider, selection: selection, presentation: picker, selectedMember: selectedMember)
            .disabled(inThread && host.connection != .connected)
            .anchorPreference(key: ModelButtonBounds.self, value: .bounds) { $0 }
    }

    @ViewBuilder private var inputOptions: some View {
        Menu {
            Button("composer.attach") { attachFiles() }
            Divider()
            Button(recorder.isRecording ? "composer.record.stop" : "composer.record.start") {
                Task {
                    await recorder.toggle { url in
                        add([url])
                    }
                }
            }
        } label: {
            Image(systemName: recorder.isRecording ? "record.circle.fill" : "plus")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(recorder.isRecording ? VeilTheme.danger : VeilTheme.composerSecondaryText)
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(VeilTheme.composerSecondaryText)
        .help(Text("composer.add"))

        if recorder.isRecording {
            Button {
                Task {
                    await recorder.toggle { url in
                        add([url])
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "stop.circle.fill")
                    Text("composer.record.stop_pill")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(VeilTheme.danger)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(VeilTheme.danger.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
        }

        if chat != nil {
            Button {
                showingEmoji.toggle()
            } label: {
                Image(systemName: "face.smiling")
                    .font(.system(size: 15))
                    .foregroundStyle(VeilTheme.composerSecondaryText)
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())
            .background(ComposerEmojiAnchor(target: emojiTarget))
            .popover(isPresented: $showingEmoji, arrowEdge: .bottom) {
                ChatEmojiPicker { emoji in
                    showingEmoji = false
                    emojiTarget.choose(emoji)
                }
            }
            .help(Text("team.chat.emoji"))
            .accessibilityLabel(Text("team.chat.emoji"))
        } else {
            ModeMenu(modes: provider?.capabilities.permissionModes ?? [.supervised], mode: mode, support: provider?.capabilities.modeSupport ?? [], change: changeMode)
                .disabled(inThread && host.connection != .connected)
        }

        if sendLabel == nil {
            FollowUpModeButton()
        }
    }

    private var usesDefaultDelivery: Bool {
        running && roleID.isEmpty && route == nil && (chat?.mentionedMemberID(in: draft) ?? "").isEmpty
            && draft.trimmingCharacters(in: .whitespacesAndNewlines) != "/compact"
    }

    private var wantsSteer: Bool { usesDefaultDelivery && host.defaultDelivery == .steer }

    private var attachmentProvider: VPProviderInstance? {
        wantsSteer && canSteer ? activeProvider ?? effectiveProvider : effectiveProvider
    }

    private var deliveryHint: DeliveryHint? {
        if wantsSteer, !canSteer, !pendingModelSwitch, !draft.isEmpty || !attachments.isEmpty { return .queueOnly }
        return .attachment(media: attachmentProvider?.capabilities.steeringMedia ?? .unspecified,
                           types: attachments.compactMap { $0.attachment?.mediaType }, steering: wantsSteer && canSteer)
    }

    private var showsStop: Bool { canStop ?? running }
    private var isStopButton: Bool { showsStop && !canSend && attachments.isEmpty && draft.isEmpty }
    private var customSendLabel: String? {
        if let sendLabel, !sendLabel.isEmpty { return sendLabel }
        guard inThread, running || limited else { return nil }
        return wantsSteer && canSteer ? String(localized: "composer.steer") : String(localized: "composer.queue")
    }

    @ViewBuilder private var sendButton: some View {
        Button(action: isStopButton ? stop : send) {
            if !isStopButton, let customSendLabel {
                HStack(spacing: 5) {
                    Text(verbatim: customSendLabel)
                        .font(.system(size: 12.5, weight: .semibold))
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10.5, weight: .bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(canSend ? VeilTheme.accent : VeilTheme.tertiaryText, in: Capsule())
            } else {
                Image(systemName: isStopButton ? "stop.fill" : "arrow.up")
                    .font(.system(size: isStopButton ? 10 : 13, weight: .bold))
                    .foregroundStyle(isStopButton ? VeilTheme.background : .white)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 28, height: 28)
                    .background(
                        isStopButton
                            ? VeilTheme.primaryText
                            : (canSend ? VeilTheme.accent : VeilTheme.tertiaryText),
                        in: Circle()
                    )
            }
        }
        .buttonStyle(.plain)
        .disabled(!isStopButton && !canSend)
        .keyboardShortcut(isEnabled && isStopButton ? KeyboardShortcut(".", modifiers: .command) : nil)
        .accessibilityLabel(isStopButton ? Text("composer.stop") : (customSendLabel.map { Text(verbatim: $0) } ?? Text("composer.send")))
        .help(isStopButton ? Text("composer.stop.help") : (customSendLabel.map { Text(verbatim: "\($0) (↩)") } ?? Text("composer.send.help")))
        .background {
            if isEnabled && showsStop && !isStopButton {
                Button("composer.stop", action: stop)
                    .buttonStyle(.plain)
                    .keyboardShortcut(".", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    // MARK: `@`, `/`, and `$` completion (THR-04, THR-10)

    private func completionChanged(_ match: (trigger: CompletionTrigger, query: String)?) {
        // Losing focus and disabling the dock both dismiss completion on a page switch.
        guard match != nil || completion.isOpen else { return }
        completion.trigger = match?.trigger
        completion.query = match?.query
        completion.selection = 0
        guard let match else {
            completion.files = []
            completion.browserPages = []
            completion.members = []
            completion.threads = []
            completion.roles = []
            completion.models = []
            completion.projectSkills = []
            completion.addedSkills = []
            completion.commands = []
            completionPanel.dismiss()
            return
        }
        completionPanel.isOpen = true
        refilter(trigger: match.trigger, query: match.query)
    }

    private func completionKey(_ key: CompletionKey) -> Bool {
        guard completion.isOpen else { return false }
        switch key {
        case .up: completion.move(-1)
        case .down: completion.move(1)
        case .cancel:
            completionChanged(nil)
        case .accept:
            return acceptCompletion()
        }
        return true
    }

    /// Threads, models, and slash commands filter locally and immediately;
    /// files ask the host, debounced a little so a fast typist does not fan out searches.
    private func refilterSlashLikeCompletion() {
        guard let trigger = completion.trigger, trigger == .slash || trigger == .dollar else { return }
        refilter(trigger: trigger, query: completion.query ?? "")
    }

    private func refilter(trigger: CompletionTrigger, query: String) {
        let lowered = query.lowercased()
        if trigger == .slash || trigger == .dollar {
            fileSearch?.cancel()
            completion.files = []
            completion.browserPages = []
            completion.members = []
            completion.threads = []
            completion.roles = []
            completion.models = []
            applySkillCompletion(trigger: trigger, query: query)
            return
        }

        completion.projectSkills = []
        completion.addedSkills = []
        completion.commands = []
        let memberPool = chat?.members ?? (assignMember == nil ? [] : host.team.members.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        completion.members = memberPool.filter {
            lowered.isEmpty || $0.name.lowercased().contains(lowered) || $0.duty.lowercased().contains(lowered)
        }.prefix(8).map(CompletionItem.member)
        completion.roles = roles.filter {
            $0.workspace != .toolFree && (lowered.isEmpty || $0.id.lowercased().contains(lowered) ||
                $0.name.lowercased().contains(lowered))
        }.prefix(7).map(CompletionItem.role)
        let current = fileThreadID
        completion.threads = host.shell.threads.values
            .filter { $0.id != current && !$0.title.isEmpty }
            .filter { lowered.isEmpty || $0.title.lowercased().contains(lowered) || $0.id.hasPrefix(lowered) }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
            .prefix(5)
            .map { .thread(id: $0.id, title: $0.title, driver: $0.driver) }
        completion.models = []
        if chat == nil, allowsFirstTurnModel {
            let providers = host.shell.providers.values.filter(\.isReady)
            if lowered.isEmpty, let provider = providers.first(where: { $0.id == selection.instanceID }) ?? providers.first {
                completion.models = ModelPickerRows.of(provider).prefix(5).map { .model(row: $0) }
            } else {
                completion.models = ModelPickerRows.search(query, in: providers, agentName: VeilLabels.instance, driverName: VeilLabels.driver)
                    .prefix(5).map { .model(row: $0) }
            }
        }
        fileSearch?.cancel()
        guard let threadID = fileThreadID else {
            completion.files = []
            completion.browserPages = []
            completion.clamp()
            return
        }
        fileSearch = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            async let filesTask = host.findFiles(thread: threadID, query: query)
            async let pagesTask = host.browserPages(for: threadID)
            let (response, pages) = await (filesTask, pagesTask)
            guard !Task.isCancelled, completion.trigger == .at, completion.query == query else { return }
            let selected = completion.selectedItem
            if let response {
                completion.files = response.paths
            }
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            completion.browserPages = pages.compactMap { page in
                let label = page.label.isEmpty ? page.surfaceID : page.label
                let title = page.title
                let url = page.url
                if !needle.isEmpty,
                   !label.lowercased().contains(needle),
                   !title.lowercased().contains(needle),
                   !url.lowercased().contains(needle) {
                    return nil
                }
                return .browserPage(surfaceID: page.surfaceID, label: label, title: title, url: url)
            }
            if let selected { _ = completion.select(selected) }
            completion.clamp()
        }
    }

    private func applySkillCompletion(trigger: CompletionTrigger, query: String) {
        let resolved = SlashCompletionResolver.resolve(
            trigger: trigger,
            query: query,
            inThread: inThread,
            projectID: projectID,
            provider: effectiveProvider,
            library: host.agentLibrary.catalog,
            libraryLoaded: host.agentLibrary.loaded,
            workspaceSkills: workspaceSkills
        )
        completion.projectSkills = resolved.projectSkills
        completion.addedSkills = resolved.addedSkills
        completion.commands = resolved.commands
        completion.clamp()
    }

    private func acceptReplacementText() -> ComposerReplacement {
        guard completion.isOpen, let item = completion.selectedItem else { return .text("") }
        if case let .thread(id, title, _) = item { return .thread(.init(id: id, title: title)) }
        // In creation inputs, picking a member via `@` assigns the executor without keeping `@Name` in text (MAC-16).
        if case let .member(member) = item {
            return .text(assignMember != nil ? "" : "@\(member.name) ")
        }
        guard case let .command(name, _, _, appendSpace, _) = item else { return .text("") }
        if completion.trigger == .dollar {
            return .text("$\(name) ")
        }
        return .text("/\(name)" + (appendSpace ? " " : ""))
    }

    private func acceptCompletion() -> Bool {
        completion.clamp()
        guard completion.isOpen, let item = completion.selectedItem else { return false }
        switch item {
        case let .file(path):
            guard let workspace else { return false }
            add([URL(fileURLWithPath: (workspace as NSString).appendingPathComponent(path))])
        case .thread:
            break // The editor inserts a single, undoable attachment at the caret.
        case let .browserPage(surfaceID, label, title, url):
            if !browserPageRefs.contains(where: { $0.surfaceID == surfaceID }) {
                browserPageRefs.append(DraftBrowserPageRef(surfaceID: surfaceID, label: label, title: title, url: url))
            }
        case let .role(role):
            roleID = role.id
            route = nil
        case let .member(member):
            assignMember?(member)
        case let .model(row):
            roleID = ""
            route = ModelCatalog.choose(row.model, of: row.provider, from: selection)
        case .command:
            break
        }
        completionChanged(nil)
        return true
    }

    private func routeLabel(_ route: VPModelSelection) -> String {
        let provider = host.shell.providers[route.instanceID]
        let driver = provider.map(VeilLabels.instance) ?? ""
        guard let model = ModelCatalog.model(of: route, in: provider) else { return driver }
        return "\(driver) \(VeilLabels.compactModelName(model))".trimmingCharacters(in: .whitespaces)
    }

    private func attachFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let workspace { panel.directoryURL = URL(fileURLWithPath: workspace) }
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    /// Workspace files (not images) become references the agent reads in place;
    /// anything else is copied to the host, which keeps it outside the project.
    private func add(_ urls: [URL]) {
        for url in urls where !url.hasDirectoryPath {
            let type = UTType(filenameExtension: url.pathExtension) ?? .data
            let image = type.conforms(to: .image) && attachmentProvider?.capabilities.imageInput == true
            // Local video files can exceed the blob transport limit. The host
            // validates and resolves each local reference before dispatch.
            let inProject = workspace.map { url.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") } ?? false
            if type.conforms(to: .movie) || type.conforms(to: .video) || (inProject && !image) {
                var item = ComposerAttachment(name: url.lastPathComponent, isImage: false, attachment: .with {
                    $0.path = url.path
                    $0.fileName = url.lastPathComponent
                    $0.mediaType = type.preferredMIMEType ?? ""
                })
                item.sourceURL = url
                attachments.append(item)
                if type.conforms(to: .image) {
                    Task {
                        let thumbnail = await DraftAttachment.thumbnail(file: url)
                        if let index = attachments.firstIndex(where: { $0.id == item.id }) {
                            attachments[index].thumbnailPNG = thumbnail
                        }
                    }
                }
            } else {
                var pending = ComposerAttachment(name: url.lastPathComponent, isImage: image)
                pending.sourceURL = url
                attachments.append(pending)
                read(url, into: pending)
            }
        }
    }

    @ViewBuilder
    private func attachmentView(_ item: ComposerAttachment) -> some View {
        let previewURL = previewableURL(for: item)
        let remove = { attachments.removeAll { $0.id == item.id } }
        if let data = item.thumbnailPNG, let image = NSImage(data: data) {
            ComposerThumbnail(image: image, name: item.name, preview: {
                if let previewURL { quickLookURL = previewURL }
                else { previewImage = item }
            }, remove: remove)
            attachmentStatus(item)
        } else {
            ComposerReference(name: item.name, removeLabel: "composer.attachment.remove", remove: remove) {
                AttachmentLabel(name: item.name, isImage: item.isImage, reference: item.attachment?.blobID.isEmpty ?? false)
                    .frame(maxWidth: 220)
                    .opacity(item.isReady ? 1 : 0.5)
                if let previewURL {
                    Button { quickLookURL = previewURL } label: {
                        Image(systemName: "eye").foregroundStyle(VeilTheme.tertiaryText)
                    }
                    .buttonStyle(.plain)
                    .help(Text("inspector.files.quick_look"))
                    .accessibilityLabel(Text("inspector.files.quick_look"))
                }
                attachmentStatus(item)
            }
        }
    }

    @ViewBuilder
    private func attachmentStatus(_ item: ComposerAttachment) -> some View {
        if let url = item.failedFile {
            Button("conversation.retry") { read(url, into: item) }
                .controlSize(.small)
                .disabled(host.connection != .connected)
        } else if !item.isReady {
            ProgressView().controlSize(.mini)
        }
    }

    private func previewableURL(for item: ComposerAttachment) -> URL? {
        if let local = item.sourceURL, FileManager.default.fileExists(atPath: local.path) {
            return local
        }
        if let failed = item.failedFile, FileManager.default.fileExists(atPath: failed.path) {
            return failed
        }
        if let path = item.attachment?.path, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private func consumeQueuedDropsIfNeeded() {
        guard let fileThreadID, !fileThreadID.isEmpty else { return }
        let queued = host.consumeDroppedURLs(for: fileThreadID)
        if !queued.isEmpty {
            add(queued)
        }
    }

    private func markFailed(_ pending: ComposerAttachment, source: URL?) {
        guard let index = attachments.firstIndex(where: { $0.id == pending.id }) else { return }
        if let source { attachments[index].failedFile = source }
        else { attachments.remove(at: index) }
    }

    private func read(_ url: URL, into pending: ComposerAttachment) {
        guard let index = attachments.firstIndex(where: { $0.id == pending.id }) else { return }
        attachments[index].failedFile = nil
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Data, AttachmentReadError> in
                let file = url.resolvingSymlinksInPath()
                guard let info = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      info.isRegularFile == true else { return .failure(.unreadable) }
                if let size = info.fileSize, size > 6 * 1024 * 1024 { return .failure(.tooLarge) }
                guard let data = try? Data(contentsOf: file) else { return .failure(.unreadable) }
                return .success(data)
            }.value
            guard attachments.contains(where: { $0.id == pending.id }) else { return }
            switch result {
            case .success(let data):
                upload(data, name: pending.name, type: type, staged: pending, source: url)
            case .failure(let error):
                markFailed(pending, source: url)
                if error == .tooLarge { host.presentAttachmentTooLarge() }
                else { host.presentedError = VPVeilError(code: VPErrorCode.attachmentNotFound) }
            }
        }
    }

    private func upload(_ data: Data, name: String, type: UTType, staged: ComposerAttachment? = nil, source: URL? = nil) {
        let image = type.conforms(to: .image) && attachmentProvider?.capabilities.imageInput == true
        let pending = staged ?? ComposerAttachment(name: name, isImage: image)
        if staged == nil { attachments.append(pending) }
        Task {
            if type.conforms(to: .image), data.count <= 6 * 1024 * 1024 {
                let thumbnail = await DraftAttachment.thumbnail(from: data)
                guard let index = attachments.firstIndex(where: { $0.id == pending.id }) else { return }
                if source == nil { attachments[index].previewPNG = data }
                attachments[index].thumbnailPNG = thumbnail
            }
            // Images go as images only to agents that take image input (PRV-07).
            let mediaType = image ? (type.preferredMIMEType ?? "image/png") : (type.conforms(to: .image) ? "application/octet-stream" : type.preferredMIMEType ?? "")
            guard let uploaded = await host.uploadBlob(name: name, mediaType: mediaType, data: data) else {
                markFailed(pending, source: source)
                return
            }
            if let index = attachments.firstIndex(where: { $0.id == pending.id }) { attachments[index].attachment = uploaded }
        }
    }
}

private struct ChatEmojiPicker: View {
    let choose: (String?) -> Void
    private static let rows = ["👍👏🙏🤝🙌💪👌❤️", "😀😂🥳😍😎🤔😅😭", "✅🎉🚀🔥💡👀🐛🛠️"]

    var body: some View {
        VStack(spacing: 8) {
            Grid(horizontalSpacing: 2, verticalSpacing: 2) {
                ForEach(Self.rows, id: \.self) { row in
                    GridRow {
                        ForEach(row.map { String($0) }, id: \.self) { emoji in
                            Button { choose(emoji) } label: {
                                Text(verbatim: emoji)
                                    .font(.system(size: 21))
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(Text("team.chat.insert \(emoji)"))
                        }
                    }
                }
            }
            Divider()
            Button { choose(nil) } label: {
                HStack {
                    Label("team.chat.emoji", systemImage: "magnifyingglass")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }
                .foregroundStyle(.secondary)
                .padding(6)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 7))
        .fixedSize()
        .padding(10)
    }
}
