import SwiftUI
import VeilUI

enum MacShortcut {
    static let key = "veil.menu.shortcuts"
    static let defaults = [
        "home": "⇧⌘H",
        "new_thread": "⌘N", "new_window": "⇧⌘N", "title": "⌘K", "find": "⌘F", "toggle_delivery": "⌥⌘S",
        "toggle_sidebar": "⌃⌘S", "toggle_panel": "⌥⌘I", "toggle_terminal": "⌃\u{60}",
        "toggle_orchestration": "⌃⌘O",
        "board": "⇧⌘B", "scheduled": "⇧⌘T", "toggle_split": "⌘\\"
    ]

    static func settings(_ encoded: String) -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(encoded.utf8))) ?? [:]
    }

    static func label(_ id: String, encoded: String) -> String {
        let saved = settings(encoded)
        if let assigned = saved[id] { return assigned }
        guard let fallback = defaults[id] else { return "" }
        // A newly introduced default must not take over an existing custom binding.
        return saved.values.contains(fallback) ? "" : fallback
    }

    static func value(_ id: String, encoded: String) -> KeyboardShortcut? {
        let choice = label(id, encoded: encoded)
        guard let key = choice.lowercased().last else { return nil }
        var flags = EventModifiers()
        if choice.contains("⌃") { flags.insert(.control) }
        if choice.contains("⌥") { flags.insert(.option) }
        if choice.contains("⇧") { flags.insert(.shift) }
        if choice.contains("⌘") { flags.insert(.command) }
        return KeyboardShortcut(KeyEquivalent(key), modifiers: flags)
    }
}

extension View {
    func shortcutKeyStyle() -> some View {
        font(.system(size: 12.5, weight: .medium, design: .monospaced))
            .padding(.horizontal, 7)
            .frame(minWidth: 58, minHeight: 24)
            .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(VeilTheme.border).allowsHitTesting(false))
    }
}

struct ShortcutPicker: View {
    @AppStorage(MacShortcut.key) private var encoded = ""
    let id: String

    var body: some View {
        let settings = MacShortcut.settings(encoded)
        let used = Set(MacShortcut.defaults.filter { $0.key != id }.flatMap { [settings[$0.key] ?? "", $0.value] })
        let current = MacShortcut.label(id, encoded: encoded)
        Menu {
            Button("shortcut.default") { set(nil) }
            Button("shortcut.disable") { set("") }
            Divider()
            ForEach(["⌃⌘", "⇧⌘", "⌥⌘", "⌃⌥⌘"], id: \.self) { modifiers in
                Menu {
                    ForEach(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init), id: \.self) { letter in
                        let choice = modifiers + letter
                        Button { set(choice) } label: { Text(verbatim: choice) }
                            .disabled(used.contains(choice) || ["⇧⌘Q", "⌥⌘W", "⌥⌘H", "⇧⌘Z", "⌃⌘F"].contains(choice))
                    }
                } label: { Text(verbatim: modifiers) }
            }
        } label: {
            if current.isEmpty { Text("shortcut.off") } else { Text(verbatim: current).monospaced() }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .shortcutKeyStyle()
        .accessibilityLabel(Text("shortcut.change"))
    }

    private func set(_ value: String?) {
        var saved = MacShortcut.settings(encoded)
        saved[id] = value
        if let data = try? JSONEncoder().encode(saved) { encoded = String(decoding: data, as: UTF8.self) }
    }
}
