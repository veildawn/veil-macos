import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import VeilProtocol

/// One application-wide lane. A switch, validation and write must never interleave
/// with another thread's switch. Long-running generation holds no lock.
actor GeminiDesktop: GeminiTransport {
    static let shared = GeminiDesktop()
    private nonisolated let queue = DispatchSerialQueue(label: "veil.gemini.accessibility")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var pid: pid_t?
    private var ownedDraft: (conversation: String, text: String)?
    private var lastSelected: (id: String, button: AXUIElement)?
    // SwiftUI replaces accessibility objects during layout. Always revalidate a cached
    // user message and its parent before reusing them. Discard on every switch.
    private var anchor: AXUIElement?

    private func window() throws -> GeminiWindow {
        guard AXIsProcessTrusted() else { throw ProviderFailure(VPErrorCode.desktopAccessibility) }
        guard !GeminiWindow.locked else { throw ProviderFailure(VPErrorCode.desktopUnavailable) }
        if pid.map(GeminiWindow.matches) != true {
            pid = GeminiWindow.locate()
            lastSelected = nil
        }
        guard let pid else { throw ProviderFailure(VPErrorCode.desktopUnavailable) }
        return try GeminiWindow(pid: pid)
    }

    private func selected(_ id: String) -> Bool {
        if let lastSelected, lastSelected.id == id, lastSelected.button.identifier == id,
           lastSelected.button.flag("Selected") { return true }
        return false
    }

    private func select(_ id: String, in window: GeminiWindow, allowBackground: Bool = false) throws -> Bool {
        if selected(id) { return true }
        // A sidebar refresh can briefly expose only a subset of rows.
        guard let row = window.waitFor(seconds: 1, { window.conversation(id) }) else {
            throw ProviderFailure(VPErrorCode.desktopConversation)
        }
        if !row.flag("Selected") {
            let status = row.label.lowercased()
            if allowBackground && ["进行中", "正在", "in progress", "running"].contains(where: status.contains) { return false }
            if allowBackground && window.composer?.value != "" { return false }
            try window.requireEmptyDraft()
            // A successful SwiftUI sidebar switch may return AXError.failure.
            // Never double-click. Verify the actual selection and settled composer.
            _ = row.press()
            Thread.sleep(forTimeInterval: 0.35)
        }
        let confirmed: AXUIElement? = window.waitFor {
            guard let current = window.conversation(id), current.flag("Selected") else { return nil }
            return current
        }
        guard let confirmed else {
            throw ProviderFailure(VPErrorCode.desktopConversation)
        }
        anchor = nil
        lastSelected = (id, confirmed)
        return true
    }

    private func clearCancelledDraft(in window: GeminiWindow) throws {
        guard let draft = ownedDraft else { return }
        ownedDraft = nil
        guard let field = window.composer, field.value == draft.text,
              window.conversation(draft.conversation)?.flag("Selected") == true, !window.busy else { return }
        try window.checkHidden()
        _ = field.setValue("")
    }

    func send(_ prompt: String, model: GeminiModel, folder: URL?, conversation: String?) throws -> GeminiTurn {
        let window = try window()
        try clearCancelledDraft(in: window)
        try window.requireEmptyDraft()
        if let conversation {
            _ = try select(conversation, in: window)
            try clearCancelledDraft(in: window)
        } else {
            lastSelected = nil
            try window.prepare(folder: folder)
        }
        try window.requireEmptyDraft()
        guard !window.busy, let field = window.composer else { throw ProviderFailure(VPErrorCode.desktopConversation) }
        try window.verifyMode(folder: folder)
        try window.selectModel(model)
        try window.requireEmptyDraft()
        try window.verifyMode(folder: folder)
        let before = conversation == nil ? window.sidebarIDs : []
        // The first conversation on a new account has an empty sidebar.
        guard conversation != nil || window.hasSidebar else { throw ProviderFailure(VPErrorCode.desktopConversation) }
        let previousCount = window.promptCount(prompt)
        try window.checkHidden()
        var submitted = false
        defer {
            // Before the click only, undo our own insertion if validation failed.
            if !submitted, field.value == prompt, (try? window.checkHidden()) != nil {
                _ = field.setValue("")
            }
        }
        guard field.setValue(prompt), let send = window.waitFor({ window.button("send_button") }),
              field.value == prompt else { throw ProviderFailure(VPErrorCode.desktopUnavailable) }
        try window.checkHidden()
        if let conversation {
            guard window.conversation(conversation)?.flag("Selected") == true else {
                throw ProviderFailure(VPErrorCode.desktopConversation)
            }
        } else if window.button("chat-input-mode-ask") == nil {
            throw ProviderFailure(VPErrorCode.desktopConversation)
        }
        guard window.isSelected(model) else { throw ProviderFailure(VPErrorCode.desktopModel) }
        submitted = true
        // From this point on a failure is ambiguous. Never dispatch a second time.
        _ = send.press()
        let receipt: (String, AXUIElement)? = window.waitFor(seconds: 8) {
            guard window.composer?.value == "", window.promptCount(prompt) > previousCount,
                  let row = window.selectedConversation else { return nil }
            let id = row.identifier
            guard conversation.map({ $0 == id }) ?? !before.contains(id) else { return nil }
            return (id, row)
        }
        guard let (id, row) = receipt else { throw ProviderFailure(VPErrorCode.desktopUnconfirmed) }
        anchor = nil
        lastSelected = (id, row)
        return GeminiTurn(conversation: id, prompt: prompt, folder: folder)
    }

    func read(_ turn: GeminiTurn) throws -> GeminiFrame? {
        let window: GeminiWindow
        do { window = try self.window() }
        catch let failure as ProviderFailure where failure.error.code == VPErrorCode.desktopUnavailable && pid != nil {
            // The user may switch conversations while the window is visible.
            anchor = nil
            lastSelected = nil
            ownedDraft = nil
            return nil
        }
        guard try select(turn.conversation, in: window, allowBackground: true) else { return nil }
        if let row = lastSelected?.button {
            let status = row.label.lowercased()
            if status.contains("需要注意") || status.contains("needs attention") {
                throw ProviderFailure(VPErrorCode.desktopAttention)
            }
        }
        let frame = window.frame(after: turn.prompt, cached: &anchor)
        guard selected(turn.conversation) else { lastSelected = nil; return nil }
        return frame
    }

    func stop(_ turn: GeminiTurn) throws {
        let window = try window()
        _ = try select(turn.conversation, in: window)
        try window.verifyMode(folder: turn.folder)
        guard window.frame(after: turn.prompt, cached: &anchor) != nil, let stop = window.button("stop_button"),
              window.conversation(turn.conversation)?.flag("Selected") == true else {
            throw ProviderFailure(VPErrorCode.desktopConversation)
        }
        try window.checkHidden()
        _ = stop.press()
        guard window.waitFor({ window.busy ? nil : true }) != nil else { throw ProviderFailure(VPErrorCode.desktopAttention) }
        // Gemini may restore the cancelled prompt slightly after the stop button disappears.
        ownedDraft = (turn.conversation, turn.prompt)
        _ = window.waitFor(seconds: 0.8) { window.composer?.value == turn.prompt ? true : nil }
        try clearCancelledDraft(in: window)
    }
}

private extension AXUIElement {
    func attribute(_ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, ("AX" + name) as CFString, &result) == .success else { return nil }
        return result
    }

    func flag(_ name: String) -> Bool { attribute(name) as? Bool == true }
    func string(_ name: String) -> String { attribute(name) as? String ?? "" }
    var role: String { string("Role") }
    var identifier: String { string("Identifier") }
    var label: String { string("Description") }
    var value: String? { attribute("Value") as? String }
    var children: [AXUIElement] { attribute("Children") as? [AXUIElement] ?? [] }
    func setValue(_ text: String) -> Bool {
        AXUIElementSetAttributeValue(self, kAXValueAttribute as CFString, text as CFString) == .success
    }
    func press() -> AXError { AXUIElementPerformAction(self, kAXPressAction as CFString) }

    /// Locked macOS sessions can return the application itself as its own window.
    func first(depth: Int = 18, sidebar: Bool = false, _ match: (AXUIElement, String) -> Bool) -> AXUIElement? {
        let r = role
        guard depth > 0, !r.isEmpty, r != "AXApplication", r != "AXScrollBar",
              sidebar || r != "AXOutline" else { return nil }
        if match(self, r) { return self }
        switch r {
        case "AXStaticText", "AXButton", "AXTextArea", "AXHeading", "AXImage": return nil
        default:
            for child in children where !CFEqual(self, child) {
                if let found = child.first(depth: depth - 1, sidebar: sidebar, match) { return found }
            }
            return nil
        }
    }
}

private struct GeminiWindow {
    let app: AXUIElement
    let window: AXUIElement

    static var locked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session == nil || session?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    static func matches(_ pid: pid_t) -> Bool {
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        return String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            == GeminiAppDriver.path + "/Contents/MacOS/Gemini"
    }

    static func locate() -> pid_t? {
        var pids = [pid_t](repeating: 0, count: max(1024, Int(proc_listallpids(nil, 0)) + 128))
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return pids.prefix(max(0, Int(count))).first(where: matches)
    }

    init(pid: pid_t) throws {
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        guard let windows = app.attribute("Windows") as? [AXUIElement], windows.count == 1,
              let first = windows.first, !CFEqual(app, first), first.role == "AXWindow" else {
            throw ProviderFailure(VPErrorCode.desktopUnavailable)
        }
        window = first
        try checkHidden()
    }

    func checkHidden() throws {
        guard !Self.locked, app.flag("Hidden"), !app.flag("Frontmost"), window.role == "AXWindow" else {
            throw ProviderFailure(VPErrorCode.desktopUnavailable)
        }
    }

    func waitFor<T>(seconds: Double = 3, _ test: () -> T?) -> T? {
        let until = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if let result = test() { return result }
            Thread.sleep(forTimeInterval: 0.07)
        } while ProcessInfo.processInfo.systemUptime < until
        return nil
    }

    var composer: AXUIElement? {
        window.first { $1 == "AXTextArea" && $0.string("Help").contains("Gemini") }
    }

    func requireEmptyDraft() throws {
        try checkHidden()
        guard composer?.value == "" else { throw ProviderFailure(VPErrorCode.desktopUnavailable) }
    }

    func button(_ id: String) -> AXUIElement? {
        window.first { $1 == "AXButton" && $0.identifier == id }
    }

    private func labeled(_ labels: String...) -> AXUIElement? {
        window.first { $1 == "AXButton" && (labels.contains($0.label) || labels.contains($0.string("Title"))) }
    }

    var busy: Bool { button("stop_button") != nil }

    private func sidebar(_ match: (AXUIElement, String) -> Bool) -> AXUIElement? {
        window.first(sidebar: true) { $1 == "AXOutline" }?.first(sidebar: true) { element, role in
            guard role == "AXButton" else { return false }
            let id = element.identifier
            return id.hasPrefix("sidebar.conversation.") && match(element, id)
        }
    }

    var hasSidebar: Bool { window.first(sidebar: true) { $1 == "AXOutline" } != nil }

    var sidebarIDs: Set<String> {
        var ids = Set<String>()
        _ = sidebar { _, id in ids.insert(id); return false }
        return ids
    }

    var selectedConversation: AXUIElement? { sidebar { row, _ in row.flag("Selected") } }
    func conversation(_ id: String) -> AXUIElement? { sidebar { $1 == id } }

    func prepare(folder: URL?) throws {
        guard let newChat = labeled("发起新对话", "New chat", "Start new chat", "New Chat") else {
            throw ProviderFailure(VPErrorCode.desktopUnavailable)
        }
        _ = newChat.press()
        guard waitFor({ button("chat-input-mode-ask") }) != nil else { throw ProviderFailure(VPErrorCode.desktopUnavailable) }
        try requireEmptyDraft()
        guard let tasks = button("chat-input-mode-assign") else {
            throw ProviderFailure(VPErrorCode.desktopUnavailable)
        }
        _ = tasks.press()
        guard let folders = waitFor({ labeled("文件夹", "Folders", "Folder") }) else {
            throw ProviderFailure(VPErrorCode.desktopFolder)
        }
        guard let folder else { return }
        try checkHidden()
        // NSMenu blocks AXPress until the menu closes. Inspect it on the coordinator lane.
        let press = MenuPress(button: folders)
        DispatchQueue.global(qos: .userInitiated).async { _ = press.button.press() }
        guard let menu = waitFor({ window.first { $1 == "AXMenu" } }) else { throw ProviderFailure(VPErrorCode.desktopFolder) }
        defer { _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
        guard let item = menu.first({ element, role in
            guard role == "AXMenuItem", let path = element.value, path.hasPrefix("/") else { return false }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path == folder.path
        }) else { throw ProviderFailure(VPErrorCode.desktopFolder) }
        try checkHidden()
        _ = item.press()
        guard waitFor({ labeled(folder.lastPathComponent) }) != nil else { throw ProviderFailure(VPErrorCode.desktopFolder) }
    }

    /// AX elements are immutable remote handles. Only this one blocking press leaves the serial lane.
    private struct MenuPress: @unchecked Sendable { let button: AXUIElement }

    func verifyMode(folder: URL?) throws {
        if let folder {
            guard labeled(folder.lastPathComponent) != nil, labeled("移除", "Remove", "Remove this selection") != nil else {
                throw ProviderFailure(VPErrorCode.desktopFolder)
            }
        } else {
            guard labeled("文件夹", "Folders", "Folder") != nil,
                  labeled("移除", "Remove", "Remove this selection") == nil else {
                throw ProviderFailure(VPErrorCode.desktopConversation)
            }
        }
    }

    private var modelButton: AXUIElement? { button("tab_stop_model_selector") }

    func isSelected(_ model: GeminiModel) -> Bool {
        guard let selector = modelButton else { return false }
        return model.matches(selector.label)
    }

    /// SwiftUI may defer creating a popover until the window is ordered on screen.
    /// Only order it for a requested change, before inserting any prompt. Never
    /// activate the app, send global shortcuts, or infer success from AXPress.
    func selectModel(_ model: GeminiModel) throws {
        if isSelected(model) { return }
        try requireEmptyDraft()
        guard let selector = modelButton, selector.flag("Enabled") else {
            throw ProviderFailure(VPErrorCode.desktopModel)
        }
        func popover() -> AXUIElement? { selector.children.first { $0.role == "AXPopover" } }
        if popover() == nil { _ = selector.press() }
        var menu = waitFor(seconds: 0.2, popover)
        let needsWindow = menu == nil
        do {
            if needsWindow {
                try requireEmptyDraft()
                guard AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success else {
                    throw ProviderFailure(VPErrorCode.desktopModel)
                }
            }
            defer {
                if needsWindow {
                    _ = AXUIElementSetAttributeValue(app, kAXHiddenAttribute as CFString, kCFBooleanTrue)
                }
            }
            if needsWindow {
                menu = waitFor(seconds: 0.5, popover)
                if menu == nil, !Self.locked, composer?.value == "" {
                    _ = selector.press()
                    menu = waitFor(seconds: 0.6, popover)
                }
            }
            guard !Self.locked, composer?.value == "", let menu,
                  let option = menu.first({ $1 == "AXButton" && model.matches($0.label) }),
                  option.flag("Enabled") else {
                throw ProviderFailure(VPErrorCode.desktopModel)
            }
            _ = option.press()
            _ = waitFor(seconds: 0.45) { popover() == nil || isSelected(model) ? true : nil }
        }
        guard waitFor(seconds: 1.5, { app.flag("Hidden") && isSelected(model) ? true : nil }) != nil else {
            throw ProviderFailure(VPErrorCode.desktopModel)
        }
        try checkHidden()
    }

    func promptCount(_ prompt: String) -> Int {
        var count = 0
        _ = window.first { element, role in
            if role == "AXStaticText", element.value == prompt { count += 1 }
            return false
        }
        return count
    }

    /// Only inspect the message group following this submission. Nested activity summaries
    /// and footer controls must not become part of the assistant's answer.
    func frame(after prompt: String, cached: inout AXUIElement?) -> GeminiFrame? {
        if cached?.value != prompt {
            cached = nil
            _ = window.first { element, role in
                if role == "AXStaticText", element.value == prompt { cached = element }
                return false
            }
        }
        guard let anchor = cached, let parent = anchor.attribute("Parent"),
              CFGetTypeID(parent) == AXUIElementGetTypeID() else { cached = nil; return nil }
        let siblings = (parent as! AXUIElement).children
        guard let index = siblings.lastIndex(where: { CFEqual($0, anchor) }) else { cached = nil; return nil }
        var answer: [String] = [], progress: [String] = []
        for node in siblings.dropFirst(index + 1) {
            if node.role == "AXStaticText", let value = node.value, !value.isEmpty {
                answer.append(value)
            } else if node.role == "AXGroup" {
                var footer = false
                var activity: [String] = []
                _ = node.first { el, role in
                    if role == "AXButton", el.identifier == "copy-button" { footer = true; return true }
                    // Nested task steps have no title. Ignore standalone labels, model
                    // banners, disclosure controls and the trailing feedback form.
                    if role == "AXStaticText", el.label.isEmpty, let value = el.value, !value.isEmpty, value != "info" {
                        activity.append(value)
                    }
                    return false
                }
                if footer { break }
                if answer.isEmpty, node.children.contains(where: { $0.role == "AXButton" }) {
                    progress.append(contentsOf: activity)
                }
            }
        }
        return GeminiFrame(busy: busy, text: answer.joined(separator: "\n"), progress: progress.joined(separator: "\n"))
    }
}
